// AutoMount — https://github.com/CR34L/automount
// Copyright © 2026 CR34L. Licensed under the MIT License.

import AppKit
import Foundation
import Network
import ServiceManagement

/// One share on one server, with its live state.
struct ShareItem: Identifiable, Hashable {
    var id: String { "\(host.hostName.lowercased())/\(name)" }
    var host: DiscoveredHost
    var name: String
    var mountPath: URL?
    var error: String?

    var isMounted: Bool { mountPath != nil }
}

/// Per-server state from the last scan.
struct HostState: Identifiable {
    var id: String { host.id }
    var host: DiscoveredHost
    var user: String?
    var shares: [String] = []
    var error: String?
    var needsLogin = false
}

/// Persisted preferences (UserDefaults).
@MainActor
final class Preferences: ObservableObject {
    private let d = UserDefaults.standard

    @Published var autoMount: Bool { didSet { d.set(autoMount, forKey: "autoMount") } }
    @Published var mountOnNetworkChange: Bool { didSet { d.set(mountOnNetworkChange, forKey: "mountOnNetworkChange") } }
    @Published var intervalMinutes: Int { didSet { d.set(intervalMinutes, forKey: "intervalMinutes") } }
    /// Hosts never touched (lowercased host names).
    @Published var excludedHosts: Set<String> { didSet { d.set(Array(excludedHosts), forKey: "excludedHosts") } }
    /// Shares left out of auto-mount ("host/share" ids). They can still be mounted by hand.
    @Published var excludedShares: Set<String> { didSet { d.set(Array(excludedShares), forKey: "excludedShares") } }
    /// Username per host, overriding the account found in the Keychain.
    @Published var hostUsers: [String: String] { didSet { d.set(hostUsers, forKey: "hostUsers") } }

    init() {
        d.register(defaults: ["autoMount": true, "mountOnNetworkChange": true, "intervalMinutes": 5])
        autoMount = d.bool(forKey: "autoMount")
        mountOnNetworkChange = d.bool(forKey: "mountOnNetworkChange")
        intervalMinutes = max(1, d.integer(forKey: "intervalMinutes"))
        excludedHosts = Set(d.stringArray(forKey: "excludedHosts") ?? [])
        excludedShares = Set(d.stringArray(forKey: "excludedShares") ?? [])
        hostUsers = d.dictionary(forKey: "hostUsers") as? [String: String] ?? [:]
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("AutoMount: launch at login change failed: \(error)")
            }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var hosts: [HostState] = []
    @Published private(set) var shares: [ShareItem] = []
    /// smbfs volumes that are mounted but not from a discovered server (e.g. mounted by IP from a VPN).
    @Published private(set) var otherMounts: [MountedVolume] = []
    @Published private(set) var isScanning = false
    @Published private(set) var lastScan: Date?

    let prefs = Preferences()
    private let scanner = BonjourScanner()
    private var timer: Timer?
    private let pathMonitor = NWPathMonitor()
    private var lastPathSignature = ""
    /// Hosts ("host") and shares ("host/share") whose login failed: automatic attempts skip
    /// them until this time, so retries cannot trip a NAS's auto-block for failed logins.
    /// Kept across network changes on purpose. Manual actions ignore it.
    private var authBackoff: [String: Date] = [:]
    private let backoff: TimeInterval = 30 * 60
    /// Shares with a mount in progress, so a scan and a click can't mount one twice.
    private var inFlight: Set<String> = []

    private func inBackoff(_ key: String) -> Bool { (authBackoff[key] ?? .distantPast) > Date() }
    private func markAuthFailed(_ key: String) { authBackoff[key] = Date().addingTimeInterval(backoff) }

