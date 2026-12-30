// Settings: the computers Fleet asks, in the order the overview shows them, each with how it answered and a bell for
// whether it warns when it goes quiet; Fleet's own Tailscale accounts; the Face ID lock and Fleet's key; the version.
// Adding a computer, and each account, are a level down. Names say what a row is and values say its state: a sentence
// shows only when something is wrong.

import SwiftUI

/// Where Settings opens: at its top, or at Add Computer (the first screen's Add by Tailscale Address).
enum SettingsOpen: Identifiable {
    case top, add
    var id: Self { self }
}

struct SettingsSheet: View {
    /// A page a level down.
    enum Page: Hashable {
        case add
        case account(Int)
    }

    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page]

    /// `adding` opens it at Add Computer, as the first screen's Add by Tailscale Address does.
    init(adding: Bool = false) { _path = State(initialValue: adding ? [.add] : []) }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ComputersSection()
                TailscaleSection()
                Section {
                    RemoteLockRow()
                    KeyRow()
                }
                Section {
                    LabeledContent("Version", value: Self.version)
                        .accessibilityIdentifier("version")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { if !store.saved.isEmpty { EditButton() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .add: AddComputer()
                case .account(let slot): AccountPage(tailnet: Tailnet.accounts[slot])
                }
            }
        }
        // How each computer is reached across each account Fleet is in, asked again every quarter minute while the sheet
        // is open: a relay can turn direct, or the other way. Here, so a page pushed over the list doesn't stop it.
        .task {
            while !Task.isCancelled {
                let names = store.saved.map(\.name)
                for account in Tailnet.accounts where account.isRunning && !names.isEmpty { await account.reach(names) }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// "0.4.3 (1) · 51df4e3": the version, the build number and the commit it was built from, with a + when the
    /// checkout had changes not yet committed. The commit is left out of a build made without git. Builds between
    /// releases share a version, so the commit is what tells them apart.
    static let version: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = [info["CFBundleShortVersionString"] as? String, (info["CFBundleVersion"] as? String).map { "(\($0))" }]
            .compactMap { $0 }.joined(separator: " ")
        return [version, info["FleetCommit"] as? String].compactMap { $0 }.joined(separator: " · ")
    }()
}

// MARK: Your computers

/// Each computer added, then Add Computer. A swipe deletes one; Edit moves them.
private struct ComputersSection: View {
    @Environment(Store.self) private var store

    var body: some View {
        Section {
            ForEach(store.saved) { saved in ComputerRow(saved: saved) }
                .onDelete { store.saved.remove(atOffsets: $0) }
                .onMove { store.saved.move(fromOffsets: $0, toOffset: $1) }
            NavigationLink(value: SettingsSheet.Page.add) {
                Label("Add Computer", systemImage: "plus")
            }
            .accessibilityIdentifier("add-computer")
        } header: {
            if !store.saved.isEmpty { Text("Your computers") }
        }
    }
}

/// One computer: its dot, its name, how it answered last ("Home Wi‑Fi", "Tailscale · direct") or that it doesn't, and its
/// bell. The dot shows at once whether a name just added answers, the likeliest mistake here.
private struct ComputerRow: View {
    var saved: Saved
    @Environment(Store.self) private var store

    var body: some View {
        let mac = store.macs.first { $0.id == saved.name }
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Dot(level: saved.watcher == true ? (store.pi == nil ? .off : store.piAnswering ? .ok : .bad) : mac?.level ?? .off)
                VStack(alignment: .leading, spacing: 1) {
                    Text(saved.machine.name)
                    caption(mac)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("computer \(saved.name)")
            Spacer(minLength: 0)
            WarnBell(name: saved.name)
        }
    }

