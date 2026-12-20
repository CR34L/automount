// AutoMount — https://github.com/CR34L/automount
// Copyright © 2026 CR34L. Licensed under the MIT License.

import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var prefs: Preferences

    var body: some View {
        TabView {
            GeneralTab(model: model, prefs: prefs)
                .tabItem { Label("General", systemImage: "gearshape") }
            SharesTab(model: model, prefs: prefs)
                .tabItem { Label("Servers & Shares", systemImage: "externaldrive.connected.to.line.below") }
        }
        .frame(width: 560, height: 440)
    }
}

private struct GeneralTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var prefs: Preferences

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Open AutoMount at login", isOn: Binding(get: { prefs.launchAtLogin }, set: { prefs.launchAtLogin = $0 }))
                Text("Mounts run once at launch, after waking from sleep, and on the schedule below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mounting") {
                Toggle("Mount every share found on the network", isOn: $prefs.autoMount)
                Toggle("Rescan when the network changes", isOn: $prefs.mountOnNetworkChange)
                Stepper("Rescan every \(prefs.intervalMinutes) min", value: $prefs.intervalMinutes, in: 1...120)
                    .onChange(of: prefs.intervalMinutes) { model.rescheduleTimer() }
            }
            Section("About") {
                Text("SMB servers are found with Bonjour. Passwords come from your login Keychain, the same place Finder saves them. macOS 27 has no AFP client, so servers that offer only AFP are listed but can't be mounted.")
                    .font(.caption).foregroundStyle(.secondary)
                if let d = model.lastScan {
                    Text("Last scan: \(d.formatted(date: .omitted, time: .standard))").font(.caption)
                }
                LabeledContent("Version", value: AppInfo.version)
                Link("github.com/CR34L/automount", destination: AppInfo.repoURL)
                Text(AppInfo.copyright).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct SharesTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var prefs: Preferences
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach(model.hosts) { st in
                    Section {
                        HostRow(model: model, prefs: prefs, state: st)
                        ForEach(model.shares.filter { $0.host.id == st.id }) { item in
                            ShareRow(model: model, prefs: prefs, item: item)
                        }
                    } header: {
                        HStack {
                            Text(st.host.displayName).font(.headline)
                            Text(st.host.hostName).foregroundStyle(.secondary)
                            if st.host.hasAFP && !st.host.hasSMB { Text("AFP only").foregroundStyle(.orange) }
                        }
                    }
                }
                if !prefs.excludedHosts.isEmpty {
                    Section("Ignored servers") {
                        ForEach(prefs.excludedHosts.sorted(), id: \.self) { h in
                            HStack {
                                Text(h)
                                Spacer()
                                Button("Stop Ignoring") {
                                    prefs.excludedHosts.remove(h)
                                    Task { await model.refresh(autoMount: true) }
                                }
                            }
                        }
                    }
                }
            }
            HStack {
                Button(model.isScanning ? "Scanning…" : "Rescan") { Task { await model.refresh(autoMount: false, manual: true) } }
                    .disabled(model.isScanning)
                Spacer()
                Text("Unchecked shares are not mounted automatically but can still be connected from the menu.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .bottom])
        }
    }
}

private struct HostRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var prefs: Preferences
    let state: HostState
    @State private var user = ""
    @State private var password = ""
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: state.needsLogin ? "lock.trianglebadge.exclamationmark" : "person.crop.circle")
                    .foregroundStyle(state.needsLogin ? .orange : .secondary)
                Text(state.user.map { "User: \($0)" } ?? "Guest")
                if let e = state.error { Text(e).font(.caption).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button(editing ? "Cancel" : "Login…") { editing.toggle(); user = state.user ?? "" }
                Button("Ignore") {
                    prefs.excludedHosts.insert(state.host.hostName.lowercased())
                    Task { await model.refresh(autoMount: false) }
                }
            }
            if editing {
                HStack {
                    TextField("Username", text: $user)
                    SecureField("Password (blank = keep)", text: $password)
                    Button("Save") {
                        let (u, p) = (user, password)
                        editing = false; password = ""
                        Task { await model.saveHostLogin(host: state.host, user: u, password: p) }
                    }
                    .disabled(user.isEmpty)
                }
            }
        }
    }
}

private struct ShareRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var prefs: Preferences
    let item: ShareItem
    @State private var editing = false
    @State private var user = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle(isOn: Binding(
                    get: { !prefs.excludedShares.contains(item.id) },
                    set: { on in if on { prefs.excludedShares.remove(item.id) } else { prefs.excludedShares.insert(item.id) } }
                )) {
                    Text(item.name)
                }
                if Credentials.hasShareCredentials(host: item.host.hostName, share: item.name) {
                    Image(systemName: "key.fill").help("Uses its own login")
                }
                Spacer()
                if let e = item.error, !item.isMounted {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(e)
                }
                Text(item.isMounted ? "Mounted" : "Not connected")
                    .font(.caption).foregroundStyle(item.isMounted ? .green : .secondary)
                if let p = item.mountPath {
                    Button("Unmount") { model.unmount(p) }
                } else {
                    Button("Connect") { Task { await model.mount(item) } }
                }
                Button(editing ? "Cancel" : "Share Login…") {
                    editing.toggle()
                    user = Credentials.shareCredentials(host: item.host.hostName, share: item.name)?.user ?? ""
                }
            }
            if editing {
                HStack {
                    TextField("Username", text: $user)
                    SecureField("Password", text: $password)
                    Button("Save") {
                        let (u, p) = (user, password)
                        editing = false; password = ""
                        Task { await model.saveShareLogin(item, user: u, password: p) }
                    }
                    .disabled(user.isEmpty)
                    Button("Remove") {
                        Credentials.deleteShare(host: item.host.hostName, share: item.name)
                        editing = false
                    }
                }
            }
        }
        .padding(.leading, 18)
    }
}
