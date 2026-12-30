// The Macs the phone asks: added by their Tailscale addresses or full names, in the order the overview shows them.

import SwiftUI

struct MacsEditor: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var key = ""
    @State private var picked: Nearby?          // the computer on this Wi‑Fi being paired with
    @FocusState private var typing: Bool

    var body: some View {
        let entered = name.trimmingCharacters(in: .whitespaces)
        let addable = Saved.valid(entered) && !store.saved.contains { $0.name.lowercased() == entered.lowercased() }
        NavigationStack {
            List {
                if !store.saved.isEmpty {
                    Section {
                        // Each switch finds its Mac by name: a binding into the list by place read past its end once
                        // the last Mac was deleted, and the app stopped (2026-12-29, in testWiFiPairing).
                        ForEach(store.saved) { mac in
                            // The dot shows at once whether a name just added answers, the likeliest mistake here.
                            Toggle(isOn: Binding(get: { store.saved.first { $0.name == mac.name }?.alwaysOn ?? false },
                                                 set: { on in
                                                     if let index = store.saved.firstIndex(where: { $0.name == mac.name }) { store.saved[index].alwaysOn = on }
                                                 })) {
                                HStack(spacing: 8) {
                                    Dot(level: mac.watcher == true ? (store.pi == nil ? .off : store.piAnswering ? .ok : .bad)
                                        : store.macs.first { $0.id == mac.name }?.level ?? .off)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(mac.machine.name)
                                        if mac.name != mac.machine.name {
                                            Text(mac.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                        }
                                    }
                                }
                            }
                            .accessibilityLabel("\(mac.machine.name), always on")
                            .accessibilityIdentifier(mac.name)
                        }
                        .onDelete { store.saved.remove(atOffsets: $0) }
                        .onMove { store.saved.move(fromOffsets: $0, toOffset: $1) }
                    } header: {
                        Text("Always on")
                    } footer: {
                        Text("A Mac that is always on gets a warning when it stops answering or runs on battery.")
                    }
                }
                NearbySection(picked: $picked)
                Section {
                    let tailnet = onTailnet
                    ForEach(tailnet.devices, id: \.address) { device in
                        TailnetRow(device: device) { add(device) }
                    }
                    // The second account's, which no helper here lists: a computer already added by another way gets
                    // this one too, as one card with two ways in.
                    let elsewhere = inSecondAccount
                    ForEach(elsewhere, id: \.address) { device in
                        TailnetRow(device: device, account: Tailnet.second.account) { add(device, second: true) }
                    }
                    HStack {
                        TextField(tailnet.devices.isEmpty ? "Tailscale address or name" : "Or type an address or name", text: $name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.done)
                            .focused($typing)
                            .accessibilityIdentifier("address")
                            .onSubmit { if addable { add(entered) } }
                        Button("Add") { add(entered) }.disabled(!addable)
                    }
                } header: {
                    Text("Add by Tailscale")
                } footer: {
                    let from = onTailnet.from
                    if from.isEmpty {
                        Text("Its Tailscale address (100.…) or full name, as the Tailscale app shows it. The Mac needs Fleet's helper, with Tailscale forwarding port 4791 to it.")
                    } else {
                        Text("Your tailnet's Macs, Linux machines and Windows PCs not added yet, as Tailscale on \(from.formatted(.list(type: .and))) lists them; each is added by its Tailscale address. A Mac needs Fleet's helper, with Tailscale forwarding port 4791 to it.")
                    }
                }
                TailnetSection()
                SecondAccountSection()
                RemoteLockSection()
                Section {
                    if store.key == nil {
                        // A plain field: a pasted key is taken and cleared before it is drawn, and a secure one brings up Passwords.
                        TextField("Paste the key", text: $key)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.asciiCapable)
                            .accessibilityIdentifier("key")
                            .onChange(of: key) {
                                let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard entered.count == 64, entered.allSatisfy(\.isHexDigit) else { return }
                                store.key = entered
                                key = ""
                                UIPasteboard.general.items = []     // the key does not stay on the clipboard
                            }
                    } else {
                        let other = store.macs.filter { $0.status?.helper(atLeast: "0.3.4") == true && !store.commands($0) }.map(\.machine.name)
                        LabeledContent("Saved", value: other.isEmpty ? "" : "not the key on " + other.formatted(.list(type: .and)))
                        Button("Remove Key", role: .destructive) { store.key = nil }
                    }
                } header: {
                    Text("Key")
                } footer: {
                    Text("Sleep, container and fan commands, and setting up Terminal and Files, need it. Copy it on a Mac, from Fleet's menu: Copy iPhone Key.")
                }
                Section {
                    LabeledContent("Version", value: Self.version)
                        .accessibilityIdentifier("version")
                } footer: {
                    Text("The commit after the version says which build this is: builds between releases share a version.")
                }
            }
            .navigationTitle("Macs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { if !store.saved.isEmpty { EditButton() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { if store.saved.isEmpty { typing = true } }
            .pairingNearby($picked)
        }
    }

    /// "0.4.3 (1) · 51df4e3": the version, the build number and the commit it was built from, with a + when the
    /// checkout had changes not yet committed. The commit is left out of a build made without git.
    static let version: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = [info["CFBundleShortVersionString"] as? String, (info["CFBundleVersion"] as? String).map { "(\($0))" }]
            .compactMap { $0 }.joined(separator: " ")
        return [version, info["FleetCommit"] as? String].compactMap { $0 }.joined(separator: " · ")
    }()

    /// The machines on the tailnet that are not added yet, as the helpers that answered list them, Macs first and those
    /// online first among them, with the Macs whose helpers listed them. A machine counts as added by its address, its
    /// tailnet name, or the name its helper gave.
    private var onTailnet: (devices: [Status.TailnetDevice], from: [String]) {
        var devices: [Status.TailnetDevice] = [], from: [String] = [], seen = Set<String>()
        for mac in store.macs {
            guard let listed = mac.status?.tailnet?.devices else { continue }
            from.append(mac.machine.name)
            for device in listed where seen.insert(device.address).inserted { devices.append(device) }
        }
        let added = store.saved.flatMap { saved in
            [saved.name.lowercased(), String(saved.name.lowercased().prefix { $0 != "." }), saved.title?.lowercased()].compactMap { $0 }
        }
        let left = devices.filter { device in
            ![device.address, device.dns?.lowercased(), device.name.lowercased()].contains { name in name.map { added.contains($0) } ?? false }
        }
        let order = { (device: Status.TailnetDevice) in (device.os == "macOS" ? 0 : 1, device.online ? 0 : 1, device.name.lowercased()) }
        return (left.sorted { order($0) < order($1) }, from)
    }

    private func add(_ device: Status.TailnetDevice, second: Bool = false) {
        // In the second account, one already added by its name in the first: one more way to it.
        if second, let index = store.saved.firstIndex(where: { saved in
            [saved.title, saved.name].compactMap { $0?.lowercased() }.contains(device.name.lowercased())
                || saved.title.map { device.dns?.lowercased().hasPrefix($0.lowercased() + ".") == true } == true
        }) {
            store.saved[index].typed = (store.saved[index].typed ?? []) + [device.address]
            Task { await store.refresh(named: store.saved[index].name) }
            return
        }
        // A Linux machine or Windows PC is one from the start: its card has the right picture, and its page offers the helper.
        let system: String? = switch device.os { case "linux": "linux"; case "windows": "windows"; default: nil }
        withAnimation { store.saved.append(Saved(name: device.address, title: device.name, system: system)) }
        Task { await store.refresh() }
    }

    /// The computers in Fleet's second Tailscale account (Macs, Linux machines and Windows PCs) not reached by any way yet,
    /// as that account's tailnet lists them. Told apart by address alone: the same name can be on both.
    private var inSecondAccount: [Status.TailnetDevice] {
        guard Tailnet.second.isRunning else { return [] }
        let known = Set(store.saved.flatMap { saved in [saved.name.lowercased()] + saved.ways.map { $0.host.lowercased() } })
        let order = { (device: Status.TailnetDevice) in (device.os == "macOS" ? 0 : 1, device.online ? 0 : 1, device.name.lowercased()) }
        return Tailnet.second.peers
            .filter { ["macOS", "linux", "windows"].contains($0.os) && !known.contains($0.address) }
            .map { Status.TailnetDevice(name: $0.host.isEmpty ? $0.address : $0.host, address: $0.address, os: $0.os, online: $0.online, dns: $0.dnsName) }
            .sorted { order($0) < order($1) }
    }

    private func add(_ entered: String) {
        withAnimation { store.saved.append(Saved(name: entered)) }
        name = ""
        Task { await store.refresh() }
    }
}

