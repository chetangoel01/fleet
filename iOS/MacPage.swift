// One Mac: its name as the title, Keep Awake in the bar, its picture over its model, macOS and uptime, its Terminal,
// Files and Screen, then what needs attention, CPU, memory and network now and over the last three hours, every other reading as a row,
// its drives, its containers and its scheduled jobs. A Mac that does not answer says so and when it last did,
// with Try Again, over its last answer since the app opened, faded; the error its ask got is under Details.

import Charts
import SwiftUI

struct MacPage: View {
    var name: String
    @Environment(Store.self) private var store
    @State private var refreshed = 0
    @State private var remote = RemoteRoute()
    @State private var ways = false             // the sheet of every way to it (WaysSheet)

    var body: some View {
        let mac = store.macs.first { $0.id == name }
        Group {
            if let mac, let status = mac.status ?? (mac.failure == nil ? nil : mac.heard?.status) {
                // While it does not answer, its last answer since the app opened, faded, under why: until 2026-12-23 the
                // page dropped every reading for the error its ask got ("The request timed out."), as the Mac app does not.
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Readings(mac: mac, status: status, silent: mac.status == nil, remote: remote, refreshed: refreshed) { ways = true }
                    }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                }
                .refreshable { await store.refresh(named: name); refreshed += 1 }
            } else if let mac, mac.failure != nil {
                // Nothing since the app opened: why, in words, and when it last answered; the error under Details.
                ContentUnavailableView {
                    Label { Text(mac.changing ?? (mac.cutOff ? "Out of reach" : "Not answering")) } icon: { Picture(mac: mac, width: 200, off: true) }
                } description: {
                    Text(silence(mac))
                } actions: {
                    SilentActions(mac: mac) { ways = true }
                    // A Linux machine whose helper does not answer may have none yet: it can go on from here.
                    HelperButton(mac: mac, prominent: true).padding(.top, 16)
                    // A Mac whose helper is silent may still take SSH and Screen Sharing: the helper may be what stopped.
                    if mac.saved.sample == nil {
                        RemoteActions(host: mac.remote(key: store.key), route: remote, faded: true, refreshed: refreshed)
                            .padding(.top, 20)
                    }
                }
            } else {
                ProgressView()
            }
        }
        // On the page, not on the line that opens it, which goes while the computer does not answer.
        .sheet(isPresented: $ways) { WaysSheet(name: name) }
        .animation(.easeOut(duration: 0.25), value: mac?.status == nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .navigationTitle(mac?.machine.name ?? name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let mac, mac.status?.awake.fleet != nil {
                ToolbarItem(placement: .topBarTrailing) { AwakeMenu(mac: mac) }
            }
        }
        .sensoryFeedback(.success, trigger: refreshed)
        .remoteRoutes(remote, host: mac?.remote(key: store.key))
    }

}

/// Keep Awake in the bar, with the timed hold the card's cup does not have: a cup, filled and tinted while Fleet holds
/// the Mac. A choice shows its result at once and is taken back if the helper refuses it. Only a helper from
/// 0.2.0 on can be told to keep its Mac awake.
private struct AwakeMenu: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var wanted: Bool?
    @State private var outcome: Bool?

    var body: some View {
        let kept = mac.status?.awake.fleet
        let on = wanted ?? kept?.on ?? false
        Menu {
            if on {
                if wanted == nil, let until = kept?.until {
                    Text("Until \(until.formatted(date: .omitted, time: .shortened))")
                }
                Button("Stop Keeping Awake", systemImage: "cup.and.saucer") { hold(nil) }
            } else {
                Button("Keep Awake", systemImage: "cup.and.saucer.fill") { hold(0) }
                Button("Keep Awake for 2 Hours", systemImage: "timer") { hold(120) }
            }
        } label: {
            // Words beside the cup: the bar shows a Label's icon alone, and a cup alone does not say on or off.
            HStack(spacing: 6) {
                Image(systemName: on ? "cup.and.saucer.fill" : "cup.and.saucer").contentTransition(.symbolEffect(.replace))
                Text(on ? "Kept awake" : "Keep awake")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(on ? "Kept awake" : "Keep awake")
        }
        .tint(on ? Color.accentColor : .primary)
        .disabled(busy)
        .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
    }

    private func hold(_ minutes: Int?) {
        busy = true
        outcome = nil
        withAnimation(.smooth(duration: 0.25)) { wanted = minutes != nil }
        Task {
            outcome = await store.hold(mac, minutes: minutes)
            withAnimation(.smooth(duration: 0.25)) { wanted = nil; busy = false }
        }
    }
}

