// AutoMount — https://github.com/CR34L/automount
// Copyright © 2026 CR34L. Licensed under the MIT License.

import AppKit
import Foundation
import NetFS

enum SMBError: Error, LocalizedError {
    case auth
    case unreachable(String)
    case mount(Int32)

    var errorDescription: String? {
        switch self {
        case .auth: return "Login failed. Set a username and password for this server."
        case .unreachable(let msg): return msg
        case .mount(let code): return "Mount failed (error \(code))."
        }
    }
}

/// An SMB volume that is currently mounted.
struct MountedVolume: Hashable {
    var host: String   // as written in the mount source, without user or port
    var share: String
    var path: URL
    /// Set when Finder mounted it by Bonjour name ("Name._smb._tcp.local").
    var bonjourName: String?
}

enum SMB {
    /// Lists disk shares with `smbutil view -N`. Without a user it tries a guest login.
    /// `-N` never prompts: the SMB client reads the password from the Keychain.
    ///
    /// With a `password`, smbutil runs under `script(1)` so it gets a terminal, and the
    /// password is typed at its prompt. It never appears in process arguments.
    static func listShares(host: String, user: String?, password: String? = nil) async throws -> [String] {
        let status: Int32, out: String
        if let user, !user.isEmpty, let password {
            (status, out) = try await run("/usr/bin/script",
                ["-q", "/dev/null", "/usr/bin/smbutil", "view", "//\(urlEncode(user))@\(host)"],
                timeout: 20, answer: (prompt: "Password", reply: password + "\n"))
        } else if let user, !user.isEmpty {
            (status, out) = try await run("/usr/bin/smbutil", ["view", "-N", "//\(urlEncode(user))@\(host)"], timeout: 20)
        } else {
            (status, out) = try await run("/usr/bin/smbutil", ["view", "-N", "-G", "//\(host)"], timeout: 20)
        }
        let text = out.replacingOccurrences(of: "\r", with: "")
        if let range = text.range(of: #"\d+ shares? listed"#, options: .regularExpression), status == 0 || !text[..<range.lowerBound].isEmpty {
            return parseShares(text)
        }
        // Only clear network failures are "unreachable"; everything else counts as a failed
        // login and goes into backoff, which is the safe side for NAS auto-block.
        let unreachable = ["timed out", "no route", "host is down", "refused", "not resolve", "unreachable", "broken pipe"]
        let msg = text.split(separator: "\n").filter { !$0.contains("Password") }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if unreachable.contains(where: { msg.localizedCaseInsensitiveContains($0) }) {
            throw SMBError.unreachable(msg)
        }
        throw SMBError.auth
    }

