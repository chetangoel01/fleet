// The window's Downloads page, as the iPhone shows downloads (`iOS/Downloads.swift`): each Mac's unfinished
// downloads sorted onto shelves by qBittorrent's category, each with a bar, then what Radarr and Sonarr have
// downloaded and not imported. Above them, on a Mac whose helper takes the commands, Pause All or Resume All and
// the speed cap, sent with this Mac's key.

import SwiftUI

/// The key this Mac made for the helpers (Copy iPhone Key), which every helper that takes commands holds. Nil until made.
func helperKey() -> String? {
    let key = (try? String(contentsOfFile: NSHomeDirectory() + "/" + keyFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return key.utf8.count >= 32 ? key : nil
}

struct DownloadsPage: View {
    var contents: Contents

    var body: some View {
        let shown = fleet.macs.filter { mac in
            guard let downloads = mac.status?.downloads else { return false }
            return !(downloads.items ?? []).isEmpty || !(downloads.imports?.items ?? []).isEmpty
        }
        if shown.isEmpty {
            // A helper that could not read qBittorrent says so in the menu's rows; with none, there is nothing unfinished.
            if let row = contents.rows.first(where: { $0.title == "Downloads" }) {
                Box(title: "Downloads", symbol: "arrow.down.circle", value: row.value, level: row.level) { Rows(rows: row.children).tile() }
            } else {
                ContentUnavailableView("No downloads", systemImage: "arrow.down.circle", description: Text("qBittorrent has nothing unfinished."))
                    .frame(maxWidth: .infinity, minHeight: 400)
            }
        } else {
            VStack(alignment: .leading, spacing: 24) {
                // Downloads are on m1-server alone today; a second Mac's box says whose it is.
                ForEach(shown) { DownloadBox(mac: $0, named: shown.count > 1) }
            }
        }
    }
}

/// One Mac's downloads: movies first, then TV, books and anything else, each shelf's furthest along first; then the
/// imports; then a button to open qBittorrent.
private struct DownloadBox: View {
    var mac: Mac
    var named: Bool

    var body: some View {
        let downloads = mac.status?.downloads
        let items = (downloads?.items ?? []).sorted { (shelf($0).order, -$0.pct) < (shelf($1).order, -$1.pct) }
        let imports = downloads?.imports?.items ?? []
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "arrow.down.circle").foregroundStyle(.secondary).frame(width: 18)
                Text(named ? "Downloads on \(mac.machine.name)" : "Downloads").font(.headline)
                Spacer()
                // The cap is on its own button where there is one, so the speed alone here.
                let capped = downloads?.capBytesPerS != nil && helperKey() != nil
                Text(summary(downloads, items, cap: !capped)).foregroundStyle(.secondary).monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.smooth(duration: 0.25), value: summary(downloads, items, cap: !capped))
                DownloadControls(mac: mac)
            }
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.name) { index, item in
                    if index > 0 { Divider().padding(.leading, 40) }
                    DownloadLine(item: item)
                }
                if !imports.isEmpty {
                    if !items.isEmpty { Divider().padding(.vertical, 4) }
                    Rows(rows: imports.map { item in
                        let state = importState(item)
                        return Row(title: item.title, value: state.words, level: state.level, dot: state.level ?? .off, note: item.reason ?? item.app)
                    })
                }
            }
            .tile()
            .animation(.smooth(duration: 0.25), value: items.map(\.name))
            if let address = mac.machine.address, let url = URL(string: "http://\(address):8080") {
                Act(row: Row(title: "Open qBittorrent", action: .open(url)))
            }
        }
    }

    /// Beside the title: the speed of all of them and, with `cap`, the cap in force ("4.2 MB/s · cap 5 MB/s"), or Paused.
    private func summary(_ downloads: Status.Downloads?, _ items: [Status.Download], cap shown: Bool) -> String {
        if downloads?.paused == true { return "Paused" }
        if items.isEmpty { return "" }
        let speed = rate(downloads?.bytesPerS ?? items.reduce(0) { $0 + $1.bytesPerS })
        guard shown, let cap = downloads?.capBytesPerS, cap > 0 else { return speed }
        return "\(speed) · cap \(capWords(cap))"
    }
}