    /// What is under its name: a sample says so; one that doesn't answer says that; one that does, the way it answered and,
    /// over Fleet's own Tailscale, whether directly or through a relay; until its first answer, the address it was added
    /// by where that is not the name shown.
    @ViewBuilder private func caption(_ mac: Mac?) -> some View {
        let answered = mac?.status != nil || saved.watcher == true && store.piAnswering
        if saved.sample != nil {
            Text("Sample")
        } else if mac?.failure != nil, !answered {
            Text("Not answering")
        } else if answered {
            let way = saved.way
            Label {
                Text(way.kind + (way.home || !way.overTailscale ? "" : Self.path(saved.name)))
            } icon: {
                Image(systemName: way.symbol)
            }
            .labelStyle(Tight())
        } else if saved.name != saved.machine.name {
            Text(saved.name)
        }
    }

    /// " · direct" or " · relay", once an account Fleet is in has pinged it.
    private static func path(_ name: String) -> String {
        switch Tailnet.accounts.lazy.compactMap({ $0.paths[name] }).first(where: { $0 != .notFound }) {
        case .direct: " · direct"
        case .relay: " · relay"
        default: ""
        }
    }

    /// An icon and its words close together, as a caption's.
    private struct Tight: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
        }
    }
}

/// Whether Fleet warns when this computer goes quiet, stopping answering or running on its battery: a bell, on or struck
/// through. Fleet sets it from the computer's first answer (on, unless it has a battery), until a tap here decides.
private struct WarnBell: View {
    var name: String
    @Environment(Store.self) private var store