    /// Parses `smbutil view` output: keeps "Disk" shares and drops hidden ones ending in "$".
    static func parseShares(_ out: String) -> [String] {
        let lines = out.split(separator: "\n").map(String.init)
        // Columns are space-aligned under "Share  Type  Comments". Use the Type column
        // from the header, so share names and comments may contain "Disk" or spaces.
        guard let header = lines.first(where: { $0.hasPrefix("Share") && $0.contains("Type") }),
              let typeRange = header.range(of: "Type") else { return [] }
        let col = header.distance(from: header.startIndex, to: typeRange.lowerBound)
        return lines.compactMap { line -> String? in
            var name: Substring
            if line.count > col, line.dropFirst(col).hasPrefix("Disk") {
                name = line.prefix(col)
            } else if line.count > col, let d = line.range(of: #"\s+Disk(\s|$)"#, options: [.regularExpression, .backwards]),
                      line.distance(from: line.startIndex, to: d.lowerBound) >= col {
                name = line[..<d.lowerBound]   // long name that overflowed its column
            } else {
                return nil
            }
            name = name.drop(while: \.isWhitespace)
            let t = name.trimmingCharacters(in: .whitespaces)
            return t.isEmpty || t.hasSuffix("$") ? nil : t
        }
    }

    /// Mounts smb://host/share under /Volumes through NetFS, the same path Finder uses.
    /// UI is suppressed, so a missing password fails instead of showing a dialog.
    static func mount(host: String, share: String, user: String?, password: String?) async throws -> URL? {
        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = host
        comps.path = "/" + share
        if let user, !user.isEmpty { comps.user = user }
        guard let url = comps.url else { throw SMBError.mount(-1) }

        return try await Task.detached {
            let open = NSMutableDictionary()
            open[kNAUIOptionKey] = kNAUIOptionNoUI
            var points: Unmanaged<CFArray>?
            let rc = NetFSMountURLSync(
                url as CFURL, nil,
                (user?.isEmpty == false ? user : nil) as CFString?,
                password as CFString?,
                open, nil, &points)
            let paths = points?.takeRetainedValue() as? [String]
            switch rc {
            case 0, 17: // 17 = EEXIST: already mounted
                return paths?.first.map { URL(fileURLWithPath: $0) }
            case 13, 80, -6600, -5045, -128, -5998, -6003: // EACCES, EAUTH, auth/cancel errors
                throw SMBError.auth
            default:
                throw SMBError.mount(rc)
            }
        }.value
    }

    static func unmount(_ path: URL) throws {
        try NSWorkspace.shared.unmountAndEjectDevice(at: path)
    }

    /// Every mounted smbfs volume (including ones Finder mounted), read via statfs.
    static func mountedVolumes() -> [MountedVolume] {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let buf else { return [] }
        var result: [MountedVolume] = []
        for i in 0..<Int(n) {
            var fs = buf[i]
            let type = withUnsafePointer(to: &fs.f_fstypename) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            guard type == "smbfs" else { continue }
            let from = withUnsafePointer(to: &fs.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let on = withUnsafePointer(to: &fs.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            // Skip Time Machine and other hidden mounts.
            if on.contains("/.timemachine/") || (fs.f_flags & UInt32(MNT_DONTBROWSE)) != 0 { continue }
            // from = //[DOMAIN;][user@]host[:port]/share, parts may be percent-encoded
            var rest = from.hasPrefix("//") ? String(from.dropFirst(2)) : from
            guard let slash = rest.firstIndex(of: "/") else { continue }
            var authority = String(rest[..<slash])
            rest = String(rest[rest.index(after: slash)...])
            if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
            // Strip ":port" from "host:port" or "[v6]:port"; a bare IPv6 address has several colons.
            if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
                authority = String(authority[authority.index(after: authority.startIndex)..<close])
            } else if authority.filter({ $0 == ":" }).count == 1, let colon = authority.firstIndex(of: ":") {
                authority = String(authority[..<colon])
            }
            let host = authority.removingPercentEncoding ?? authority
            let share = rest.removingPercentEncoding ?? rest
            var bonjour: String?
            if let r = host.range(of: "._smb._tcp.", options: .caseInsensitive) { bonjour = String(host[..<r.lowerBound]) }
            result.append(MountedVolume(host: host, share: share, path: URL(fileURLWithPath: on), bonjourName: bonjour))
        }
        return result
    }

    /// IPv4/IPv6 addresses for a host name, so "nas.local" and "192.168.0.5" match.
    static func addresses(_ host: String) -> Set<String> {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0 else { return [host.lowercased()] }
        defer { freeaddrinfo(res) }
        var out: Set<String> = [host.lowercased()]
        var p = res
        while let ai = p {
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.insert(String(cString: name))
            }
            p = ai.pointee.ai_next
        }
        return out
    }

    private static func urlEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? s
    }

    /// Runs a tool on its own thread (not the shared Swift pool), with a timeout that ends
    /// in SIGKILL. With `answer`, writes `reply` to stdin once `prompt` shows up in the output.
    private static func run(_ tool: String, _ args: [String], timeout: TimeInterval,
                            answer: (prompt: String, reply: String)? = nil) async throws -> (Int32, String) {
        try await withCheckedThrowingContinuation { cont in
            Thread.detachNewThread {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: tool)
                p.arguments = args
                let outPipe = Pipe(), inPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = outPipe
                p.standardInput = answer == nil ? FileHandle.nullDevice : inPipe
                do { try p.run() } catch { cont.resume(throwing: error); return }
                let killer = DispatchWorkItem {
                    guard p.isRunning else { return }
                    p.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                var data = Data()
                var answered = false
                let reader = outPipe.fileHandleForReading
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    data.append(chunk)
                    if let answer, !answered, String(decoding: data, as: UTF8.self).contains(answer.prompt) {
                        answered = true
                        try? inPipe.fileHandleForWriting.write(contentsOf: Data(answer.reply.utf8))
                    }
                }
                p.waitUntilExit()
                killer.cancel()
                cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
