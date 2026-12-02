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
            .background(Color(.systemGroupedBackground))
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
    /// The cards and the panel say which and how many. Until a Mac answers since the app opened, the time alone,
    /// from the last answer kept and with its day when that was not today; with no answer ever, a blank. The bar
    /// always has a subtitle, so the title stays where it is: one that arrives late moves the title, and cuts its top.
    private var subtitle: String {
        guard let at = store.answeredAt ?? store.saved.compactMap(\.seen).max() else { return " " }
        let time = at.formatted(date: Calendar.current.isDateInToday(at) ? .omitted : .abbreviated, time: .shortened)
        guard store.answeredAt != nil else { return time }
        let look = store.macs.contains { !$0.found.isEmpty || $0.level == .bad || $0.level == .warn }
        return "\(look ? "Needs a look" : "All well") · \(time)"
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
                    Panel(inset: 56) {
                        ForEach(Array(alerts.enumerated()), id: \.offset) { _, alert in
                            NavigationLink(value: alert.mac) {
                                Line(title: alert.problem.subject, value: alert.problem.detail, level: alert.problem.level,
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
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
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

/// What tells one Mac's state at a glance, in one short card so the fleet fits a screen: its picture, then its
/// name and power over CPU, memory and the free space on the drive closest to full. One that does not answer
/// keeps its picture, greyed, with its name and why.
struct Card: View {
    var mac: Mac

    var body: some View {
        let waiting = mac.status == nil && mac.failure == nil
        let off = mac.status == nil && !waiting
        HStack(spacing: 14) {
            Picture(mac: mac, width: 124, off: off)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(mac.machine.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(off ? .secondary : .primary)
                        .lineLimit(1)
                    if let status = mac.status {
                        PowerCaption(status: status)
                        ForEach(Array(mac.found.filter { $0.subject == mac.machine.name }.enumerated()), id: \.offset) { _, problem in
                            ProblemLabel(problem: problem)
                        }
                    } else if waiting {
                        // Holds the power line's place until the first answer.
                        Label("100% · 00 W", systemImage: "battery.100percent")
                            .labelStyle(.titleAndIcon)
                            .font(.footnote)
                            .redacted(reason: .placeholder)
                    } else {
                        Text(mac.absence).font(.footnote).foregroundStyle(mac.level == .bad ? Color.red : .secondary).lineLimit(1)
                    }
                }
                if let status = mac.status {
                    let heat = status.thermal.cpuC.flatMap { $0 >= 90 ? $0 : nil }
                    HStack(alignment: .top, spacing: 0) {
                        if let cpu = status.cpu?.usagePct {
                            Reading(value: "\(cpu)%", title: heat.map { "CPU \(Int($0.rounded()))°" } ?? "CPU", hot: heat != nil)
                        }
                        if let used = status.memory.usedPct {
                            Reading(value: "\(Int(used.rounded()))%", title: "Memory", hot: (status.memory.freePct ?? 100) < 10)
                        }
                        if let disk = tightest(status) {
                            Reading(value: gigabytes(disk.freeGb), title: "Free", hot: status.lowDisks.contains { $0.name == disk.name })
                        }
                    }
                    .transition(.opacity)
                } else if waiting {
                    // Holds the card's shape until the first answer.
                    HStack(spacing: 0) {
                        Reading(value: "00%", title: "CPU")
                        Reading(value: "00%", title: "Memory")
                        Reading(value: "000 GB", title: "Free")
                    }
                    .redacted(reason: .placeholder)
                    .transition(.opacity)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .animation(.easeOut(duration: 0.25), value: mac.status == nil)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
        // Asked again: dimmed only if the answer is slow, so a quick one never flashes.
        .opacity(mac.pending && mac.status != nil ? 0.55 : 1)
        .animation(mac.pending ? .easeOut(duration: 0.3).delay(0.5) : .easeOut(duration: 0.15), value: mac.pending)
        .contentShape(Rectangle())
        .foregroundStyle(.primary)
    }
}

/// One figure on a card with what it is under it. A hot one is orange, title and all, so the colour comes
/// with its reason.
struct Reading: View {
    var value: String
    var title: String
    var hot = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            reading(value, unit: .subheadline, hot: hot).font(.body.weight(.semibold)).monospacedDigit()
                .contentTransition(reduceMotion ? .opacity : .numericText())
            Text(title).font(.caption).foregroundStyle(hot ? Color.orange : .secondary)
        }
        .lineLimit(1)
        .foregroundStyle(hot ? Color.orange : .primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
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
                // A battery running down is orange.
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

/// The running containers that open in a browser, as a grid of their icons the way the Home Screen shows apps,
/// under each Mac's name when there are several. Each opens Safari over the tailnet. The full list, stopped
/// ones too, is on each Mac's page.
struct Launcher: View {
    var macs: [Mac]

    var body: some View {
        let groups = macs.filter { !links($0).isEmpty }
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                PanelTitle(title: "Services")
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(groups) { mac in
                        VStack(alignment: .leading, spacing: 12) {
                            if groups.count > 1 {
                                Text(mac.machine.name).font(.footnote.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 6)
                            }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4, alignment: .top), count: 4), spacing: 16) {
                                ForEach(links(mac), id: \.url) { App(name: $0.name, url: $0.url) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                .surface()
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

/// One service in the grid: its icon and its name under it.
private struct App: View {
    var name: String
    var url: URL

    var body: some View {
        Link(destination: url) {
            VStack(spacing: 6) {
                ServiceIcon(name: name, url: url, size: 56)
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
            Panel(title: "Downloads", value: rate(items.reduce(0) { $0 + $1.bytesPerS })) {
                ForEach(items, id: \.name) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 12)
                            Text(progress(item)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        ProgressView(value: Double(item.pct), total: 100)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
        }
    }
}
