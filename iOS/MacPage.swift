// One Mac: its name as the title, Keep Awake in the bar, its picture, model, macOS and uptime, then what needs attention, rings
// and history for what changes most, every other reading as a row, its drives, its containers and its
// scheduled jobs. A Mac that does not answer says why and when it last did, with Try Again.

import Charts
import SwiftUI

struct MacPage: View {
    var name: String
    @Environment(Store.self) private var store
    @State private var refreshed = 0

    var body: some View {
        let mac = store.macs.first { $0.id == name }
        Group {
            if let mac, let status = mac.status {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) { Readings(mac: mac, status: status) }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                }
                .refreshable { await store.refresh(named: name); refreshed += 1 }
            } else if let mac, let failure = mac.failure {
                // Why it did not answer, which tells a Mac that is off from a helper that is not running or a
                // wrong name, and when it last did.
                ContentUnavailableView {
                    Label("Not answering", systemImage: symbol(mac.model))
                } description: {
                    Text([failure, mac.saved.seen.map { "Last answered \($0.formatted(.relative(presentation: .named)))." }]
                        .compactMap { $0 }.joined(separator: " "))
                } actions: {
                    Button { Task { await store.refresh(named: name) } } label: {
                        // The words keep the button's width while it asks, so it does not shrink to the spinner.
                        Text("Try Again").opacity(mac.pending ? 0 : 1).overlay { if mac.pending { ProgressView() } }
                    }
                    .buttonStyle(.bordered)
                    .disabled(mac.pending)
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .navigationTitle(mac?.machine.name ?? name)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if let mac, mac.status?.awake.fleet != nil {
                ToolbarItem(placement: .topBarTrailing) { AwakeMenu(mac: mac) }
            }
        }
        .sensoryFeedback(.success, trigger: refreshed)
    }

}

/// Keep Awake, the one thing done to a Mac from the phone, in the bar: a cup, filled and tinted while Fleet holds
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
        wanted = minutes != nil
        Task {
            outcome = await store.hold(mac, minutes: minutes)
            wanted = nil
            busy = false
            outcome = nil
        }
    }
}

private struct Readings: View {
    var mac: Mac
    var status: Status

