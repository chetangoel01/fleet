// The ways to one computer (`Saved.ways`): the line under its name on its page that says how Fleet reached it, and
// behind it the sheet with every way, whether each answers now and how quickly, and Add Address….

import SwiftUI

extension Saved.Way {
    /// What the way is, in a word or two: the home network, Tailscale (with the account's name while Fleet is in two), or an
    /// address typed for it on the open internet.
    var kind: String {
        if home { return "Home Wi\u{2011}Fi" }
        guard overTailscale else { return "Internet" }
        return Tailnet.account(of: host).map { "Tailscale · \($0)" } ?? "Tailscale"
    }

    /// A Tailscale address or name, which only a tailnet reaches.
    var overTailscale: Bool {
        let lower = host.lowercased()
        return isTailscaleAddress(host) || lower.hasPrefix("fd7a:115c:a1e0:") || lower.hasSuffix(".ts.net") || !lower.contains(".") && !lower.contains(":")
    }

    /// "At home, over Wi‑Fi", "Over Tailscale", "Over Tailscale · Work": how Fleet reached the computer, for its page.
    var reached: String {
        if home { return "At home, over Wi\u{2011}Fi" }
        return overTailscale ? "Over \(kind)" : "Over the internet"
    }

    var symbol: String { home ? "house.fill" : overTailscale ? "point.3.connected.trianglepath.dotted" : "globe" }
}

/// Under a computer's name on its page, while it answers: how Fleet reached it this time. A tap opens every way to it.
struct WaysLine: View {
    var mac: Mac
    var open: () -> Void

    var body: some View {
        let way = mac.saved.way
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: way.symbol)
                Text(way.reached)
                Image(systemName: "chevron.right").font(.caption2.weight(.bold)).opacity(0.6)
            }
            .font(.footnote.weight(.semibold))
            .padding(.vertical, 5)
            .padding(.horizontal, 11)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .contentTransition(.opacity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .accessibilityLabel("\(way.reached). Ways in")
        .accessibilityIdentifier("ways-in")
        .animation(.easeOut(duration: 0.2), value: way)
    }
}

/// Every way to one computer, each asked on its own when the sheet opens: a green dot and how long it took for one that
/// answers, a grey one and why for one that does not, a tick on the way Fleet uses now. Fleet learns these from the
/// computer's own answers; an address typed here (Add Address…) is one more, which a swipe takes away again.
struct WaysSheet: View {
    var name: String
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var heard: [URL: Probe] = [:]
    @State private var asking = 0
    @State private var adding = false
    @State private var entered = ""

    /// What one way said when asked from the sheet.
    struct Probe: Equatable {
        var answered: Bool
        var ms = 0
        var why = ""
    }