/// "Last answered 5 minutes ago. Asleep, off, or off Tailscale.": when it last answered, and what not answering usually
/// means; while nothing answers this iPhone at all, that this side is the likelier one.
func silence(_ mac: Mac) -> String {
    let seen = mac.saved.seen ?? mac.heard?.at
    let why = mac.changing != nil ? nil : !mac.cutOff ? "Asleep, off, or off Tailscale."
        : Tailnet.shared.isRunning ? "Nothing answers this iPhone: is it online?" : "Nothing answers this iPhone: is Tailscale on here?"
    return [seen.map { "Last answered \($0.formatted(.relative(presentation: .named)))." }, why].compactMap { $0 }.joined(separator: " ")
}

/// What can be tried on a Mac that does not answer: Wake, where a Mac that answers can send it, and Try Again; then the
/// error its ask got, under Details, which tells a Mac that is off from a helper that is not running or a wrong name.
private struct SilentActions: View {
    var mac: Mac
    var ways: () -> Void = {}
    @Environment(Store.self) private var store
    @State private var details = false

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                WakeButton(mac: mac, titled: true)
                Button { Task { await store.refresh(named: mac.id) } } label: {
                    // The words keep the button's width while it asks, so it does not shrink to the spinner.
                    Text("Try Again").opacity(mac.pending ? 0 : 1).overlay { if mac.pending { ProgressView() } }
                }
                .buttonStyle(.bordered)
                .disabled(mac.pending)
            }
            if let failure = mac.failure, mac.changing == nil {
                HStack(spacing: 20) {
                    Button(details ? "Hide Details" : "Details") { withAnimation(.smooth(duration: 0.25)) { details.toggle() } }
                    // Every way to it, and which of them answer from here.
                    if mac.saved.sample == nil { Button("Ways In", action: ways).accessibilityIdentifier("ways-in") }
                }
                .font(.footnote)
                if details {
                    Text(failure).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).transition(.opacity)
                }
            }
        }
    }
}

private struct Readings: View {
    var mac: Mac
    var status: Status
    var silent = false          // its last answer, faded under why it does not answer now
    var remote: RemoteRoute
    var refreshed = 0
    var ways: () -> Void = {}
    @Environment(Store.self) private var store

