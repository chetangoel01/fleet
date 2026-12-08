// The first screen: what needs attention, a card per Mac with Keep Awake on it, then the downloads.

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
                Group { if name == PiPage.id { PiPage() } else { MacPage(name: name) } }
                    .navigationTransition(.zoom(sourceID: name, in: cards))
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
                            HStack(spacing: 0) {
                                NavigationLink(value: alert.mac) {
                                    Line(title: alert.problem.subject, value: alert.problem.detail, level: alert.problem.level,
                                         note: macs.count > 1 ? alert.name : nil, service: alert.problem.subject)
                                }
                                .buttonStyle(RowPress())
                                // A stopped container starts here, in one tap.
                                if let mac = macs.first(where: { $0.id == alert.mac }),
                                   let item = mac.status?.containers.items?.first(where: { $0.name == alert.problem.subject }) {
                                    ContainerButton(item: item, mac: mac)
                                }
                            }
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
                        .contextMenu { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = mac.id } }
                        .accessibilityIdentifier(mac.machine.name)
                        // Beside the card's link, not in it, so a tap on a button does not open the page.
                        .overlay(alignment: .topTrailing) { HStack(spacing: -10) { WakeButton(mac: mac); PowerButton(mac: mac); AwakeButton(mac: mac) } }
                    }
                    if store.pi != nil {
                        NavigationLink(value: PiPage.id) { PiCard().matchedTransitionSource(id: PiPage.id, in: cards) }
                            .buttonStyle(Pressable(scale: 0.98))
                    }
                }
                .animation(.snappy(duration: 0.25), value: macs.map(\.id))
                Downloads(macs: macs)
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

/// What tells one Mac's state at a glance, in one card so the fleet fits a screen: its picture, then its name
/// and power over CPU, memory and the free space on the drive closest to full, and under them what it is doing.
/// One that does not answer keeps its picture, greyed, with its name and why.
struct Card: View {
    var mac: Mac

    var body: some View {
        let waiting = mac.status == nil && mac.failure == nil
        let off = mac.status == nil && !waiting
        VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 14) {
            Picture(mac: mac, width: 124, off: off)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(mac.machine.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(off ? .secondary : .primary)
                        .lineLimit(1)
                        .padding(.trailing, 62)     // the two buttons' place
                    if mac.status != nil, let changing = mac.changing {
                        // Between the command and the Mac going away, apps are asked to quit.
                        Label { Text(changing) } icon: { ProgressView().controlSize(.mini) }
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if let status = mac.status, let app = status.restartStoppedBy {
                        // macOS waits for someone at the Mac to answer, whoever asked for the restart.
                        Text("Restart stopped by \(app)").font(.footnote).foregroundStyle(.orange)
                    } else if mac.status != nil, mac.saved.change?.stopped == true {
                        Text("Restart stopped on the Mac").font(.footnote).foregroundStyle(.orange)
                    } else if let status = mac.status {
                        PowerCaption(status: status)
                    }
                    if mac.status != nil {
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
                        if mac.changing != nil {
                            Label { Text(mac.absence) } icon: { ProgressView().controlSize(.mini) }
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Text(mac.absence).font(.footnote).foregroundStyle(mac.level == .bad ? Color.red : .secondary).lineLimit(2)
                        }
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
        if let status = mac.status {
            Doing(status: status).transition(.opacity)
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

/// What a Mac is doing, under its readings: the network's speed and the busiest app, what keeps it awake or
/// when it sleeps, and its downloads while there are any.
private struct Doing: View {
    var status: Status

    var body: some View {
        let awake = holders(status)
        let downloads = status.downloads?.items ?? []
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.bottom, 4)
            if let network = status.network, let down = network.downBps, let up = network.upBps {
                Fact(symbol: network.kind == "Wi-Fi" ? "wifi" : "network", text: "↓ \(rate(down))  ↑ \(rate(up))", label: "Network")
            }
            if let top = status.busiest.cpu {
                Fact(symbol: "cpu", text: "\(processName(top.name)) · \(Int(top.pct.rounded()))% CPU", label: "Busiest")
            }
            if !awake.isEmpty {
                Fact(symbol: "cup.and.saucer", text: "Kept awake by \(awake.joined(separator: ", "))")
            } else if let minutes = status.awake.sleepAfterMin {
                Fact(symbol: "moon.zzz", text: minutes == 0 ? "Never sleeps when idle" : "Sleeps after \(minutes) min idle")
            }
            if !downloads.isEmpty {
                let speed = status.downloads?.paused == true ? "paused" : rate(downloads.reduce(0) { $0 + $1.bytesPerS })
                Fact(symbol: "arrow.down.circle", text: "\(downloads.count) \(downloads.count == 1 ? "download" : "downloads") · \(speed)")
            }
        }
        .padding(.leading, 4)
    }
}

/// One line of what a Mac is doing: a glyph for what it is about, then the words.
private struct Fact: View {
    var symbol: String
    var text: String
    var label: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small).frame(width: 18)
            Text(text).lineLimit(1).truncationMode(.tail)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.map { "\($0), \(text)" } ?? text)
    }
}

/// Keep Awake in one tap, on a Mac's card: a cup, filled and tinted while Fleet holds the Mac. A tap holds it
/// until told otherwise, or lets it go; it turns at once and turns back if the helper refuses. The timed hold
/// is in the page's menu. Only a helper from 0.2.0 on can be told to keep its Mac awake.
struct AwakeButton: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var wanted: Bool?
    @State private var outcome: Bool?