    var body: some View {
        let saved = store.saved.first { $0.name == name }
        let shown = saved?.shown ?? name
        NavigationStack {
            List {
                if let saved {
                    let ways = saved.ways, used = saved.way
                    // Typed for it, but not a way yet: a home address before its certificate is known.
                    let waiting = (saved.typed ?? []).filter { typed in !ways.contains { $0.host == Saved.host(typed) } }
                    Section {
                        ForEach(ways, id: \.url) { way in
                            row(way, used: way == used && saved.via != nil)
                                .deleteDisabled(!isTyped(way, saved))
                        }
                        .onDelete { offsets in remove(offsets.map { ways[$0].host }) }
                        ForEach(waiting, id: \.self) { typed in
                            HStack(spacing: 10) {
                                Dot(level: .off)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Home Wi\u{2011}Fi")
                                    Text(Saved.host(typed)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 12)
                                Text("after its first answer").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { offsets in remove(offsets.map { Saved.host(waiting[$0]) }) }
                        Button {
                            entered = ""
                            adding = true
                        } label: {
                            Label("Add Address\u{2026}", systemImage: "plus")
                        }
                        .accessibilityIdentifier("add-address")
                    } footer: {
                        Text("Fleet learns these from \(shown) itself and asks them all at once, the home network first. At home, \(shown) shows its own certificate before Fleet sends its key.")
                    }
                }
            }
            .navigationTitle("Ways in to \(shown)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await probe() }
            .task(id: asking) { await probe() }
            .alert("Add Address", isPresented: $adding) {
                TextField("192.168.1.20 or a name", text: $entered)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityIdentifier("new-address")
                Button("Add") { add() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Another address \(shown) answers at: on your home network, or in another Tailscale account.")
            }
        }
    }

    private func row(_ way: Saved.Way, used: Bool) -> some View {
        let probe = heard[way.url]
        return HStack(spacing: 10) {
            if let probe { Dot(level: probe.answered ? .ok : .off) } else { ProgressView().controlSize(.mini).frame(width: 8) }
            VStack(alignment: .leading, spacing: 1) {
                Text(way.kind)
                Text(way.host).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if let probe {
                Text(probe.answered ? duration(probe.ms) : probe.why).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            Image(systemName: "checkmark").font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor).opacity(used ? 1 : 0)
                .accessibilityHidden(!used)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("way \(way.host)")
        .accessibilityValue(used ? "in use" : probe?.answered == true ? "answers" : "")
    }

    private func isTyped(_ way: Saved.Way, _ saved: Saved) -> Bool {
        (saved.typed ?? []).contains { Saved.host($0) == way.host } && way.host != Saved.host(saved.name) && way.host != saved.lanHost
    }

    private func duration(_ ms: Int) -> String {
        ms < 1000 ? "\(max(ms, 1)) ms" : (Double(ms) / 1000).formatted(.number.precision(.fractionLength(1))) + " s"
    }

    /// Asks every way on its own, at once, and how long each takes.
    private func probe() async {
        guard let saved = store.saved.first(where: { $0.name == name }) else { return }
        let key = store.key
        heard = heard.filter { url, _ in saved.ways.contains { $0.url == url } }
        await withTaskGroup(of: (URL, Fetched?, Int).self) { group in
            for way in saved.ways {
                let machine = saved.machine(way), url = way.url
                // Nil for a way that takes nothing without the key, when there is none.
                guard !way.needsKey || key != nil else { group.addTask { (url, nil, 0) }; continue }
                group.addTask {
                    let start = ContinuousClock.now
                    let answer = await fetch(machine, key: key)
                    return (url, answer, Int((ContinuousClock.now - start) / .milliseconds(1)))
                }
            }
            for await (url, answer, ms) in group {
                let probe = switch answer {
                case .some(.status), .some(.watcher): Probe(answered: true, ms: ms)
                case nil: Probe(answered: false, why: "needs Fleet\u{2019}s key")
                case .some(.failed(let why)) where why == keyNeeded: Probe(answered: false, why: "needs Fleet\u{2019}s key")
                case .some(.failed(let why)) where why == notPaired: Probe(answered: false, why: "not let in")
                default: Probe(answered: false, why: "no answer")
                }
                withAnimation(.easeOut(duration: 0.2)) { heard[url] = probe }
            }
        }
    }

    /// Takes an address typed in: an IP address or a name, with or without a port, which is left to the way's kind.
    private func add() {
        var address = entered.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["http://", "https://"] where address.hasPrefix(scheme) { address.removeFirst(scheme.count) }
        while address.hasSuffix("/") { address.removeLast() }
        let host = Saved.host(address)
        guard !host.isEmpty, Saved.valid(host) || host.contains(":"),
              let index = store.saved.firstIndex(where: { $0.name == name }),
              !store.saved[index].ways.contains(where: { $0.host == host }),
              !(store.saved[index].typed ?? []).contains(where: { Saved.host($0) == host }) else { return }
        store.saved[index].typed = (store.saved[index].typed ?? []) + [host]
        asking += 1
        Task { await store.refresh(named: name) }
    }

    private func remove(_ hosts: [String]) {
        guard let index = store.saved.firstIndex(where: { $0.name == name }) else { return }
        let left = (store.saved[index].typed ?? []).filter { !hosts.contains(Saved.host($0)) }
        store.saved[index].typed = left.isEmpty ? nil : left
        Task { await store.refresh(named: name) }
    }
}