    var body: some View {
        let now = Date()
        let groups = readings(status, on: mac.machine, now: now)
        // The header and the tiles already say uptime, CPU, memory, swap and the network; what is left of the CPU's
        // row is the fans, while they turn. A battery running down is orange, as on its card.
        let rows = (groups.now + groups.more)
            .filter { !["Up", "Swap"].contains($0.title) && !($0.title == "Memory" && status.memory.usedPct != nil)
                && !($0.title == "Network" && status.network?.downBps != nil) }
            .compactMap { row -> Row? in
                var row = row
                if row.title == "CPU" && status.cpu?.usagePct != nil {
                    let fans = Int(status.thermal.fansRpm?.max() ?? 0)
                    return fans > 0 ? Row(title: "Fans", value: "\(fans) rpm") : nil
                }
                if row.title == "Battery" && lowBattery(status) { row.level = .warn }
                return row
            }
        // The shared readings leave out a fan profile that can be switched, for each app's own control.
        let fans = status.cooling.flatMap { $0.state == "ok" && $0.switchable == true ? $0 : nil }
        // The Mac's own problems; its stopped containers are red at the top of Services. While it does not answer, those of
        // its last answer as of then, faded with it, as the Pi's page keeps its own: they were dropped (2026-12-24).
        let own = (silent ? problems(status, on: mac.machine, now: mac.heard?.at ?? now) : mac.found).filter { $0.subject == mac.machine.name }
        let containers = (status.containers.items ?? []).sorted { serviceOrder($0) < serviceOrder($1) }
        let jobs = jobRows(status, on: mac.machine, now: now)

        // What the Mac is, under its name: its picture, Apple's name for the model, macOS and uptime. While it does not
        // answer, its picture grey, no uptime (an old one read as now), and why in red for an always-on Mac. A Linux
        // machine: its model in words, its distribution, uptime, and its cores and memory.
        VStack(spacing: 3) {
            Picture(mac: mac, width: 230, off: silent)
            Text(mac.isMac ? modelName(mac.model) ?? "Mac" : mac.model ?? (mac.isWindows ? "Windows PC" : "Linux")).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text([status.hardware?.os.map { mac.isMac ? "macOS \($0)" : $0 }, silent ? nil : status.uptimeS.map { "up \(span($0))" }]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary)
            if !mac.isMac, let hardware = status.hardware {
                Text([hardware.cores.map { $0 == 1 ? "1 core" : "\($0) cores" }, hardware.memoryGb.map { "\(gigabytes($0)) memory" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            // How Fleet reached it this time; a tap shows every way.
            if !silent, mac.saved.sample == nil { WaysLine(mac: mac, open: ways).padding(.top, 6) }
            if silent {
                VStack(spacing: 4) {
                    Text(mac.changing ?? (mac.cutOff ? "Out of reach" : "Not answering")).font(.headline)
                        .foregroundStyle(mac.level == .bad ? Color.red : Color.secondary)
                    Text(silence(mac)).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.top, 10)
                SilentActions(mac: mac, ways: ways).padding(.top, 10)
            }
            if !own.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(own.enumerated()), id: \.offset) { _, problem in ProblemLabel(problem: problem) }
                }
                .padding(.top, 10)
                .opacity(silent ? 0.45 : 1)
            }
        }
        .frame(maxWidth: .infinity)

        // Its terminal, files and screen, straight to the Mac, and whether they can work: open while its helper is
        // silent too, which may be why.
        // A sample computer is nowhere to sign in to.
        if mac.saved.sample == nil {
            RemoteActions(host: mac.remote(key: store.key), route: remote, faded: silent, refreshed: refreshed)
        }
        // A Linux machine's helper, where it wants putting on again, this iPhone's key or a newer version.
        HelperButton(mac: mac)

        // Its last answer, faded while it does not answer, and not to be acted on: its helper would not hear.
        Group {
            Instruments(status: status)

            if !rows.isEmpty || fans != nil {
                Panel {
                    ForEach(Array(rows.enumerated()), id: \.offset) { Line($1) }
                    if let fans { FanLine(cooling: fans, mac: mac) }
                }
            }
            if !groups.storage.isEmpty {
                // Each drive as a bar of what is used; the rows that are not drives (the last backup) as rows.
                let disks = status.disks.items ?? []
                Panel(title: "Storage") {
                    ForEach(disks, id: \.name) { disk in DriveLine(disk: disk, low: status.lowDisks.contains { $0.name == disk.name }) }
                    if let drive = store.piDrive, drive.mac == mac.machine.name { PiDriveLines(drive: drive) }
                    ForEach(Array(groups.storage.filter { row in !disks.contains { $0.name == row.title } }.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 0) {
                            Line(row)
                            if row.title == "Last backup" { BackupButton(mac: mac) }
                        }
                    }
                }
            }
            if let tailnet = status.tailnet, tailnet.state == "unknown" || tailnet.peers?.isEmpty == false {
                // The paths are this Mac's own: how it reaches each device that is online, not how the iPhone does.
                Panel(title: "Tailscale", value: status.network?.tailscale ?? "") {
                    if tailnet.state == "unknown" { Line(unread("Connections", tailnet.error)) }
                    ForEach(tailnet.peers ?? [], id: \.name) { peer in
                        Line(title: peer.name, value: peer.direct ? "Direct" : peer.active ? (peer.relay.isEmpty ? "Relay" : "\(peer.relay.uppercased()) relay") : "Idle")
                    }
                }
            }
            if !containers.isEmpty {
                Panel(title: "Services", inset: 56) {
                    ForEach(containers, id: \.name) { ContainerLine(item: $0, mac: mac, icon: icon(for: $0, among: containers)) }
                }
            }
            if !jobs.rows.isEmpty {
                JobPanels(rows: jobs.rows, on: mac.machine.name)
            }
        }
        .opacity(silent ? 0.45 : 1)
        .disabled(silent)
        // A sample computer is nowhere Claude could reach.
        if !silent && mac.saved.sample == nil {
            // A session started from the iPhone runs in the cloud, so the prompt says how to get to the Mac.
            let place = mac.isMac
                ? "\(mac.machine.name), one of my Macs. Connect to it, or to another of my Macs and work over ssh (ssh \(mac.machine.name))"
                : "\(mac.machine.name), one of my \(mac.isWindows ? "Windows PCs" : "Linux machines") (\(status.hardware?.os ?? (mac.isWindows ? "Windows" : "Linux"))). Connect to one of my Macs and work over ssh (ssh \(mac.machine.name))"
            Panel(title: "Ask Claude") {
                ForEach(containers.filter(\.down), id: \.name) {
                    Ask(title: "Find Out Why \($0.name) Stopped…", prompt: stoppedPrompt($0.name, place))
                }
                Ask(title: "Clean Up Disk…", prompt: cleanUpPrompt(place, system: mac.status?.system ?? mac.saved.system))
                Ask(title: "Free Up Memory…", prompt: memoryPrompt(place))
            }
        }
    }
}

/// Where a container goes in a Mac's Services: a down one first, where it is seen, then the running ones, then the finished.
private func serviceOrder(_ item: Status.Container) -> Int { item.down ? 0 : item.running ? 1 : 2 }

/// A container with no page of its own, such as immich_postgres, shows the icon of the one that has a page and
/// shares its first word (immich_server).
private extension Readings {
    func icon(for item: Status.Container, among all: [Status.Container]) -> URL? {
        if let own = link(item, on: mac) { return own }
        let word = { (name: String) in name.split(whereSeparator: { "_-".contains($0) }).first.map(String.init) ?? name }
        return all.lazy.filter { word($0.name) == word(item.name) }.compactMap { link($0, on: mac) }.first
    }
}

/// What changes most, now and over the helper's last three hours: CPU across the page, with a bar per core
/// and a chart, then memory and the network side by side. A finger on the CPU chart reads that minute on all
/// three, in place of now, with a tick as it lands and at each quarter hour it crosses.
private struct Instruments: View {
    var status: Status
    @State private var picked: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let points = history(status)
        let at = picked.flatMap { picked in
            points.min { abs($0[0] - picked.timeIntervalSince1970) < abs($1[0] - picked.timeIntervalSince1970) }
        }
        let hot = (status.thermal.cpuC ?? 0) >= 90
        let tight = (status.memory.freePct ?? 100) < 10
        let color = hot ? Color.orange : .accentColor
        VStack(spacing: 12) {
            if let cpu = status.cpu?.usagePct {
                Tile(title: "CPU", note: at.map { Date(timeIntervalSince1970: $0[0]).formatted(date: .omitted, time: .shortened) }) {
                    HStack(alignment: .lastTextBaseline, spacing: 8) {
                        Figure(value: "\(at.map { Int($0[1]) } ?? cpu)%", hot: hot && at == nil)
                            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: cpu)
                        if at == nil, let heat = status.thermal.cpuC {
                            Text("\(Int(heat.rounded()))°").font(.title3).foregroundStyle(hot ? Color.orange : .secondary).monospacedDigit()
                        }
                        Spacer(minLength: 12)
                        if let cores = status.cpu?.coresPct, cores.count > 1 { Cores(cores: cores, hot: hot) }
                    }
                    .padding(.horizontal, 16)
                    if points.count > 1 {
                        Chart {
                            ForEach(points, id: \.[0]) { point in
                                let time = Date(timeIntervalSince1970: point[0])
                                AreaMark(x: .value("Time", time), y: .value("CPU", point[1]))
                                    .foregroundStyle(LinearGradient(colors: [color.opacity(0.28), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                                    .interpolationMethod(.monotone)
                                LineMark(x: .value("Time", time), y: .value("CPU", point[1]))
                                    .foregroundStyle(color)
                                    .interpolationMethod(.monotone)
                                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            }
                            if let at { RuleMark(x: .value("Time", Date(timeIntervalSince1970: at[0]))).foregroundStyle(.secondary) }
                        }
                        .chartYScale(domain: 0...100)
                        .chartYAxis {
                            AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
                                AxisGridLine().foregroundStyle(.quaternary)
                                AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%").font(.caption2).monospacedDigit() }
                            }
                        }
                        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 3)) }
                        .chartXSelection(value: $picked)
                        .frame(height: 120)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 14)
                    }
                }
            }
            HStack(alignment: .top, spacing: 12) {
                if let used = status.memory.usedPct {
                    Tile(title: "Memory") {
                        VStack(alignment: .leading, spacing: 2) {
                            Figure(value: "\(Int((at?[2] ?? used).rounded()))%", hot: tight && at == nil)
                                .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: used)
                            // A line either way, so the two tiles' charts start level.
                            Text(status.memory.swapUsedMb.flatMap { $0 >= 100 ? "\(megabytes($0)) swap" : nil } ?? " ")
                                .font(.footnote).foregroundStyle(tight ? Color.orange : .secondary).monospacedDigit()
                        }
                        .padding(.horizontal, 16)
                        if points.count > 1 { Trend(points: points, column: 2, hot: tight).frame(height: 44).padding(.top, 8) }
                    }
                }
                if let network = status.network, let down = network.downBps, let up = network.upBps {
                    Tile(title: "Network") {
                        VStack(alignment: .leading, spacing: 2) {
                            Figure(value: "↓ " + rate(at?[3] ?? down))
                                .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: down)
                            Text("↑ " + rate(at?[4] ?? up)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .padding(.horizontal, 16)
                        if points.count > 1 {
                            Trend(points: points, column: 3, top: points.map { $0[3] }.max() ?? 1).frame(height: 44).padding(.top, 8)
                        }
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: at.map { Int($0[0]) / 900 }) { _, new in new != nil }
    }
}