    var body: some View {
        if let kept = mac.status?.awake.fleet {
            let on = wanted ?? kept.on
            Button {
                outcome = nil
                withAnimation(.snappy(duration: 0.25)) { wanted = !on }
                Task {
                    outcome = await store.hold(mac, minutes: on ? nil : 0)
                    withAnimation(.snappy(duration: 0.25)) { wanted = nil }
                }
            } label: {
                Image(systemName: on ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(Pressable(scale: 0.88))
            .disabled(wanted != nil)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel(on ? "Kept awake" : "Keep awake")
            .accessibilityIdentifier("awake \(mac.machine.name)")
        }
    }
}

/// Sleep and Restart, on a Mac's card: one tap asks, and the answer says what Sleep costs, since the phone
/// cannot undo it. Only a helper from 0.3.4 on takes Sleep, and from 0.3.5 Restart.
struct PowerButton: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var asking = false
    @State private var busy = false
    @State private var outcome: Bool?

    private func run(_ work: @escaping () async -> Bool) {
        busy = true
        outcome = nil
        Task {
            outcome = await work()
            busy = false
        }
    }

    var body: some View {
        // Sleep unless the Mac is set never to sleep, which refuses it; Restart and Lock from a helper that can,
        // and Lock while the screen is not locked already.
        let sleeps = mac.status?.awake.sleepDisabled != true, restarts = mac.status?.helper(atLeast: "0.3.5") == true
        let locks = mac.status?.helper(atLeast: "0.3.7") == true && mac.status?.locked != true
        let choices = [locks ? "Lock Screen" : nil, sleeps ? "Sleep" : nil, restarts ? "Restart" : nil].compactMap { $0 }
        if store.commands(mac), !choices.isEmpty {
            Button { asking = true } label: {
                ZStack {
                    if busy { ProgressView() } else { Image(systemName: "power").foregroundStyle(.secondary) }
                }
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(Pressable(scale: 0.88))
            .disabled(busy)
            .confirmationDialog(choices.count > 1 ? mac.machine.name : "\(choices[0]) \(mac.machine.name)?", isPresented: $asking, titleVisibility: .visible) {
                if locks { Button("Lock Screen") { run { await store.lock(mac) } } }
                if sleeps { Button("Sleep") { run { await store.power(mac, restart: false) } } }
                // The Apple menu's Restart, which an app with unsaved changes can stop.
                if restarts { Button("Restart") { run { await store.power(mac, restart: true) } } }
            } message: {
                if sleeps { Text("Asleep, it stops answering until it is woken, which this iPhone cannot do.") }
            }
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel(choices.joined(separator: ", "))
            .accessibilityIdentifier("power \(mac.machine.name)")
        }
    }
}

/// Wakes a Mac that is not answering, where another Mac can send it the wake packet. On a card it is the power
/// glyph, tinted, in the place the power button takes on a Mac that answers; on the Mac's page (`titled`) a button
/// that says Wake. It spins until the Mac answers or a minute is up.
struct WakeButton: View {
    var mac: Mac
    var titled = false
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        if mac.failure != nil && store.waker(of: mac) != nil || busy {
            let button = Button {
                busy = true
                outcome = nil
                Task {
                    outcome = await store.wake(mac)
                    busy = false
                }
            } label: {
                if titled {
                    // The word keeps the button's width while it waits, so it does not shrink to the spinner.
                    Text("Wake").opacity(busy ? 0 : 1).overlay { if busy { ProgressView() } }
                } else {
                    ZStack {
                        if busy { ProgressView() } else { Image(systemName: "power").foregroundStyle(.tint) }
                    }
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
                }
            }
            .disabled(busy)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel("Wake")
            .accessibilityIdentifier("wake \(mac.machine.name)")
            if titled { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(Pressable(scale: 0.88)) }
        }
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

/// A running container that opens in a browser, or `nil`: 6881 is the torrent port, which no browser can open.
func link(_ item: Status.Container, on host: String) -> URL? {
    guard item.state == "running", let port = item.ports?.first(where: { $0 != 6881 }) else { return nil }
    return URL(string: "http://\(host):\(port)")
}


/// The Raspberry Pi's colour, for its icon: the Pi has no picture of its own to show, as each Mac does.
private let raspberry = Color(red: 0.77, green: 0.10, blue: 0.29)

/// The Raspberry Pi beside m1-server, which watches the Macs and holds m1-server's Time Machine drive, as a card like
/// a Mac's: its icon, its power, CPU, memory and the SD card's free space, then its temperature, the backup drive and
/// uptime. Shown once the Pi has answered; while it does not, its last answer stays, greyed, under "Not answering".
private struct PiCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        if let pi = store.pi {
            let off = !store.piAnswering
            let hot = (pi.tempC ?? 0) >= 80 || pi.throttledNow == true
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    Image(systemName: "cpu")
                        .font(.system(size: 54, weight: .light))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(raspberry)
                        .frame(width: 124, height: 124 * 0.72)
                        .grayscale(off ? 1 : 0)
                        .opacity(off ? 0.5 : 1)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Raspberry Pi").font(.title3.weight(.semibold)).foregroundStyle(off ? .secondary : .primary).lineLimit(1)
                            if off {
                                Text("Not answering").font(.footnote).foregroundStyle(.secondary)
                            } else if pi.underVoltageNow == true {
                                Label("Power too low", systemImage: "bolt.trianglebadge.exclamationmark").font(.footnote).foregroundStyle(.red)
                            } else if pi.underVoltageNow == false {
                                Label("Power good", systemImage: "bolt").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        HStack(alignment: .top, spacing: 0) {
                            if let load = pi.load, let cores = pi.cores, cores > 0 {
                                Reading(value: "\(Int((min(load / Double(cores), 1) * 100).rounded()))%",
                                        title: hot ? "CPU \(Int((pi.tempC ?? 0).rounded()))°" : "CPU", hot: hot)
                            }
                            if let memory = pi.memoryUsedPct { Reading(value: "\(Int(memory.rounded()))%", title: "Memory") }
                            if let free = pi.sdFreeGb { Reading(value: gigabytes(free), title: "Free") }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Divider().padding(.bottom, 4)
                    if let temperature = pi.tempC { Fact(symbol: "thermometer.medium", text: "\(Int(temperature.rounded())) °C", label: "Temperature") }
                    if let drive = PiPage.driveRow(store.piDrive) { Fact(symbol: "externaldrive", text: "Backup drive · \(drive.value)", label: "Backup drive") }
                    if let uptime = pi.uptimeS { Fact(symbol: "clock", text: "Up \(span(uptime))", label: "Uptime") }
                }
                .padding(.leading, 4)
            }
            .padding(.leading, 12)
            .padding(.trailing, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .surface()
            .contentShape(Rectangle())
            .foregroundStyle(.primary)
        }
    }
}

/// The Raspberry Pi's page: every reading its watcher gives, as rows.
struct PiPage: View {
    static let id = "fleet-watch on the Raspberry Pi"     // its place among the Macs' names in navigation
    @Environment(Store.self) private var store

    var body: some View {
        ScrollView {
            if let pi = store.pi {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(spacing: 3) {
                        Image(systemName: "cpu").font(.system(size: 96, weight: .light)).symbolRenderingMode(.hierarchical)
                            .foregroundStyle(raspberry).frame(height: 150)
                        Text(pi.model ?? "Raspberry Pi").font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        Text([store.piAnswering ? nil : "Not answering", pi.uptimeS.map { "up \(span($0))" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    Panel { ForEach(Array(rows(pi).enumerated()), id: \.offset) { Line($1) } }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .refreshable { await store.refresh() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Raspberry Pi")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The Time Machine drive on the Pi as one row: its free space and temperature, or why that is not known.
    static func driveRow(_ drive: Status.PiDrive?) -> Row? {
        guard let drive else { return nil }
        if let at = drive.at, Date().timeIntervalSince(at) < 15 * 60, drive.mounted == true, let free = drive.freeGb {
            return Row(title: "Backup drive", value: "\(gigabytes(free)) free" + (drive.tempC.map { " · \($0) °C" } ?? ""))
        }
        return drive.mounted == false ? Row(title: "Backup drive", value: "Not mounted", level: .bad) : unread("Backup drive", nil)
    }

    private func rows(_ pi: Status.Pi) -> [Row] {
        var rows: [Row] = []
        if let temperature = pi.tempC {
            let hot = temperature >= 80 || pi.throttledNow == true
            rows.append(Row(title: "Temperature", value: "\(Int(temperature.rounded())) °C" + (pi.throttledNow == true ? " · slowed down" : ""), level: hot ? .warn : nil))
        }
        if let now = pi.underVoltageNow {
            rows.append(now ? Row(title: "Power", value: "Too low", level: .bad)
                            : Row(title: "Power", value: pi.underVoltageSinceStart == true ? "Good · dipped since start-up" : "Good"))
        }
        if let load = pi.load, let cores = pi.cores, cores > 0 {
            rows.append(Row(title: "CPU", value: "\(Int((min(load / Double(cores), 1) * 100).rounded()))% of \(cores) cores"))
        }
        if let memory = pi.memoryUsedPct { rows.append(Row(title: "Memory", value: "\(Int(memory.rounded()))% used")) }
        if let free = pi.sdFreeGb, let total = pi.sdTotalGb { rows.append(Row(title: "SD card", value: "\(gigabytes(free)) free of \(gigabytes(total))")) }
        if let drive = Self.driveRow(store.piDrive) { rows.append(drive) }
        return rows
    }
}
