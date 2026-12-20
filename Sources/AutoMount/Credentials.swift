// AutoMount — https://github.com/CR34L/automount
// Copyright © 2026 CR34L. Licensed under the MIT License.

import Foundation
import Security

/// Login data stored in the macOS login Keychain.
///
/// * Host credentials are standard SMB internet-password items (the same kind Finder
///   saves), so `smbutil view -N` and Finder pick them up too.
/// * Per-share overrides are generic-password items owned by this app.
enum Credentials {
    static let shareService = "io.github.cr34l.automount.share"

    /// Short name the SMB client uses for Keychain lookups: "nas.local" -> "nas".
    static func shortHost(_ host: String) -> String {
        var h = host
        if h.lowercased().hasSuffix(".local") { h = String(h.dropLast(6)) }
        return h
    }

    /// Server names Finder may have used when it saved a password for this host.
    static func serverVariants(_ display: String, _ host: String) -> [String] {
        let short = shortHost(host)
        return [short, host, host + ".", "\(display)._smb._tcp.local", "\(short)._smb._tcp.local"]
    }

    /// Account name of an existing SMB Keychain item for the host. Reads attributes only,
    /// so it never triggers a Keychain access prompt.
    static func savedAccount(display: String, host: String) -> String? {
        for server in serverVariants(display, host) {
            let q: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: server,
                kSecAttrProtocol as String: kSecAttrProtocolSMB,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] {
                let accounts = items.compactMap { $0[kSecAttrAccount as String] as? String }
                    .filter { !$0.isEmpty && $0 != "No user account" }
                if let acct = accounts.first { return acct }
            }
        }
        return nil
    }

    /// Password of the SMB item for exactly this server and account. Reading an item
    /// another app (Finder) created may show a one-time Keychain access prompt.
    static func hostPassword(display: String, host: String, user: String) -> String? {
        for server in serverVariants(display, host) {
            let q: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: server,
                kSecAttrProtocol as String: kSecAttrProtocolSMB,
                kSecAttrAccount as String: user,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
               let d = out as? Data, let pw = String(data: d, encoding: .utf8) {
                return pw
            }
        }
        return nil
    }

    /// Saves (or replaces) the host-level SMB password.
    @discardableResult
    static func saveHost(host: String, user: String, password: String) -> OSStatus {
        let server = shortHost(host)
        return upsert([
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: server,
            kSecAttrProtocol as String: kSecAttrProtocolSMB,
            kSecAttrAccount as String: user,
        ], data: Data(password.utf8), label: server)
    }

    /// Updates the item in place, or adds it. The old password is never deleted first,
    /// so a failed save can't lose it.
    private static func upsert(_ match: [String: Any], data: Data, label: String) -> OSStatus {
        let rc = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard rc == errSecItemNotFound else { return rc }
        var add = match
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = label
        return SecItemAdd(add as CFDictionary, nil)
    }

    // MARK: Per-share overrides

    private static func shareAccount(host: String, share: String) -> String {
        "\(host.lowercased())/\(share)"
    }

    /// Stores "user\npassword" for one share.
    @discardableResult
    static func saveShare(host: String, share: String, user: String, password: String) -> OSStatus {
        upsert([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: shareService,
            kSecAttrAccount as String: shareAccount(host: host, share: share),
        ], data: Data("\(user)\n\(password)".utf8), label: "AutoMount \(host)/\(share)")
    }

    static func shareCredentials(host: String, share: String) -> (user: String, password: String)? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: shareService,
            kSecAttrAccount as String: shareAccount(host: host, share: share),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let s = String(data: data, encoding: .utf8),
              let nl = s.firstIndex(of: "\n") else { return nil }
        return (String(s[..<nl]), String(s[s.index(after: nl)...]))
    }

    static func hasShareCredentials(host: String, share: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: shareService,
            kSecAttrAccount as String: shareAccount(host: host, share: share),
            kSecReturnAttributes as String: true,
        ]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    static func deleteShare(host: String, share: String) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: shareService,
            kSecAttrAccount as String: shareAccount(host: host, share: share),
        ]
        SecItemDelete(q as CFDictionary)
    }
}
