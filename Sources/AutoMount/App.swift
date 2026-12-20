// AutoMount — https://github.com/CR34L/automount
// Copyright © 2026 CR34L. Licensed under the MIT License.

import AppKit
import SwiftUI

@main
struct AutoMountApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: model.hostsNeedingLogin.isEmpty ? "externaldrive.connected.to.line.below" : "externaldrive.badge.exclamationmark")
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(model: model, prefs: model.prefs)
        }

        Window("Log In", id: "login") {
            LoginWindow(model: model)
        }
        .windowResizability(.contentSize)
    }
}

/// What the login window is asking for. Set before opening the "login" window.
@MainActor
final class LoginRequest: ObservableObject {
    static let shared = LoginRequest()
    enum Target { case host(DiscoveredHost), share(ShareItem) }
    @Published var target: Target?
}

struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Section("Mounted") {
            if model.mounted.isEmpty && model.otherMounts.isEmpty { Text("None") }
            ForEach(model.mounted) { item in
                Menu("\(item.name) — \(item.host.displayName)") {
                    Button("Open in Finder") { if let p = item.mountPath { NSWorkspace.shared.open(p) } }
                    Button("Unmount") { if let p = item.mountPath { model.unmount(p) } }
                }
            }
            ForEach(model.otherMounts, id: \.path) { v in
                Menu("\(v.share) — \(v.host)") {
                    Button("Open in Finder") { NSWorkspace.shared.open(v.path) }
                    Button("Unmount") { model.unmount(v.path) }
                }
            }
        }

        Section("Not Connected") {
            if model.notConnected.isEmpty { Text("None") }
            ForEach(model.notConnected) { item in
                Menu(label(item)) {
                    Button("Connect") { Task { await model.mount(item) } }
                    Button("Log In for This Share…") { askLogin(.share(item)) }
                    if let e = item.error { Text(e) }
                }
            }
        }

        let attention = model.hosts.filter { $0.needsLogin || ($0.error != nil && $0.shares.isEmpty) }
        if !attention.isEmpty {
            Section("Servers") {
                ForEach(attention) { st in
                    Menu("⚠︎ \(st.host.displayName)") {
                        if let e = st.error { Text(e) }
                        Button("Log In…") { askLogin(.host(st.host)) }
                    }
                }
            }
        }

        Divider()
        Button(model.isScanning ? "Scanning…" : "Refresh Now") { Task { await model.refresh(autoMount: true, manual: true) } }
            .disabled(model.isScanning)
            .keyboardShortcut("r")
        Button("Connect All") { Task { await model.mountAll() } }
        Toggle("Auto-Mount", isOn: Binding(get: { model.prefs.autoMount }, set: { model.prefs.autoMount = $0 }))
        Toggle("Open at Login", isOn: Binding(get: { model.prefs.launchAtLogin }, set: { model.prefs.launchAtLogin = $0 }))
        Button("Settings…") {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
        .keyboardShortcut(",")
        Button("About AutoMount") { showAbout() }
        Divider()
        Button("Quit AutoMount") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func label(_ item: ShareItem) -> String {
        (item.error == nil ? "" : "⚠︎ ") + "\(item.name) — \(item.host.displayName)"
    }

    private func askLogin(_ t: LoginRequest.Target) {
        LoginRequest.shared.target = t
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "login")
    }
}

/// Standard About panel with version, copyright (from Info.plist) and project link.
@MainActor
func showAbout() {
    let credits = NSMutableAttributedString(
        string: "Keeps every SMB share on your local network mounted.\n",
        attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
    credits.append(NSAttributedString(
        string: AppInfo.repoURL.absoluteString,
        attributes: [.font: NSFont.systemFont(ofSize: 11), .link: AppInfo.repoURL]))
    NSApp.activate(ignoringOtherApps: true)
    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
}

enum AppInfo {
    static let repoURL = URL(string: "https://github.com/CR34L/automount")!
    static var version: String {
        let i = Bundle.main.infoDictionary
        return "\(i?["CFBundleShortVersionString"] as? String ?? "dev") (\(i?["CFBundleVersion"] as? String ?? "0"))"
    }
    static let copyright = "Copyright © 2026 CR34L. MIT License."
}

struct LoginWindow: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var req = LoginRequest.shared
    @Environment(\.dismiss) private var dismiss
    @State private var user = ""
    @State private var password = ""

    var body: some View {
        Form {
            Text(title).font(.headline)
            TextField("Username", text: $user)
            SecureField("Password", text: $password)
            Text("Saved in your login Keychain.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save & Connect") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(user.isEmpty)
            }
        }
        .padding()
        .frame(width: 360)
        .onAppear(perform: load)
        .onChange(of: req.target.map(describe)) { load() }
    }

    private var title: String {
        switch req.target {
        case .host(let h): return "Log in to \(h.displayName)"
        case .share(let s): return "Log in to \(s.name) on \(s.host.displayName)"
        case nil: return "Log In"
        }
    }

    private func describe(_ t: LoginRequest.Target) -> String {
        switch t { case .host(let h): return h.id; case .share(let s): return s.id }
    }

    private func load() {
        password = ""
        switch req.target {
        case .host(let h): user = model.user(for: h) ?? ""
        case .share(let s): user = Credentials.shareCredentials(host: s.host.hostName, share: s.name)?.user ?? model.user(for: s.host) ?? ""
        case nil: user = ""
        }
    }

    private func save() {
        let (u, p) = (user, password)
        switch req.target {
        case .host(let h): Task { await model.saveHostLogin(host: h, user: u, password: p) }
        case .share(let s): Task { await model.saveShareLogin(s, user: u, password: p) }
        case nil: break
        }
        dismiss()
    }
}