    var body: some View {
        let now = Date()
        let groups = readings(status, on: mac.machine, now: now)
        // The rings and the title already say uptime, CPU and memory; a row stays when it has no ring,
        // since that is when it says why. A battery running down is orange, as the Mac's dot is.
        let rows = (groups.now + groups.more)
            .filter { !($0.title == "Up" || ($0.title == "Memory" && status.memory.usedPct != nil)) }
            .compactMap { row -> Row? in
                var row = row
                if row.title == "CPU" && status.cpu?.usagePct != nil {
                    // The ring says how busy and how hot; what is left is the fans, while they turn.
                    let fans = Int(status.thermal.fansRpm?.max() ?? 0)
                    return fans > 0 ? Row(title: "Fans", value: "\(fans) rpm") : nil
                }
                if row.title == "Battery" && lowBattery(status) { row.level = .warn }
                return row
            }
        // The Mac's own problems; its stopped containers are red at the top of Services.
        let own = mac.found.filter { $0.subject == mac.machine.name }
        let containers = (status.containers.items ?? []).sorted { ($0.state == "running" ? 1 : 0) < ($1.state == "running" ? 1 : 0) }
        let jobs = jobRows(status, on: mac.machine, now: now)

        // What the Mac is, under its name: its picture, Apple's name for the model, macOS and uptime.
        HStack(spacing: 14) {
            MacPicture(model: mac.model, level: mac.level, size: 60)
            VStack(alignment: .leading, spacing: 2) {
                Text(modelName(mac.model) ?? "Mac").font(.headline).lineLimit(2)
                Text([status.hardware?.os.map { "macOS \($0)" }, status.uptimeS.map { "up \(span($0))" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)

        if !own.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(own.enumerated()), id: \.offset) { _, problem in ProblemLabel(problem: problem) }
            }
            .padding(.horizontal, 16)
        }

        Instrument(status: status)

        Panel(title: "Now", symbol: "gauge.with.dots.needle.67percent") { ForEach(Array(rows.enumerated()), id: \.offset) { Line($1) } }
        if !groups.storage.isEmpty {
            // Each drive as a bar of what is used; the rows that are not drives (the last backup) as rows.
            let disks = status.disks.items ?? []
            Panel(title: "Storage", symbol: "internaldrive.fill") {
                ForEach(disks, id: \.name) { disk in
                    HStack(spacing: 12) {
                        IconTile(icon: status.timeMachine.destinations?.contains(disk.name) == true
                                 ? Icon("clock.arrow.trianglehead.counterclockwise.rotate.90", .gray) : Icon("internaldrive.fill", .gray))
                        DriveBar(disk: disk, low: status.lowDisks.contains { $0.name == disk.name })
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                ForEach(Array(groups.storage.filter { row in !disks.contains { $0.name == row.title } }.enumerated()), id: \.offset) { Line($1) }
            }
        }
        if !containers.isEmpty {
            Panel(title: "Services", symbol: "square.grid.2x2.fill") {
                ForEach(containers, id: \.name) { ContainerLine(item: $0, host: mac.id, icon: icon(for: $0, among: containers)) }
            }
        }
        if !jobs.rows.isEmpty {
            JobPanels(rows: jobs.rows, on: mac.machine.name)
        }
    }
}

/// A container with no page of its own, such as immich_postgres, shows the icon of the one that has a page and
/// shares its first word (immich_server).
private extension Readings {
    func icon(for item: Status.Container, among all: [Status.Container]) -> URL? {
        if let own = link(item, on: mac.id) { return own }
        let word = { (name: String) in name.split(whereSeparator: { "_-".contains($0) }).first.map(String.init) ?? name }
        return all.lazy.filter { word($0.name) == word(item.name) }.compactMap { link($0, on: mac.id) }.first
    }
}

/// CPU and memory as rings with the cores beside them, and the helper's history of them below: one
/// instrument, so one card. The drives are in Storage.
private struct Instrument: View {
    var status: Status

    var body: some View {
        let points = status.history?.points?.filter { $0.count == 5 } ?? []
        let hot = (status.thermal.cpuC ?? 0) >= 90
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                if let cpu = status.cpu?.usagePct {
                    ring("CPU", Double(cpu), hot: hot, under: status.thermal.cpuC.map { "\(Int($0.rounded()))°" })
                }
                if let used = status.memory.usedPct {
                    ring("Memory", used, hot: (status.memory.freePct ?? 100) < 10,
                         under: status.memory.swapUsedMb.flatMap { $0 >= 100 ? "\(megabytes($0)) swap" : nil })
                }
                if let cores = status.cpu?.coresPct, cores.count > 1 {
                    Cores(cores: cores, hot: hot).frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 18)
            .padding(.horizontal, 8)
            if points.count > 1 {
                Divider().padding(.leading, 16)
                History(points: points, memory: status.memory.usedPct != nil)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
    }

    private func ring(_ title: String, _ percent: Double, hot: Bool, under: String?) -> some View {
        VStack(spacing: 4) {
            Gauge(title: title, percent: percent, hot: hot, size: 72)
            Text(under ?? " ").font(.caption).foregroundStyle(hot ? Color.orange : .secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }
}

/// How busy each core is, as bars the height of a ring: a glance tells one stuck process from a busy Mac.
private struct Cores: View {
    var cores: [Int]
    var hot = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(cores.enumerated()), id: \.offset) { _, busy in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(.quaternary)
                        .overlay(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(hot ? Color.orange : .accentColor)
                                .frame(height: max(2, 72 * Double(min(max(busy, 0), 100)) / 100))
                        }
                        .frame(minWidth: 2, maxWidth: 6)
                }
            }
            .frame(height: 72)
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: cores)
            Text("Cores").font(.footnote).foregroundStyle(hot ? Color.orange : .primary)
        }
        .padding(.horizontal, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Cores")
        .accessibilityValue(cores.map { "\($0)%" }.joined(separator: ", "))
    }
}

/// The helper's recent history, a point a minute: CPU and memory, then the network, each titled by its key.
/// A finger on either chart reads that minute on both, in place of the keys, with a tick as it crosses each
/// minute. Memory and Up are grey: the slow or small line that gives the other its context. Both charts label
/// their top line in the same width, so their plots line up and the finger is at one minute on both.
private struct History: View {
    var points: [[Double]]
    var memory: Bool
    @State private var picked: Date?

    var body: some View {
        let nearest = picked.flatMap { picked in
            points.min { abs($0[0] - picked.timeIntervalSince1970) < abs($1[0] - picked.timeIntervalSince1970) }
        }
        let peak = max(points.map { max($0[3], $0[4]) }.max() ?? 0, 1)
        VStack(alignment: .leading, spacing: 10) {
            Caption {
                if let nearest {
                    Text(Date(timeIntervalSince1970: nearest[0]).formatted(date: .omitted, time: .shortened)).fontWeight(.semibold)
                    Text("CPU \(Int(nearest[1]))%").foregroundStyle(Color.accentColor)
                    if memory { Text("Memory \(Int(nearest[2]))%").foregroundStyle(.secondary) }
                } else {
                    key("CPU", Color.accentColor)
                    if memory { key("Memory", Color.secondary) }
                }
            }
            Chart {
                ForEach(points, id: \.[0]) { point in
                    AreaMark(x: .value("Time", time(point)), y: .value("CPU", point[1]))
                        .foregroundStyle(LinearGradient(colors: [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0)],
                                                        startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Time", time(point)), y: .value("CPU", point[1]), series: .value("Reading", "CPU"))
                        .foregroundStyle(Color.accentColor)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                    if memory {
                        LineMark(x: .value("Time", time(point)), y: .value("Memory", point[2]), series: .value("Reading", "Memory"))
                            .foregroundStyle(Color.secondary)
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                    }
                }
                if let nearest { RuleMark(x: .value("Time", time(nearest))).foregroundStyle(.tertiary) }
            }
            .chartYScale(domain: 0...100)
            .chartYAxis { axis(values: [0, 50, 100]) { "\(Int($0))%" } }
            .chartXAxis(.hidden)
            .chartXSelection(value: $picked)
            .frame(height: 110)

            Caption {
                if let nearest {
                    Text("↓ \(rate(nearest[3]))").foregroundStyle(Color.accentColor)
                    Text("↑ \(rate(nearest[4]))").foregroundStyle(.secondary)
                } else {
                    key("Down", Color.accentColor)
                    key("Up", Color.secondary)
                }
            }
            .padding(.top, 6)
            Chart {
                ForEach(points, id: \.[0]) { point in
                    AreaMark(x: .value("Time", time(point)), y: .value("Down", point[3]))
                        .foregroundStyle(Color.accentColor.opacity(0.25))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Time", time(point)), y: .value("Down", point[3]), series: .value("Way", "Down"))
                        .foregroundStyle(Color.accentColor)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                    LineMark(x: .value("Time", time(point)), y: .value("Up", point[4]), series: .value("Way", "Up"))
                        .foregroundStyle(Color.secondary)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1))
                }
                if let nearest { RuleMark(x: .value("Time", time(nearest))).foregroundStyle(.tertiary) }
            }
            .chartYScale(domain: 0...peak)
            .chartYAxis { axis(values: [0, peak / 2, peak]) { $0 == peak ? rate($0) : "" } }
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 3)) }
            .chartXSelection(value: $picked)
            .frame(height: 90)
        }
        .padding(16)
        .sensoryFeedback(.selection, trigger: nearest?[0])
    }

    /// Grid lines with labels in one fixed width, so both charts' plots are the same width.
    private func axis(values: [Double], label: @escaping (Double) -> String) -> some AxisContent {
        AxisMarks(position: .trailing, values: values) { value in
            AxisGridLine().foregroundStyle(.quaternary)
            AxisValueLabel {
                Text(value.as(Double.self).map(label) ?? "")
                    .font(.caption2).monospacedDigit()
                    .frame(width: 62, alignment: .leading)
            }
        }
    }

    private func key(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 6, height: 6); Text(title).foregroundStyle(.secondary) }
    }

    private func time(_ point: [Double]) -> Date { Date(timeIntervalSince1970: point[0]) }
}