    init() {
        rescheduleTimer()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let sig = path.availableInterfaces.map(\.name).joined(separator: ",") + "\(path.status)"
            Task { @MainActor in self?.networkChanged(signature: sig, satisfied: path.status == .satisfied) }
        }
        pathMonitor.start(queue: .main)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                await self?.refresh(autoMount: true)
            }
        }
        if CommandLine.arguments.contains("--status") {
            Task { await printStatusAndExit() }
            return
        }
        Task { await refresh(autoMount: true) }
    }

    func rescheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(prefs.intervalMinutes * 60), repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh(autoMount: true) }
        }
    }

    private func networkChanged(signature: String, satisfied: Bool) {
        defer { lastPathSignature = signature }
        guard !lastPathSignature.isEmpty, signature != lastPathSignature else { return }
        guard satisfied, prefs.mountOnNetworkChange else { refreshMountsOnly(); return }
        Task {
            try? await Task.sleep(for: .seconds(3))  // let DHCP/mDNS settle
            await refresh(autoMount: true)
        }
    }

    var mounted: [ShareItem] { shares.filter(\.isMounted) }
    var notConnected: [ShareItem] { shares.filter { !$0.isMounted } }
    var hostsNeedingLogin: [HostState] { hosts.filter(\.needsLogin) }

    /// The saved password, but only for logins entered in AutoMount (a username in its
    /// preferences). For Finder's saved logins the SMB client finds the password itself.
    func explicitPassword(for host: DiscoveredHost, user: String?) -> String? {
        guard let user, prefs.hostUsers[host.hostName.lowercased()] == user else { return nil }
        return Credentials.hostPassword(display: host.displayName, host: host.hostName, user: user)
    }

    func user(for host: DiscoveredHost) -> String? {
        if let u = prefs.hostUsers[host.hostName.lowercased()], !u.isEmpty { return u }
        return Credentials.savedAccount(display: host.displayName, host: host.hostName)
    }

    /// Re-reads mount state without contacting servers.
    func refreshMountsOnly() { Task { await updateMounts() } }

    /// Matches mounted smbfs volumes to discovered shares. Host names are resolved off the
    /// main thread, once per name, so a slow lookup can't freeze the menu.
    func updateMounts() async {
        let hostList = hosts.map(\.host)
        let (vols, hostAddrs, volAddrs) = await Task.detached { () -> ([MountedVolume], [String: Set<String>], [String: Set<String>]) in
            let vols = SMB.mountedVolumes()
            var cache: [String: Set<String>] = [:]
            func addrs(_ h: String) -> Set<String> {
                if let c = cache[h.lowercased()] { return c }
                let a = SMB.addresses(h); cache[h.lowercased()] = a; return a
            }
            let ha = Dictionary(hostList.map { ($0.id, addrs($0.hostName)) }, uniquingKeysWith: { a, _ in a })
            let va = Dictionary(vols.map { ($0.host, $0.bonjourName == nil ? addrs($0.host) : []) }, uniquingKeysWith: { a, _ in a })
            return (vols, ha, va)
        }.value

        var matched = Set<URL>()
        shares = shares.map { item in
            var item = item
            let addrs = hostAddrs[item.host.id] ?? [item.host.hostName.lowercased()]
            item.mountPath = vols.first { v in
                guard v.share.caseInsensitiveCompare(item.name) == .orderedSame else { return false }
                if let b = v.bonjourName { return b.caseInsensitiveCompare(item.host.displayName) == .orderedSame }
                return !addrs.isDisjoint(with: volAddrs[v.host] ?? [])
            }?.path
            if let p = item.mountPath { matched.insert(p) }
            return item
        }
        otherMounts = vols.filter { !matched.contains($0.path) }
    }

    /// Discovers servers, lists their shares, and optionally mounts what is missing.
    /// `manual` scans (Refresh Now, after saving a login) also retry servers in backoff.
    func refresh(autoMount: Bool, manual: Bool = false) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false; lastScan = Date() }

        let found = await scanner.scan()
            .filter { !prefs.excludedHosts.contains($0.hostName.lowercased()) }

        var newHosts: [HostState] = []
        var newShares: [ShareItem] = []
        await withTaskGroup(of: HostState.self) { group in
            for h in found {
                let user = self.user(for: h)
                // A login set in AutoMount is passed explicitly; otherwise the SMB client's
                // own Keychain lookup is used, which never prompts.
                let password = self.explicitPassword(for: h, user: user)
                let skip = !manual && self.inBackoff(h.id)
                group.addTask {
                    var st = HostState(host: h, user: user)
                    if skip { st.needsLogin = true; st.error = SMBError.auth.errorDescription; return st }
                    do {
                        st.shares = try await SMB.listShares(host: h.hostName, user: user, password: password)
                    } catch SMBError.auth {
                        st.needsLogin = true
                        st.error = SMBError.auth.errorDescription
                    } catch {
                        st.error = error.localizedDescription
                    }
                    if !h.hasSMB && st.shares.isEmpty && st.error != nil {
                        st.error = "AFP only. macOS 27 has no AFP client; turn on SMB on this server."
                    }
                    return st
                }
            }
            for await st in group { newHosts.append(st) }
        }
        for st in newHosts where st.needsLogin && !inBackoff(st.id) { markAuthFailed(st.id) }
        newHosts.sort { $0.host.displayName.localizedCaseInsensitiveCompare($1.host.displayName) == .orderedAscending }
        for st in newHosts {
            for s in st.shares { newShares.append(ShareItem(host: st.host, name: s)) }
        }
        hosts = newHosts
        // Keep per-share errors from earlier attempts.
        let oldErrors = Dictionary(shares.map { ($0.id, $0.error) }, uniquingKeysWith: { a, _ in a })
        shares = newShares.map { var s = $0; s.error = oldErrors[s.id] ?? nil; return s }
        await updateMounts()

        if autoMount && prefs.autoMount {
            for item in notConnected where !prefs.excludedShares.contains(item.id) {
                await mount(item, manual: false)
            }
        }
    }

    /// Automatic mounts skip anything in login backoff; a failed login puts the share
    /// (and, without a share-specific login, its whole server) into backoff.
    func mount(_ item: ShareItem, manual: Bool = true) async {
        let hasOwnLogin = Credentials.hasShareCredentials(host: item.host.hostName, share: item.name)
        if !manual && (inBackoff(item.id) || (!hasOwnLogin && inBackoff(item.host.id))) { return }
        guard !inFlight.contains(item.id) else { return }
        inFlight.insert(item.id)
        defer { inFlight.remove(item.id) }
        await updateMounts()
        if shares.first(where: { $0.id == item.id })?.isMounted == true { return }

        let override = hasOwnLogin ? Credentials.shareCredentials(host: item.host.hostName, share: item.name) : nil
        let user = override?.user ?? user(for: item.host)
        let password = override?.password ?? user.flatMap { explicitPassword(for: item.host, user: $0) }
        do {
            _ = try await SMB.mount(host: item.host.hostName, share: item.name, user: user, password: password)
            setError(item.id, nil)
            authBackoff[item.id] = nil
        } catch {
            setError(item.id, error.localizedDescription)
            if case SMBError.auth = error {
                markAuthFailed(item.id)
                if !hasOwnLogin { markAuthFailed(item.host.id) }
            }
            if manual { NSSound.beep() }
        }
        await updateMounts()
    }

    func unmount(_ path: URL) {
        do { try SMB.unmount(path) } catch { NSLog("AutoMount: unmount failed: \(error)") }
        refreshMountsOnly()
    }

    func mountAll() async {
        for item in notConnected { await mount(item, manual: true) }
    }

    /// Saves host login data and retries right away.
    func saveHostLogin(host: DiscoveredHost, user: String, password: String) async {
        prefs.hostUsers[host.hostName.lowercased()] = user
        if !password.isEmpty {
            let rc = Credentials.saveHost(host: host.hostName, user: user, password: password)
            if rc != errSecSuccess { NSLog("AutoMount: Keychain save failed: \(rc)") }
        }
        authBackoff = authBackoff.filter { !($0.key == host.id || $0.key.hasPrefix(host.id + "/")) }
        await refresh(autoMount: true, manual: true)
    }

    func saveShareLogin(_ item: ShareItem, user: String, password: String) async {
        let rc = Credentials.saveShare(host: item.host.hostName, share: item.name, user: user, password: password)
        if rc != errSecSuccess { setError(item.id, "Couldn't save to the Keychain (error \(rc)).") ; return }
        authBackoff[item.id] = nil
        await mount(item)
    }

    private func setError(_ id: String, _ msg: String?) {
        if let i = shares.firstIndex(where: { $0.id == id }) { shares[i].error = msg }
    }
}

extension AppModel {
    /// `AutoMount --status`: scans once without mounting, prints the result and exits.
    /// Useful for checking discovery and Keychain logins from a terminal.
    func printStatusAndExit() async {
        await refresh(autoMount: false)
        for st in hosts {
            print("\(st.host.displayName) [\(st.host.hostName)] user=\(st.user ?? "guest")\(st.host.hasAFP ? " afp" : "")\(st.host.hasSMB ? " smb" : "")")
            if let e = st.error { print("  ! \(e)") }
            for s in shares where s.host.id == st.id {
                print("  \(s.isMounted ? "●" : "○") \(s.name)\(s.mountPath.map { " -> \($0.path)" } ?? "")")
            }
        }
        for v in otherMounts { print("other: //\(v.host)/\(v.share) -> \(v.path.path)") }
        exit(0)
    }
}