    var body: some View {
        // Each switch finds its computer by name: a binding into the list by place read past its end once the last one was
        // deleted, and the app stopped (2026-12-29, in testWiFiPairing).
        let on = Binding(get: { store.saved.first { $0.name == name }?.alwaysOn ?? false },
                         set: { on in
                             guard let index = store.saved.firstIndex(where: { $0.name == name }) else { return }
                             // One change for both: each change to the list saves it and tells the Pi.
                             var updated = store.saved[index]
                             updated.alwaysOn = on
                             updated.guessing = nil
                             store.saved[index] = updated
                         })
        Button { on.wrappedValue.toggle() } label: {
            Image(systemName: on.wrappedValue ? "bell.fill" : "bell.slash")
                .font(.body)
                .foregroundStyle(on.wrappedValue ? Color.accentColor : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityRepresentation { Toggle("Warn when quiet", isOn: on) }
        .accessibilityIdentifier(name)
    }
}

// MARK: Adding a computer

/// The computers on this Wi‑Fi to pair with, the tailnet's not added yet, and a field for an address or name. Back to
/// Settings once one is added, where it shows with its dot.
private struct AddComputer: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picked: Nearby?          // the computer on this Wi‑Fi being paired with
    @State private var before = 0               // how many computers there were when the page opened
    @FocusState private var typing: Bool

    var body: some View {
        let entered = name.trimmingCharacters(in: .whitespaces)
        let addable = Saved.valid(entered) && !store.saved.contains { $0.name.lowercased() == entered.lowercased() }
        let tailnet = onTailnet, elsewhere = inSecondAccount
        List {
            NearbySection(picked: $picked)
            Section {
                ForEach(tailnet, id: \.address) { device in
                    TailnetRow(device: device) { add(device) }
                }
                // The second account's, which no helper here lists: a computer already added by another way gets this one
                // too, as one card with two ways in.
                ForEach(elsewhere, id: \.address) { device in
                    TailnetRow(device: device, account: Tailnet.second.account) { add(device, second: true) }
                }
                // With nothing to list, Fleet's own Tailscale is the way to see the tailnet's computers.
                if tailnet.isEmpty, elsewhere.isEmpty, !Tailnet.shared.isOn {
                    Button { Task { await Tailnet.shared.signIn() } } label: {
                        HStack {
                            Text("Sign In to List Them")
                            Spacer()
                            if Tailnet.shared.signing { ProgressView() }
                        }
                    }
                    .disabled(Tailnet.shared.signing)
                    .accessibilityIdentifier("add-sign-in")
                }
                HStack {
                    TextField(tailnet.isEmpty && elsewhere.isEmpty ? "Tailscale address or name" : "Or type an address or name", text: $name)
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
                Text("On Tailscale")
            }
        }
        .navigationTitle("Add Computer")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            before = store.saved.count
            if store.saved.isEmpty { typing = true }
        }
        .pairingNearby($picked)
        // Paired: back once its sheet has said so.
        .onChange(of: picked?.id) { if picked == nil, store.saved.count > before { dismiss() } }
    }

    /// The machines on the tailnet that are not added yet, as the helpers that answered and Fleet's own connection list
    /// them, Macs first and those online first among them. A machine counts as added by its address, its tailnet name, or
    /// the name its helper gave.
    private var onTailnet: [Status.TailnetDevice] {
        var devices: [Status.TailnetDevice] = [], seen = Set<String>()
        for mac in store.macs {
            for device in mac.status?.tailnet?.devices ?? [] where seen.insert(device.address).inserted { devices.append(device) }
        }
        // Fleet's own connection lists them too, so a first sign-in shows them before any computer is added.
        if Tailnet.shared.isRunning {
            devices += Tailnet.shared.peers
                .filter { ["macOS", "linux", "windows"].contains($0.os) && seen.insert($0.address).inserted }
                .map { Status.TailnetDevice(name: $0.host.isEmpty ? $0.address : $0.host, address: $0.address, os: $0.os,
                                            online: $0.online, dns: $0.dnsName) }
        }
        let added = store.saved.flatMap { saved in
            [saved.name.lowercased(), String(saved.name.lowercased().prefix { $0 != "." }), saved.title?.lowercased()].compactMap { $0 }
        }
        let left = devices.filter { device in
            ![device.address, device.dns?.lowercased(), device.name.lowercased()].contains { name in name.map { added.contains($0) } ?? false }
        }
        return left.sorted { Self.order($0) < Self.order($1) }
    }

    /// The computers in Fleet's second Tailscale account (Macs, Linux machines and Windows PCs) not reached by any way yet,
    /// as that account's tailnet lists them. Told apart by address alone: the same name can be on both.
    private var inSecondAccount: [Status.TailnetDevice] {
        guard Tailnet.second.isRunning else { return [] }
        let known = Set(store.saved.flatMap { saved in [saved.name.lowercased()] + saved.ways.map { $0.host.lowercased() } })
        return Tailnet.second.peers
            .filter { ["macOS", "linux", "windows"].contains($0.os) && !known.contains($0.address) }
            .map { Status.TailnetDevice(name: $0.host.isEmpty ? $0.address : $0.host, address: $0.address, os: $0.os, online: $0.online, dns: $0.dnsName) }
            .sorted { Self.order($0) < Self.order($1) }
    }

    private static func order(_ device: Status.TailnetDevice) -> (Int, Int, String) {
        (device.os == "macOS" ? 0 : 1, device.online ? 0 : 1, device.name.lowercased())
    }

    private func add(_ device: Status.TailnetDevice, second: Bool = false) {
        // In the second account, one already added by its name in the first: one more way to it.
        if second, let index = store.saved.firstIndex(where: { saved in
            [saved.title, saved.name].compactMap { $0?.lowercased() }.contains(device.name.lowercased())
                || saved.title.map { device.dns?.lowercased().hasPrefix($0.lowercased() + ".") == true } == true
        }) {
            store.saved[index].typed = (store.saved[index].typed ?? []) + [device.address]
            Task { await store.refresh(named: store.saved[index].name) }
            dismiss()
            return
        }
        // A Linux machine or Windows PC is one from the start: its card has the right picture, and its page offers the helper.
        let system: String? = switch device.os { case "linux": "linux"; case "windows": "windows"; default: nil }
        withAnimation { store.saved.append(Saved(name: device.address, title: device.name, system: system, guessing: true)) }
        Task { await store.refresh() }
        dismiss()
    }

    private func add(_ entered: String) {
        withAnimation { store.saved.append(Saved(name: entered, guessing: true)) }
        name = ""
        Task { await store.refresh() }
        dismiss()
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
        .accessibilityLabel("Add \(device.name), \(device.kind), \(device.online ? "online" : "offline")\(account.map { ", in \($0)" } ?? "")")
        .accessibilityIdentifier("tailnet \(device.name)")
    }
}

// MARK: Tailscale

/// Each account Fleet is in, as a row that opens its page; until the first, Sign In to Tailscale; once in one, Add Account.
private struct TailscaleSection: View {
    var body: some View {
        let first = Tailnet.shared, second = Tailnet.second
        Section {
            ForEach(Tailnet.accounts.filter { $0.joined }, id: \.slot) { AccountRow(tailnet: $0) }
            if !first.joined {
                Button { Task { await first.signIn() } } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.title3)
                            .frame(width: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Sign In to Tailscale").foregroundStyle(.tint)
                            Text("To reach your computers from anywhere").font(.caption).foregroundStyle(Color(.secondaryLabel))
                        }
                        Spacer()
                        if first.signing { ProgressView() }
                    }
                }
                .disabled(first.signing)
                .accessibilityIdentifier("tailnet-sheet-sign-in")
                if case .failed(let reason) = first.state {
                    Text(reason).font(.footnote).foregroundStyle(.red)
                }
            } else if !second.joined {
                Button { Task { await second.signIn() } } label: {
                    HStack {
                        Label("Add Account", systemImage: "plus")
                        Spacer()
                        if second.signing { ProgressView() }
                    }
                }
                .disabled(second.signing)
                .accessibilityIdentifier("tailnet-add-account")
                if case .failed(let reason) = second.state {
                    Text(reason).font(.footnote).foregroundStyle(.red)
                }
            }
        } header: {
            Text("Tailscale")
        }
    }
}