/// A chart's title line: its key, or the picked minute's readings. One height either way, so the charts do
/// not move under the finger.
private struct Caption<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) { content; Spacer(minLength: 0) }
            .font(.caption)
            .monospacedDigit()
            .lineLimit(1)
            .frame(height: 16)
    }
}

/// A container on this Mac: stopped ones first and red; a running one that serves a page opens it in Safari,
/// over the tailnet, and a long press copies its address.
struct ContainerLine: View {
    var item: Status.Container
    var host: String
    var icon: URL?                 // the page whose icon it shows: its own, or a sibling's


    var body: some View {
        let up = item.state == "running"
        let url = link(item, on: host)
        let line = HStack(spacing: 12) {
            ServiceIcon(name: item.name, url: icon ?? url, size: 28).opacity(up ? 1 : 0.5)
            Text(item.name).lineLimit(1)
            Spacer(minLength: 12)
            if !up { Text(item.state).foregroundStyle(.red) }
            if url != nil { Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        if let url {
            Link(destination: url) { line }
                .buttonStyle(RowPress())
                .contextMenu { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = url.absoluteString } }
        } else {
            line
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
            Panel(title: title, symbol: "clock.fill") {
                ForEach(Array(items.enumerated()), id: \.offset) { Line($1, icon: Icon($1.level == .warn ? "exclamationmark.triangle.fill" : "clock", .cyan)) }
            }
        }
    }
}