/// One instrument: what it is in small, then its figure and chart, which may run to the tile's edges.
private struct Tile<Content: View>: View {
    var title: String
    var note: String? = nil        // beside the title: the minute being read
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let note { Text(note).font(.subheadline).foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            content
        }
        .padding(.bottom, 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .surface()
    }
}

/// A tile's reading, large. A hot one is orange.
private struct Figure: View {
    var value: String
    var hot = false

    var body: some View {
        reading(value, unit: .title3, hot: hot)
            .font(.system(.title, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(hot ? Color.orange : .primary)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .contentTransition(.numericText())
    }
}

/// How busy each core is, as bars beside the CPU's figure: a glance tells one stuck process from a busy Mac.
private struct Cores: View {
    var cores: [Int]
    var hot = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(cores.enumerated()), id: \.offset) { _, busy in
                Capsule().fill(.quaternary)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(hot ? Color.orange : .accentColor)
                            .frame(height: 30 * Double(min(max(busy, 0), 100)) / 100)
                    }
                    .frame(width: 3)
            }
        }
        .frame(height: 30)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: cores)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Cores")
        .accessibilityValue(cores.map { "\($0)%" }.joined(separator: ", "))
    }
}

/// A drive: its name, what is free and a bar of what is used, orange when it is low.
struct DriveLine: View {
    var disk: Status.Disk
    var low: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(disk.name).lineLimit(1)
                Spacer(minLength: 8)
                Text("\(freeSpace(disk.freeGb)) free").monospacedDigit().foregroundStyle(low ? .orange : .secondary)
            }
            ProgressView(value: min(max(1 - disk.freeGb / max(disk.totalGb, 1), 0), 1)).tint(low ? .orange : .accentColor)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

