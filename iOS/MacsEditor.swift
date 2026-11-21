// The Macs the phone asks: added by their names on the tailnet, in the order the overview shows them.

import SwiftUI

struct MacsEditor: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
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
                            Toggle(isOn: $mac.alwaysOn) { Text(mac.name) }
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
                        TextField("m1-server", text: $name)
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
                    Text("Its name on your tailnet. The Mac needs Fleet's helper, with Tailscale forwarding port 4791 to it.")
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

    private func add(_ entered: String) {
        store.saved.append(Saved(name: entered))
        name = ""
        Task { await store.refresh() }
    }
}