/// One account Fleet is in: its dot, its name (once on it), and how Fleet shows up there or what it is waiting on.
private struct AccountRow: View {
    var tailnet: Tailnet

    var body: some View {
        NavigationLink(value: SettingsSheet.Page.account(tailnet.slot)) {
            HStack(spacing: 8) {
                Dot(level: tailnet.level)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tailnet.title)
                    Text(tailnet.stateWords)
                        .font(.caption)
                        .foregroundStyle(tailnet.signedOut ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                }
            }
        }
        .accessibilityIdentifier(tailnet.slot == 0 ? "tailnet-state" : "tailnet-state-2")
    }
}

/// One account: how Fleet shows up in it, how it reaches each computer there, and Sign Out. Back to Settings once it is
/// signed out.
private struct AccountPage: View {
    var tailnet: Tailnet
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    var body: some View {
        let first = tailnet.slot == 0
        List {
            Section {
                switch tailnet.state {
                case .running(let name, let net):
                    LabeledContent("Status") { Text("On").fontWeight(.semibold).foregroundStyle(.green) }
                    LabeledContent("Shows up as", value: name).accessibilityIdentifier(first ? "tailnet-name" : "tailnet-name-2")
                    if !net.isEmpty { LabeledContent("Tailnet", value: net) }
                    let computers = tailnet.peers.filter { ["macOS", "linux", "windows"].contains($0.os) }
                    if !computers.isEmpty {
                        LabeledContent("Computers", value: "\(computers.filter(\.online).count) of \(computers.count) online")
                    }
                case .signedOut:
                    LabeledContent("Status") { Text("Signed out by Tailscale").foregroundStyle(.orange) }
                    Button { Task { await tailnet.signIn() } } label: {
                        HStack {
                            Text("Sign In Again")
                            Spacer()
                            if tailnet.signing { ProgressView() }
                        }
                    }
                    .disabled(tailnet.signing)
                default:
                    LabeledContent("Status", value: tailnet.stateWords)
                }
            }
            let reached = store.saved.filter { saved in tailnet.peers.contains { $0.matches(saved.name) } }
            if tailnet.isRunning, !reached.isEmpty {
                Section("How Fleet reaches them") {
                    ForEach(reached) { saved in
                        let path = tailnet.paths[saved.name]
                        LabeledContent {
                            Text(path?.words ?? "asking…")
                        } label: {
                            HStack(spacing: 8) {
                                Dot(level: path?.level ?? .off)
                                Text(saved.machine.name)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("tailnet-path \(saved.name)")
                    }
                }
            }
            if tailnet.isOn {
                Section {
                    // Named apart from the question's own Sign Out button.
                    Button("Sign Out of \(tailnet.account ?? "Tailscale")", role: .destructive) { confirming = true }
                        .accessibilityIdentifier(first ? "tailnet-sign-out" : "tailnet-sign-out-2")
                        .confirmationDialog("Sign Fleet out of \(tailnet.title)?", isPresented: $confirming, titleVisibility: .visible) {
                            Button("Sign Out", role: .destructive) { Task { await tailnet.signOut() } }
                        } message: {
                            Text(first ? "Fleet goes through the Tailscale app on this iPhone until it signs in again."
                                       : "Your other account stays on.")
                        }
                }
            }
        }
        .navigationTitle(tailnet.title)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: tailnet.joined) { if !tailnet.joined { dismiss() } }
    }
}

private extension Tailnet {
    /// Whether Fleet is in this account, or on its way in or back: not signed out by hand, and not failed.
    var joined: Bool {
        switch state {
        case .off, .failed: false
        default: true
        }
    }