/// The Time Machine drive plugged into the Raspberry Pi, from the Pi's latest sample (one every 5 minutes): its space
/// as a drive's bar, then its health and temperature. A sample over 15 minutes old is not read.
private struct PiDriveLines: View {
    var drive: Status.PiDrive

    var body: some View {
        let name = "Raspberry Pi"
        if let at = drive.at, Date().timeIntervalSince(at) < 15 * 60 {
            if drive.mounted == true, let free = drive.freeGb, let total = drive.totalGb {
                DriveLine(disk: Status.Disk(name: name, freeGb: free, totalGb: total), low: false)
                Line(health)
            } else {
                Line(title: name, value: "Not mounted", level: .bad)
            }
        } else {
            Line(unread(name, nil))
        }
    }

    private var health: Row { piDriveHealth(drive) }
}

/// Opens the Claude app on a new Code session with the prompt typed in and not sent.
private struct Ask: View {
    var title: String
    var prompt: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            var link = URLComponents(string: "claude://code/new")!
            link.queryItems = [URLQueryItem(name: "q", value: prompt)]
            if let url = link.url { openURL(url) }
        } label: {
            HStack(spacing: 12) {
                Text(title).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 12)
                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
    }
}

/// A container on this Mac: stopped ones first and red; a running one that serves a page opens it in Safari,
/// over the tailnet, and a long press copies its address. At its end, one tap starts a stopped one or
/// restarts a running one.
struct ContainerLine: View {
    var item: Status.Container
    var mac: Mac
    var icon: URL?                 // the page whose icon it shows: its own, or a sibling's

