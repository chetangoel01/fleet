// The first screen: what needs attention, a card per Mac, the downloads, then the services that open, as icons.

import SwiftUI

struct Overview: View {
    @Environment(Store.self) private var store
    @State private var editing = false
    @State private var refreshed = 0
    @Namespace private var cards

    var body: some View {
        NavigationStack {
            Group {
                if store.saved.isEmpty {
                    // The sheet's footer says what a Mac needs, where it can be acted on.
                    ContentUnavailableView {
                        Label("No Macs", systemImage: "macbook.and.iphone")
                    } actions: {
                        Button("Add a Mac") { editing = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    content
                }
            }
            .background(Backdrop())
            .navigationTitle("Fleet")
            .navigationSubtitle(subtitle)
            .toolbar {
                if !store.saved.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Macs", systemImage: "list.bullet") { editing = true }
                    }
                }
            }
            // A card opens into its page, and closes back into it: the system's zoom, which a drag can interrupt.
            .navigationDestination(for: String.self) { name in
                MacPage(name: name).navigationTransition(.zoom(sourceID: name, in: cards))
            }
            .sheet(isPresented: $editing) { MacsEditor() }
        }
    }

    /// The whole fleet in a few words, and when it last answered: "All well · 6:40 PM" or "Needs a look · 6:40 PM".
    /// The dots and the panel say which and how many.
    private var subtitle: String {
        guard let at = store.answeredAt else { return "" }
        let look = store.macs.contains { !$0.found.isEmpty || $0.level == .bad || $0.level == .warn }
        return "\(look ? "Needs a look" : "All well") · \(at.formatted(date: .omitted, time: .shortened))"
    }

    private var content: some View {
        let macs = store.macs
        // Each problem is said once, where its subject is: a Mac's own on its card, the rest (stopped
        // containers) here, each leading to its Mac. The store's full list is still what counts.
        let alerts = macs.flatMap { mac in
            mac.found.filter { $0.subject != mac.machine.name }.map { (mac: mac.id, name: mac.machine.name, problem: $0) }
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if !alerts.isEmpty {
                    Panel(title: "Needs attention", symbol: "exclamationmark.triangle.fill") {
                        ForEach(Array(alerts.enumerated()), id: \.offset) { _, alert in
                            NavigationLink(value: alert.mac) {
                                Line(title: alert.problem.subject, value: alert.problem.detail, level: alert.problem.level, dot: alert.problem.level,
                                     note: macs.count > 1 ? alert.name : nil, service: alert.problem.subject)
                            }
                            .buttonStyle(RowPress())
                        }
                    }
                    .transition(.opacity)
                }
                VStack(spacing: 12) {
                    ForEach(macs) { mac in
                        NavigationLink(value: mac.id) {
                            Card(mac: mac).matchedTransitionSource(id: mac.id, in: cards)
                        }
                        .buttonStyle(Pressable(scale: 0.98))
                        .contextMenu { CardMenu(mac: mac) }
                        .accessibilityIdentifier(mac.machine.name)
                    }
                }
                .animation(.snappy(duration: 0.25), value: macs.map(\.id))
                Downloads(macs: macs)
                Launcher(macs: macs)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            // The cards move down for a warning that arrives, in place of a jump.
            .animation(.snappy(duration: 0.25), value: alerts.count)
        }
        // A pull ends with a tap once every Mac has answered or given up.
        .refreshable { await store.refresh(); refreshed += 1 }
        .sensoryFeedback(.success, trigger: refreshed)
    }
}

/// What tells one Mac's state at a glance, in one short card so the fleet fits a screen: its name and power,
/// then CPU, memory and the drive closest to full as meters. One that does not answer folds to its name and
/// why, and recedes, so the ones that answer lead.
struct Card: View {
    var mac: Mac

    var body: some View {
        let waiting = mac.status == nil && mac.failure == nil
        let folded = mac.status == nil && !waiting
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                MacArt(model: mac.model, history: mac.status?.history?.points?.filter { $0.count == 5 } ?? [], off: folded)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(mac.machine.name)
                            .font(.system(size: 20, weight: folded ? .regular : .semibold))
                            .foregroundStyle(folded ? .secondary : .primary)
                            .lineLimit(1)
                        Dot(level: mac.level)
                    }
                    if let status = mac.status {
                        PowerCaption(status: status)
                    } else {
                        Text(mac.absence).font(.footnote).foregroundStyle(mac.level == .bad ? Color.red : .secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            if let status = mac.status {
                HStack(alignment: .top, spacing: 16) {
                    if let cpu = status.cpu?.usagePct {
                        let heat = status.thermal.cpuC.flatMap { $0 >= 90 ? $0 : nil }
                        Meter(value: "\(cpu)%", title: heat.map { "CPU \(Int($0.rounded()))°" } ?? "CPU", symbol: heat == nil ? "cpu" : "thermometer.high", share: Double(cpu) / 100, hot: heat != nil)
                    }
                    if let used = status.memory.usedPct {
                        Meter(value: "\(Int(used.rounded()))%", title: "Memory", symbol: "memorychip", share: used / 100, hot: (status.memory.freePct ?? 100) < 10)
                    }
                    if let disk = tightest(status) {
                        Meter(value: gigabytes(disk.freeGb), unit: " free", title: disk.name, symbol: "internaldrive", share: 1 - disk.freeGb / max(disk.totalGb, 1),
                              hot: status.lowDisks.contains { $0.name == disk.name })
                    }
                }
                .transition(.unblur)
                // The Mac's own warnings, but not the one the drive meter already shows in orange.
                let own = mac.found.filter { $0.subject == mac.machine.name && !shows(status, $0) }
                if !own.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(own.enumerated()), id: \.offset) { _, problem in ProblemLabel(problem: problem) }
                    }
                }
            } else if waiting {
                // Holds the card's height until the first answer, so the list does not jump as each lands.
                HStack(spacing: 16) {
                    Meter(value: "00%", title: "CPU", symbol: "cpu", share: 0)
                    Meter(value: "00%", title: "Memory", symbol: "memorychip", share: 0)
                    Meter(value: "000 GB", unit: " free", title: "Drive", symbol: "internaldrive", share: 0)
                }
                .redacted(reason: .placeholder)
                .transition(.unblur)
            }
        }
        .animation(.easeOut(duration: 0.25), value: mac.status == nil)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
        // Asked again: dimmed only if the answer is slow, so a quick one never flashes.
        .opacity(mac.pending && mac.status != nil ? 0.55 : 1)
        .animation(mac.pending ? .easeOut(duration: 0.3).delay(0.5) : .easeOut(duration: 0.15), value: mac.pending)
        .contentShape(Rectangle())
        .foregroundStyle(.primary)
    }
}

