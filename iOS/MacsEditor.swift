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
                    HStack {
                        TextField("Tailscale address or name", text: $name)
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
                    Text("Its Tailscale address (100.…) or full name, as the Tailscale app shows it. The Mac needs Fleet's helper, with Tailscale forwarding port 4791 to it.")
                }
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

    private func add(_ entered: String) {
        withAnimation { store.saved.append(Saved(name: entered)) }
        name = ""
        Task { await store.refresh() }
    }
}