/// One download: its shelf's symbol, its name, how far it is and a bar. One that is not fetching (paused, queued,
/// stalled, checking) has a grey bar and a faint symbol; one in error says so in red.
private struct DownloadLine: View {
    var item: Status.Download

    var body: some View {
        let place = shelf(item)
        let quiet = item.state != nil && item.state != "downloading"
        HStack(spacing: 12) {
            Image(systemName: place.symbol).font(.title3).foregroundStyle(.secondary).frame(width: 28).opacity(quiet ? 0.5 : 1)
                .help(place.title)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                    Spacer(minLength: 12)
                    Text(progress(item)).foregroundStyle(item.state == "error" ? Color.red : .secondary).monospacedDigit()
                }
                ProgressView(value: Double(item.pct), total: 100).tint(quiet ? Color.gray : .accentColor)
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(place.title), \(item.name)")
        .accessibilityValue(progress(item))
    }
}

/// The caps offered, in MB a second; 0 is none. The helper takes these and no others (`downloadCaps` in fleetd).
private let caps = [0, 1, 2, 5, 10, 25]

/// Pause All or Resume All, and the speed cap. Only for a Mac whose helper reports qBittorrent's limit, which is one
/// that takes these commands, and while this Mac has the helpers' key. Pause and resume touch only unfinished
/// downloads. A click shows its outcome at once, as on the iPhone (Pause All turns into Resume All, the cap into the
/// one chosen), and the button spins until the helper has answered; that Mac is then asked again, and its answer takes
/// over. A refusal beeps and puts back what was there.
private struct DownloadControls: View {
    var mac: Mac
    @State private var busy = false
    @State private var wantedPause: Bool?       // clicked, until the Mac's next answer says how it went
    @State private var wantedCap: Int?

    var body: some View {
        if let downloads = mac.status?.downloads, let cap = downloads.capBytesPerS, let key = helperKey() {
            let paused = wantedPause ?? (downloads.paused == true)
            let capped = wantedCap ?? (cap > 0 ? max(1, Int((cap / 1_000_000).rounded())) : 0)
            HStack(spacing: 6) {
                if !(downloads.items ?? []).isEmpty {
                    Button { send(paused ? "resume" : "pause", key: key) { wantedPause = !paused } } label: {
                        Label(paused ? "Resume All" : "Pause All", systemImage: paused ? "play.fill" : "pause.fill")
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                Menu {
                    Picker("Speed Cap", selection: Binding(get: { capped }, set: { choice in send("cap/\(choice)", key: key) { wantedCap = choice } })) {
                        ForEach(caps, id: \.self) { Text($0 == 0 ? "No Cap" : "\($0) MB/s").tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(capped > 0 ? "Cap \(capped) MB/s" : "No Cap", systemImage: "gauge.with.dots.needle.33percent")
                }
                .fixedSize()
                if busy { ProgressView().controlSize(.small) }
            }
            .fixedSize()        // whole names: Pause All was cut to "Pau…" beside the speed (mini, 2026-12-09)
            .disabled(busy)
            // The answer to the ask that follows the click: from here the Mac says what is so.
            .onChange(of: mac.pending) { _, pending in
                if !pending && !busy { withAnimation(.smooth(duration: 0.25)) { wantedPause = nil; wantedCap = nil } }
            }
        }
    }

    private func send(_ what: String, key: String, wanted: () -> Void) {
        busy = true
        withAnimation(.smooth(duration: 0.25)) { wanted() }
        Task {
            let worked = await command(mac.machine, "downloads/\(what)", key: key, timeout: 20)
            if !worked {
                NSSound.beep()
                withAnimation(.smooth(duration: 0.25)) { wantedPause = nil; wantedCap = nil }
            }
            busy = false
            fleet.refresh()
        }
    }
}
