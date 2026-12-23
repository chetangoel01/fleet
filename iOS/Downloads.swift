// The downloads, under the cards: what m1-server's menu in SwiftBar shows, on the phone. Each Mac's unfinished
// downloads, sorted into movies, TV, books and audiobooks by the category qBittorrent holds them under, then what
// Radarr and Sonarr have downloaded and not yet imported. On a Mac that takes this iPhone's commands the title
// has Pause All or Resume All, and the speed cap.

import SwiftUI

/// A panel for each Mac with unfinished downloads or imports, while it has any.
struct Downloads: View {
    var macs: [Mac]

    var body: some View {
        // A Mac whose imports could not be read is shown too, to say so: until 2026-12-23 that read as none to import.
        let shown = macs.filter { mac in
            guard let downloads = mac.status?.downloads else { return false }
            return !(downloads.items ?? []).isEmpty || !(downloads.imports?.items ?? []).isEmpty || downloads.imports?.state == "unknown"
        }
        ForEach(shown) { mac in
            // Downloads are on m1-server alone today; a second Mac's panel says whose it is.
            DownloadPanel(mac: mac, named: shown.count > 1)
        }
    }
}

/// One Mac's downloads: movies first, then TV, books and anything else, each shelf's fullest first; then the imports.
private struct DownloadPanel: View {
    var mac: Mac
    var named: Bool

    var body: some View {
        let downloads = mac.status?.downloads
        // Keyed by name, numbered from the second of a name: two downloads of one name shared a row (until 2026-12-23).
        let items = keyed((downloads?.items ?? []).sorted { (shelf($0).order, -$0.pct) < (shelf($1).order, -$1.pct) }) { $0.name }
        let imports = keyed(downloads?.imports?.items ?? []) { "\($0.app) \($0.title)" }
        let unreadImports = downloads?.imports?.state == "unknown" ? downloads?.imports : nil
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Downloads").font(.title2.bold())
                    if named { Text(mac.machine.name).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer()
                Text(summary(downloads, items.map(\.item))).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    .contentTransition(.numericText())
                DownloadControls(mac: mac)
            }
            Panel(inset: 56) {
                ForEach(items) { DownloadLine(item: $0.item) }
                ForEach(imports) { entry in
                    let item = entry.item, state = importState(item)
                    Line(title: item.title, value: state.words, level: state.level, note: item.reason, service: item.app)
                }
                if let unreadImports { Line(unread("Imports", unreadImports.error)) }
            }
        }
        .animation(.smooth(duration: 0.25), value: items.map(\.id))
    }

    /// Beside the title: the speed of all of them and the cap in force ("4.2 MB/s · cap 5 MB/s"), or Paused.
    private func summary(_ downloads: Status.Downloads?, _ items: [Status.Download]) -> String {
        if downloads?.paused == true { return "Paused" }
        if items.isEmpty { return "" }
        let speed = rate(downloads?.bytesPerS ?? items.reduce(0) { $0 + $1.bytesPerS })
        guard let cap = downloads?.capBytesPerS, cap > 0 else { return speed }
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
            ServiceIcon(name: place.title, size: 28, symbol: place.symbol).opacity(quiet ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(progress(item)).foregroundStyle(item.state == "error" ? Color.red : .secondary).monospacedDigit()
                }
                ProgressView(value: Double(item.pct), total: 100).tint(quiet ? Color.gray : .accentColor)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(place.title), \(item.name)")
        .accessibilityValue(progress(item))
    }
}

/// The caps offered, in MB a second; 0 is none. The helper takes these and no others (`downloadCaps` in fleetd).
private let caps = [0, 1, 2, 5, 10, 25]

/// Pause All or Resume All, and the speed cap, beside a Mac's downloads: a pause glyph, or a tinted play glyph while
/// all are paused, and a gauge, tinted while a cap is on, that opens the caps. Pause and resume touch only unfinished
/// downloads. Only for a Mac whose helper reports qBittorrent's limit, which is one that takes these commands, and
/// that holds this iPhone's key. The glyph pressed spins until the helper has answered; the cap's tick moves at once and
/// moves back if the helper refuses.
private struct DownloadControls: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var wantedPause: Bool?
    @State private var wantedCap: Int?
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        if let downloads = mac.status?.downloads, let cap = downloads.capBytesPerS, store.commands(mac) {
            let paused = wantedPause ?? (downloads.paused == true)
            // The cap offered that is in force, or nil for one set elsewhere, which ticks none of them and is named as it
            // is: rounded to whole MB a second with a floor of 1, a cap under 1.5 MB/s read 1 MB/s (until 2026-12-23).
            let capped: Int? = wantedCap ?? (cap > 0 ? wholeMegabytes(cap).flatMap { caps.contains($0) ? $0 : nil } : 0)
            let on = capped.map { $0 > 0 } ?? true
            HStack(spacing: -8) {
                if !(downloads.items ?? []).isEmpty {
                    Button {
                        send(paused ? "resume" : "pause") { wantedPause = !paused }
                    } label: {
                        glyph(paused ? "play.fill" : "pause.fill", tinted: paused, waiting: busy && wantedPause != nil)
                    }
                    .buttonStyle(Pressable(scale: 0.88))
                    .accessibilityLabel(paused ? "Resume all" : "Pause all")
                    .accessibilityIdentifier("pause downloads \(mac.machine.name)")
                }
                Menu {
                    Picker("Speed Cap", selection: Binding(get: { capped ?? -1 }, set: { new in
                        send("cap/\(new)") { wantedCap = new }
                    })) {
                        ForEach(caps, id: \.self) { Text($0 == 0 ? "No Cap" : "\($0) MB/s").tag($0) }
                    }
                } label: {
                    glyph("gauge.with.dots.needle.33percent", tinted: on, waiting: busy && wantedCap != nil)
                }
                .accessibilityLabel(on ? "Speed cap, \(capped.map { "\($0) MB/s" } ?? capWords(cap))" : "Speed cap, none")
                .accessibilityIdentifier("cap downloads \(mac.machine.name)")
            }
            .disabled(busy)
            .padding(.trailing, -12)        // the glyphs line up with the panel's edge, not their tap area's
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
        }
    }

    private func glyph(_ name: String, tinted: Bool, waiting: Bool) -> some View {
        ZStack {
            if waiting {
                ProgressView()
            } else {
                Image(systemName: name).contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(tinted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }

    /// Sends a choice, then lets the Mac's next status, which the store asks for, say how it went.
    private func send(_ what: String, wanted: () -> Void) {
        busy = true
        outcome = nil
        withAnimation(.smooth(duration: 0.25)) { wanted() }
        Task {
            outcome = await store.downloads(what, on: mac)
            withAnimation(.smooth(duration: 0.25)) { wantedPause = nil; wantedCap = nil; busy = false }
        }
    }
}