    var body: some View {
        let up = item.running
        let url = link(item, on: mac)
        let line = HStack(spacing: 12) {
            ServiceIcon(name: item.name, url: icon ?? url, size: 28).opacity(up ? 1 : 0.5)
            Text(item.name).lineLimit(1)
            Spacer(minLength: 12)
            if item.finished { Text("finished").foregroundStyle(.secondary) } else if !up { Text(item.state).foregroundStyle(.red) }
            if url != nil { Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        HStack(spacing: 0) {
            if let url {
                Link(destination: url) { line }
                    .buttonStyle(RowPress())
                    .contextMenu { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = url.absoluteString } }
            } else {
                line
            }
            ContainerButton(item: item, mac: mac)
        }
    }
}

/// Start for a stopped container, Restart for a running one, in one tap. It spins until the engine has done
/// it, which for a restart is as long as the container takes to stop. Only a helper from 0.3.4 on takes it;
/// with an older one the row ends where it did.
/// Back Up Now, beside the last backup's time, on a Mac that backs up with Time Machine: Time Machine's own glyph,
/// which spins while a backup runs, whoever started it.
struct BackupButton: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        if store.commands(mac), mac.status?.helper(atLeast: "0.3.7") == true {
            let running = busy || mac.status?.timeMachine.running == true
            Button {
                busy = true
                outcome = nil
                Task {
                    outcome = await store.backUp(mac)
                    busy = false
                }
            } label: {
                ZStack {
                    if running { ProgressView() } else { Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary) }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(Pressable(scale: 0.88))
            .disabled(running)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel(running ? "Backing up" : "Back Up Now")
            .padding(.leading, -12).padding(.trailing, 4)
        }
    }
}

struct ContainerButton: View {
    var item: Status.Container
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        if store.commands(mac) {
            // One that is stopped is started; any other, a running one or one stuck restarting, is restarted.
            let up = !["exited", "created", "dead"].contains(item.state)
            Button {
                busy = true
                outcome = nil
                Task {
                    outcome = await store.container(item.name, on: mac, restart: up)
                    busy = false
                }
            } label: {
                ZStack {
                    if busy {
                        ProgressView()
                    } else {
                        Image(systemName: up ? "arrow.clockwise" : "play.fill").foregroundStyle(up ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(Pressable(scale: 0.88))
            .disabled(busy)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel("\(up ? "Restart" : "Start") \(item.name)")
            // After a row that keeps its own margin: most of that margin is the button's.
            .padding(.leading, -12).padding(.trailing, 4)
        }
    }
}

/// The fan profile in force and, on a Mac that takes this iPhone's commands, a menu that switches it: Automatic
/// and Cooler's own profiles, by name. The row turns once the Mac's next status shows the change.
private struct FanLine: View {
    var cooling: Status.Cooling
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        let current = fanProfile(cooling)
        if store.commands(mac) {
            Menu {
                Picker("Fan profile", selection: Binding(get: { current }, set: { name in
                    busy = true
                    outcome = nil
                    Task {
                        outcome = await store.fans(name, on: mac)
                        busy = false
                    }
                })) {
                    ForEach(["Automatic"] + fanProfiles.map(\.name), id: \.self) { Text($0) }
                }
            } label: {
                HStack(spacing: 0) {
                    Line(title: "Fan profile", value: current)
                    ZStack {
                        if busy { ProgressView() } else { Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
                    }
                    .frame(width: 20)
                    .padding(.leading, -8).padding(.trailing, 14)
                }
                .contentShape(Rectangle())
            }
            .tint(.primary)
            .disabled(busy)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
        } else {
            Line(title: "Fan profile", value: current)
        }
    }
}

/// Scheduled jobs come as a header row per app, then its jobs: a panel for each. The shared rows name the
/// Mac for the menu, where it is needed; on its own page it is not.
private struct JobPanels: View {
    var rows: [Row]
    var on: String

    var body: some View {
        let groups = rows.reduce(into: [(String, [Row])]()) { groups, row in
            if row.isHeader { groups.append((row.title.replacingOccurrences(of: " on \(on)", with: ""), [])) }
            else if !groups.isEmpty { groups[groups.count - 1].1.append(row) }
        }
        ForEach(groups, id: \.0) { title, items in
            Panel(title: title) { ForEach(Array(items.enumerated()), id: \.offset) { Line($1) } }
        }
    }
}
