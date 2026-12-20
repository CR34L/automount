// AutoMount — https://github.com/CR34L/automount
// Copyright © 2026 CR34L. Licensed under the MIT License.

import Foundation
import SystemConfiguration

/// A file server found via Bonjour.
struct DiscoveredHost: Hashable, Identifiable {
    var id: String { hostName }
    /// Bonjour instance name, e.g. "Office NAS".
    var displayName: String
    /// Resolved DNS name without trailing dot, e.g. "nas.local".
    var hostName: String
    var hasSMB: Bool
    var hasAFP: Bool
}

/// Browses `_smb._tcp` and `_afpovertcp._tcp` and resolves each instance to a host name.
/// Each `scan()` runs a fresh browse for a fixed window, so vanished hosts drop out.
@MainActor
final class BonjourScanner: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var pending: [NetService] = []
    private var found: [String: DiscoveredHost] = [:]

    static let smbType = "_smb._tcp."
    static let afpType = "_afpovertcp._tcp."

    func scan(seconds: TimeInterval = 4) async -> [DiscoveredHost] {
        stop()
        found = [:]
        for type in [Self.smbType, Self.afpType] {
            let b = NetServiceBrowser()
            b.delegate = self
            b.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(b)
        }
        try? await Task.sleep(for: .seconds(seconds))
        stop()
        let own = Self.localHostName()
        return found.values
            .filter { $0.hostName.lowercased() != own }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func stop() {
        browsers.forEach { $0.stop() }
        browsers = []
        pending.forEach { $0.stop() }
        pending = []
    }

    /// This Mac's Bonjour name, e.g. "my-mac.local", lowercased.
    static func localHostName() -> String {
        let name = SCDynamicStoreCopyLocalHostName(nil) as String? ?? ""
        return (name + ".local").lowercased()
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            service.delegate = self
            pending.append(service)
            service.resolve(withTimeout: 3)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            guard var host = sender.hostName, !host.isEmpty else { return }
            if host.hasSuffix(".") { host.removeLast() }
            let key = host.lowercased()
            var entry = found[key] ?? DiscoveredHost(displayName: sender.name, hostName: host, hasSMB: false, hasAFP: false)
            if sender.type == Self.smbType {
                entry.hasSMB = true
                entry.displayName = sender.name   // prefer the SMB instance name
            } else {
                entry.hasAFP = true
            }
            found[key] = entry
        }
    }
}
