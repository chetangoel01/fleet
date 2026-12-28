// The Macs the phone asks: added by their Tailscale addresses or full names, in the order the overview shows them.

import SwiftUI

struct MacsEditor: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var key = ""
    @FocusState private var typing: Bool

    var body: some View {
        @Bindable var store = store
        let entered = name.trimmingCharacters(in: .whitespaces)
        let addable = Saved.valid(entered) && !store.saved.contains { $0.name.lowercased() == entered.lowercased() }
        NavigationStack {
            List {
                if !store.saved.isEmpty {
                    Section {
                        ForEach($store.saved) { $mac in
                            // The dot shows at once whether a name just added answers, the likeliest mistake here.
                            Toggle(isOn: $mac.alwaysOn) {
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
                Section {
                    let tailnet = onTailnet
                    ForEach(tailnet.devices, id: \.address) { device in
                        TailnetRow(device: device) { add(device) }
                    }
                    HStack {
                        TextField(tailnet.devices.isEmpty ? "Tailscale address or name" : "Or type an address or name", text: $name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.done)
                            .focused($typing)
                            .onSubmit { if addable { add(entered) } }
                        Button("Add") { add(entered) }.disabled(!addable)
                    }
                } header: {
                    Text("Add a Mac")
                } footer: {
                    let from = onTailnet.from
                    if from.isEmpty {
                        Text("Its Tailscale address (100.…) or full name, as the Tailscale app shows it. The Mac needs Fleet's helper, with Tailscale forwarding port 4791 to it.")
                    } else {
                        Text("Your tailnet's Macs and Linux machines not added yet, as Tailscale on \(from.formatted(.list(type: .and))) lists them; each is added by its Tailscale address. A Mac needs Fleet's helper, with Tailscale forwarding port 4791 to it.")
                    }
                }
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
                TailnetSection()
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

    private func add(_ device: Status.TailnetDevice) {
        withAnimation { store.saved.append(Saved(name: device.address, title: device.name)) }
        Task { await store.refresh() }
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
    var add: () -> Void

    var body: some View {
        Button(action: add) {
            HStack(spacing: 12) {
                Image(systemName: device.os == "macOS" ? "laptopcomputer" : "cpu")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).foregroundStyle(.primary)
                    Text("\(device.os == "macOS" ? "Mac" : "Linux") · \(device.online ? "online" : "offline")")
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
        .accessibilityLabel("Add \(device.name), \(device.os == "macOS" ? "Mac" : "Linux"), \(device.online ? "online" : "offline")")
        .accessibilityIdentifier("tailnet \(device.name)")
    }
}

/// TEST VERSION: Fleet's own Tailscale connection, turned on and off here, with what it has seen. The sign-in's real
/// design is still to be chosen.
private struct TailnetSection: View {
    @Environment(\.openURL) private var openURL
    @State private var showReadings = false
    private var tailnet: Tailnet { Tailnet.shared }

    var body: some View {
        Section {
            switch tailnet.state {
            case .off:
                Button("Sign In to Tailscale") { tailnet.turnOn() }
                    .accessibilityIdentifier("tailnet-on")
            case .starting:
                LabeledContent("Tailscale", value: "Connecting…").accessibilityIdentifier("tailnet-state")
            case .needsLogin(let url):
                if let url {
                    Button("Continue Sign-In") { openURL(url) }
                        .accessibilityIdentifier("tailnet-signin")
                } else {
                    LabeledContent("Tailscale", value: "Opening sign-in…").accessibilityIdentifier("tailnet-state")
                }
            case .running(let name, let address, let net):
                LabeledContent("Tailscale", value: "On as \(name)").accessibilityIdentifier("tailnet-state")
                LabeledContent("Address", value: address)
                if !net.isEmpty { LabeledContent("Tailnet", value: net) }
            case .failed(let reason):
                LabeledContent("Tailscale", value: reason).accessibilityIdentifier("tailnet-state")
                Button("Try Again") { tailnet.turnOn() }
            }
            if tailnet.on {
                DisclosureGroup("Readings", isExpanded: $showReadings) {
                    ForEach(tailnet.paths.values.sorted(), id: \.self) { path in
                        Text(path).font(.caption.monospaced())
                    }
                    ForEach(Array(tailnet.readings.suffix(40).reversed().enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                }
                Button("Sign Out of Tailscale", role: .destructive) { Task { await tailnet.signOut() } }
                    .accessibilityIdentifier("tailnet-off")
            }
        } header: {
            Text("Tailscale in Fleet (test)")
        } footer: {
            Text("Fleet signs in to Tailscale as a device of its own and reaches your Macs through it, with the Tailscale app's VPN on or off.")
        }
    }
}