    var signedOut: Bool { if case .signedOut = state { true } else { false } }

    /// Its tailnet's name once on it; until then which account it is.
    var title: String { account ?? (slot == 0 ? "Account" : "Second Account") }

    /// How Fleet shows up in it, or what it is waiting on.
    var stateWords: String {
        switch state {
        case .running(let name, _): name
        case .starting: "Connecting…"
        case .signingIn: "Signing in…"
        case .signedOut: "Signed out by Tailscale"
        case .off, .failed: "Off"
        }
    }

    var level: Level {
        switch state {
        case .running: .ok
        case .signedOut: .warn
        default: .off
        }
    }
}

// MARK: Face ID and the key

/// Fleet's key, which sleep, container and fan commands and setting up Terminal and Files need, pasted from a Mac's Fleet
/// menu (Copy iPhone Key). Once in: "Added", or which computers want another; a tap offers Remove Key.
private struct KeyRow: View {
    @Environment(Store.self) private var store
    @State private var key = ""

    var body: some View {
        if store.key == nil {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 0) {
                    Image(systemName: "key")
                        .foregroundStyle(.tint)
                        .frame(width: 28, alignment: .leading)
                        .padding(.trailing, 12)
                    // A plain field: a pasted key is taken and cleared before it is drawn, and a secure one brings up Passwords.
                    TextField("Paste Fleet’s Key", text: $key)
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
                }
                Text("On a Mac: Fleet’s menu › Copy iPhone Key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 40)
            }
        } else {
            let other = store.macs.filter { $0.status?.helper(atLeast: "0.3.4") == true && !store.commands($0) }.map(\.machine.name)
            Menu {
                Button("Remove Key", systemImage: "trash", role: .destructive) { store.key = nil }
            } label: {
                LabeledContent {
                    Text(other.isEmpty ? "Added" : "Not the key on " + other.formatted(.list(type: .and)))
                        .foregroundStyle(other.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                } label: {
                    Label {
                        Text("Fleet’s Key").foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "key")
                    }
                }
            }
            .accessibilityIdentifier("fleet-key")
        }
    }
}

extension Status.TailnetDevice {
    /// What the tailnet's list says it is, in a word, and its symbol.
    var kind: String { switch os { case "macOS": "Mac"; case "windows": "Windows"; default: "Linux" } }
    var symbol: String { switch os { case "macOS": "laptopcomputer"; case "windows": "pc"; default: "server.rack" } }
}