/// What a long press on a card offers: the Mac's one action, and its address.
struct CardMenu: View {
    var mac: Mac
    @Environment(Store.self) private var store

    var body: some View {
        if let kept = mac.status?.awake.fleet {
            if kept.on {
                Button("Stop Keeping Awake", systemImage: "cup.and.saucer") { Task { _ = await store.hold(mac, minutes: nil) } }
            } else {
                Button("Keep Awake for 2 Hours", systemImage: "cup.and.saucer.fill") { Task { _ = await store.hold(mac, minutes: 120) } }
            }
        }
        Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = mac.id }
    }
}

/// Battery and power under a Mac's name, with a glyph that says which number is the battery.
struct PowerCaption: View {
    var status: Status

    var body: some View {
        let text = summary(status)
        if !text.isEmpty {
            Label {
                Text(text)
            } icon: {
                // Orange as the Mac's dot is, which a battery running down turns.
                Image(systemName: glyph(status.power)).foregroundStyle(lowBattery(status) ? Color.orange : .secondary)
            }
            .labelStyle(.titleAndIcon)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }

    private func glyph(_ power: Status.Power) -> String {
        guard let battery = power.batteryPct else { return "powerplug" }
        if power.charging == true { return "battery.100percent.bolt" }
        switch battery {
        case 88...: return "battery.100percent"
        case 63...: return "battery.75percent"
        case 38...: return "battery.50percent"
        case 13...: return "battery.25percent"
        default: return "battery.0percent"
        }
    }
}

/// The running containers that open in a browser, as a grid of their icons straight on the shelf the way the
/// Home Screen shows apps, under each Mac's name when there are several. Each opens Safari over the tailnet. The full list, stopped
/// ones too, is on each Mac's page.
struct Launcher: View {
    var macs: [Mac]

    var body: some View {
        let groups = macs.filter { !links($0).isEmpty }
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                PanelTitle(title: "Services", symbol: "square.grid.2x2.fill")
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(groups) { mac in
                        VStack(alignment: .leading, spacing: 12) {
                            if groups.count > 1 {
                                Text(mac.machine.name).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).padding(.horizontal, 4)
                            }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 4), spacing: 16) {
                                ForEach(links(mac), id: \.url) { App(name: $0.name, url: $0.url) }
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
    }
}

/// A running container that opens in a browser, or `nil`: 6881 is the torrent port, which no browser can open.
func link(_ item: Status.Container, on host: String) -> URL? {
    guard item.state == "running", let port = item.ports?.first(where: { $0 != 6881 }) else { return nil }
    return URL(string: "http://\(host):\(port)")
}

private func links(_ mac: Mac) -> [(name: String, url: URL)] {
    (mac.status?.containers.items ?? []).compactMap { item in link(item, on: mac.id).map { (item.name, $0) } }
}

/// One service in the grid: its icon, large, and its name under it.
private struct App: View {
    var name: String
    var url: URL

    var body: some View {
        Link(destination: url) {
            VStack(spacing: 6) {
                ServiceIcon(name: name, url: url, size: 60)
                    .shadow(color: .black.opacity(0.5), radius: 5, y: 5)
                Text(shortName).font(.caption).lineLimit(1).minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable(scale: 0.92))
        .contextMenu { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = url.absoluteString } }
        .accessibilityLabel(name)
    }

    /// The name as an app's would read: its first word, capitalised, so immich_server reads Immich.
    private var shortName: String {
        let word = name.split(whereSeparator: { "_-".contains($0) }).first.map(String.init) ?? name
        return word.prefix(1).uppercased() + word.dropFirst()
    }
}

/// Unfinished downloads, while there are any.
struct Downloads: View {
    var macs: [Mac]

    var body: some View {
        let items = macs.flatMap { $0.status?.downloads?.items ?? [] }
        if !items.isEmpty {
            Panel(title: "Downloads", symbol: "arrow.down.circle.fill", value: rate(items.reduce(0) { $0 + $1.bytesPerS })) {
                ForEach(items, id: \.name) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Image(systemName: fileSymbol(item.name)).foregroundStyle(.secondary).frame(width: 22)
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 12)
                            Text(progress(item)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        ProgressView(value: Double(item.pct), total: 100).padding(.leading, 32)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
        }
    }
}

/// A symbol for a download by what kind of file it is.
private func fileSymbol(_ name: String) -> String {
    switch (name as NSString).pathExtension.lowercased() {
    case "pkg": "shippingbox.fill"
    case "dmg", "iso", "img": "externaldrive.fill"
    case "zip", "xip", "gz", "7z", "rar", "tar": "doc.zipper"
    case "mkv", "mp4", "mov", "avi": "film.fill"
    case "mp3", "m4a", "m4b", "flac": "music.note"
    default: "doc.fill"
    }
}