/// A machine on the tailnet that is not added yet: what it is, its name, whether it is online, and a tap to add it.
private struct TailnetRow: View {
    var device: Status.TailnetDevice
    var account: String? = nil      // the second account's name, for one of its computers
    var add: () -> Void

    var body: some View {
        Button(action: add) {
            HStack(spacing: 12) {
                Image(systemName: device.symbol)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).foregroundStyle(.primary)
                    Text(["\(device.kind) · \(device.online ? "online" : "offline")", account].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.tint)
            }
            .opacity(device.online ? 1 : 0.6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add \(device.name), \(device.kind), \(device.online ? "online" : "offline")")
        .accessibilityIdentifier("tailnet \(device.name)")
    }
}

/// Fleet's own Tailscale: until it is signed in, the way to sign in; then how it shows up in Tailscale, how each Mac is
/// reached across it, and Sign Out.
private struct TailnetSection: View {
    @Environment(Store.self) private var store
    @State private var confirming = false
    private var tailnet: Tailnet { .shared }

    var body: some View {
        Section {
            switch tailnet.state {
            case .off, .failed:
                Button { Task { await tailnet.signIn() } } label: {
                    HStack {
                        Text("Sign In to Tailscale")
                        Spacer()
                        if tailnet.signing { ProgressView() }
                    }
                }
                .disabled(tailnet.signing)
                .accessibilityIdentifier("tailnet-sheet-sign-in")
                if case .failed(let reason) = tailnet.state {
                    Text(reason).font(.footnote).foregroundStyle(.red)
                }
            case .starting:
                LabeledContent("Fleet’s connection", value: "Connecting…").accessibilityIdentifier("tailnet-state")
            case .signingIn:
                LabeledContent("Fleet’s connection", value: "Signing in…").accessibilityIdentifier("tailnet-state")
            case .signedOut:
                LabeledContent("Fleet’s connection") { Text("Signed out by Tailscale").foregroundStyle(.orange) }
                    .accessibilityIdentifier("tailnet-state")
                Button { Task { await tailnet.signIn() } } label: {
                    HStack {
                        Text("Sign In Again")
                        Spacer()
                        if tailnet.signing { ProgressView() }
                    }
                }
                .disabled(tailnet.signing)
            case .running(let name, let net):
                LabeledContent("Fleet’s connection") { Text("On").fontWeight(.semibold).foregroundStyle(.green) }
                    .accessibilityIdentifier("tailnet-state")
                LabeledContent("Shows up in Tailscale as", value: name).accessibilityIdentifier("tailnet-name")
                if !net.isEmpty { LabeledContent("Tailnet", value: net) }
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text(footer)
        }
        if tailnet.isRunning, !store.saved.isEmpty {
            Section("How each Mac is reached") {
                ForEach(store.saved) { mac in
                    let path = tailnet.paths[mac.name]
                    LabeledContent {
                        Text(path?.words ?? "asking…")
                    } label: {
                        HStack(spacing: 8) {
                            Dot(level: path?.level ?? .off)
                            Text(mac.machine.name)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("tailnet-path \(mac.name)")
                }
            }
            // Asked again every quarter minute while the sheet is open: a relay can turn direct, or the other way.
            .task {
                while !Task.isCancelled {
                    await tailnet.reach(store.saved.map(\.name))
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        }
        if tailnet.isOn {
            Section {
                Button("Sign Out of Tailscale", role: .destructive) { confirming = true }
                    .accessibilityIdentifier("tailnet-sign-out")
                    .confirmationDialog("Sign Fleet out of Tailscale?", isPresented: $confirming, titleVisibility: .visible) {
                        Button("Sign Out", role: .destructive) { Task { await tailnet.signOut() } }
                    } message: {
                        Text("Fleet leaves your tailnet and forgets its keys. Until it signs in again, it goes through the Tailscale app on this iPhone.")
                    }
            }
        }
    }

    private var footer: String {
        switch tailnet.state {
        case .running: "Fleet connects only while it’s open. The Tailscale app on this iPhone can stay off."
        case .signedOut: "Tailscale ends a device’s sign-in after 180 days, unless key expiry is off for it on Tailscale’s admin page. Until then Fleet goes through the Tailscale app on this iPhone."
        default: "Fleet can join your Tailscale as a device of its own, so your Macs answer even when the Tailscale app on this iPhone is off. It connects only while Fleet is open."
        }
    }
}

/// A second Tailscale account for Fleet, once it is signed in to a first: Add Another Account…, which signs in on Tailscale's page
/// without the sign-in Safari keeps; then how Fleet shows up there, and Sign Out. Fleet is a device of its own in each.
private struct SecondAccountSection: View {
    @State private var confirming = false
    private var tailnet: Tailnet { .second }

    var body: some View {
        if tailnet.isOn || Tailnet.shared.isOn {
            Section {
                switch tailnet.state {
                case .off, .failed:
                    Button { Task { await tailnet.signIn() } } label: {
                        HStack {
                            Label("Add Another Account\u{2026}", systemImage: "plus")
                            Spacer()
                            if tailnet.signing { ProgressView() }
                        }
                    }
                    .disabled(tailnet.signing)
                    .accessibilityIdentifier("tailnet-add-account")
                    if case .failed(let reason) = tailnet.state {
                        Text(reason).font(.footnote).foregroundStyle(.red)
                    }
                case .starting:
                    LabeledContent("Fleet\u{2019}s connection", value: "Connecting\u{2026}").accessibilityIdentifier("tailnet-state-2")
                case .signingIn:
                    LabeledContent("Fleet\u{2019}s connection", value: "Signing in\u{2026}").accessibilityIdentifier("tailnet-state-2")
                case .signedOut:
                    LabeledContent("Fleet\u{2019}s connection") { Text("Signed out by Tailscale").foregroundStyle(.orange) }
                        .accessibilityIdentifier("tailnet-state-2")
                    Button { Task { await tailnet.signIn() } } label: {
                        HStack {
                            Text("Sign In Again")
                            Spacer()
                            if tailnet.signing { ProgressView() }
                        }
                    }
                    .disabled(tailnet.signing)
                case .running(let name, let net):
                    LabeledContent("Fleet\u{2019}s connection") { Text("On").fontWeight(.semibold).foregroundStyle(.green) }
                        .accessibilityIdentifier("tailnet-state-2")
                    LabeledContent("Shows up in Tailscale as", value: name)
                    if !net.isEmpty { LabeledContent("Tailnet", value: net) }
                    let computers = tailnet.peers.filter { ["macOS", "linux", "windows"].contains($0.os) }
                    LabeledContent("Computers", value: "\(computers.filter(\.online).count) of \(computers.count) online")
                }
                if tailnet.isOn {
                    Button("Sign Out of This Account", role: .destructive) { confirming = true }
                        .accessibilityIdentifier("tailnet-sign-out-2")
                        .confirmationDialog("Sign Fleet out of this account?", isPresented: $confirming, titleVisibility: .visible) {
                            Button("Sign Out", role: .destructive) { Task { await tailnet.signOut() } }
                        } message: {
                            Text("Fleet leaves this tailnet and forgets its keys there. Your first account stays on.")
                        }
                }
            } header: {
                Text("Second Tailscale account")
            } footer: {
                Text("Fleet is a device of its own in each account, both at once, while Fleet is open. The Tailscale app on this iPhone can be on either one, or off.")
            }
        }
    }
}

extension Status.TailnetDevice {
    /// What the tailnet's list says it is, in a word, and its symbol.
    var kind: String { switch os { case "macOS": "Mac"; case "windows": "Windows"; default: "Linux" } }
    var symbol: String { switch os { case "macOS": "laptopcomputer"; case "windows": "pc"; default: "server.rack" } }
}
