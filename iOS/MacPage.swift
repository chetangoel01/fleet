// One Mac: rings for what changes most, three hours of history, then every reading as a row,
// as in the menu's flyout, and its containers and scheduled jobs.

import Charts
import SwiftUI

struct MacPage: View {
    var name: String
    @Environment(Store.self) private var store

    var body: some View {
        let mac = store.macs.first { $0.id == name }
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let mac, let status = mac.status {
                    Readings(mac: mac, status: status)
                } else if let mac {
                    ContentUnavailableView {
                        Label(mac.failure == nil ? "Asking…" : "Not answering", systemImage: symbol(nil))
                    } description: {
                        Text(mac.failure ?? "")
                    }
                    .padding(.top, 60)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
    }
}

private struct Readings: View {
    var mac: Mac
    var status: Status

    var body: some View {
        let now = Date()
        let groups = readings(status, on: mac.machine, now: now)
        let found = mac.found
        let containers = status.containers.items ?? []
        let jobs = jobRows(status, on: mac.machine, now: now)

        Header(mac: mac, status: status)
        Actions(mac: mac, status: status)

        if !found.isEmpty {
            Panel(title: "Needs attention") {
                ForEach(Array(found.enumerated()), id: \.offset) { _, problem in
                    let own = problem.subject == mac.id
                    Line(title: own ? problem.detail.prefix(1).uppercased() + problem.detail.dropFirst() : problem.subject,
                         value: own ? "" : problem.detail, level: problem.level, dot: problem.level)
                }
            }
        }

        Rings(status: status)

        if let points = status.history?.points?.filter({ $0.count == 5 }), points.count > 1 {
            History(points: points, memory: status.memory.usedPct != nil)
        }

        Panel(title: "Now") { ForEach(Array((groups.now + groups.more).enumerated()), id: \.offset) { Line($1) } }
        if !groups.storage.isEmpty {
            Panel(title: "Storage") { ForEach(Array(groups.storage.enumerated()), id: \.offset) { Line($1) } }
        }
        if !containers.isEmpty {
            Panel(title: "Services") { ForEach(containers, id: \.name) { ContainerLine(item: $0, host: mac.id) } }
        }
        if !jobs.rows.isEmpty {
            JobPanels(rows: jobs.rows)
        }
    }
}

/// The Mac's symbol, name and what it is, centred as on a contact card.
private struct Header: View {
    var mac: Mac
    var status: Status

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol(status.hardware))
                .font(.system(size: 56, weight: .ultraLight))
                .foregroundStyle(.secondary)
                .frame(height: 64)
            HStack(spacing: 8) {
                Dot(level: mac.level)
                Text(mac.id).font(.title2.weight(.semibold))
            }
            Text(about).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    private var about: String {
        [status.hardware?.os.map { "macOS \($0)" }, status.uptimeS.map { "up \(span($0))" }, summary(status).nilIfEmpty]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// What is done to a Mac from the phone, as round buttons under its name.
private struct Actions: View {
    var mac: Mac
    var status: Status
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        HStack(spacing: 28) {
            // Only a helper from 0.2.0 on can be told to keep its Mac awake.
            if let kept = status.awake.fleet {
                if kept.on {
                    Button { hold(nil) } label: {
                        Round(title: kept.until.map { "Until \($0.formatted(date: .omitted, time: .shortened))" } ?? "Kept awake",
                              symbol: "cup.and.saucer.fill", lit: true)
                    }
                    .accessibilityLabel("Stop keeping awake")
                } else {
                    Menu {
                        Button("Keep Awake") { hold(0) }
                        Button("Keep Awake for 2 Hours") { hold(120) }
                    } label: {
                        Round(title: "Keep awake", symbol: "cup.and.saucer", lit: false)
                    }
                    .accessibilityLabel("Keep awake")
                }
            }
        }
        .buttonStyle(Pressable())
        .disabled(busy)
        .frame(maxWidth: .infinity)
        .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
    }

    private func hold(_ minutes: Int?) {
        busy = true
        Task {
            outcome = await store.hold(mac, minutes: minutes)
            busy = false
            outcome = nil
        }
    }
}

private struct Round: View {
    var title: String
    var symbol: String
    var lit: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 52, height: 52)
                .foregroundStyle(lit ? Color.white : Color.accentColor)
                .background(lit ? Color.accentColor : Color(.secondarySystemGroupedBackground), in: Circle())
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// CPU, memory and the drive closest to full as rings, with what qualifies each underneath.
private struct Rings: View {
    var status: Status

    var body: some View {
        let disk = tightest(status)
        HStack(alignment: .top) {
            if let cpu = status.cpu?.usagePct {
                ring("CPU", Double(cpu), hot: (status.thermal.cpuC ?? 0) >= 90,
                     under: status.thermal.cpuC.map { "\(Int($0.rounded()))°" })
            }
            if let used = status.memory.usedPct {
                ring("Memory", used, hot: (status.memory.freePct ?? 100) < 10,
                     under: status.memory.swapUsedMb.flatMap { $0 >= 100 ? "\(megabytes($0)) swap" : nil })
            }
            if let disk {
                ring(disk.name, 100 * (1 - disk.freeGb / max(disk.totalGb, 1)), hot: status.lowDisks.contains { $0.name == disk.name },
                     under: "\(gigabytes(disk.freeGb)) free")
            }
        }
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func ring(_ title: String, _ percent: Double, hot: Bool, under: String?) -> some View {
        VStack(spacing: 4) {
            Gauge(title: title, percent: percent, tint: hot ? .orange : .accentColor, size: 72)
            Text(under ?? " ").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }
}

/// CPU and memory over the helper's last three hours, a point a minute.
private struct History: View {
    var points: [[Double]]
    var memory: Bool

    var body: some View {
        let series = [("CPU", 1)] + (memory ? [("Memory", 2)] : [])
        Panel(title: "Last 3 hours") {
            Chart {
                ForEach(series, id: \.0) { title, index in
                    ForEach(points, id: \.[0]) { point in
                        LineMark(x: .value("Time", Date(timeIntervalSince1970: point[0])), y: .value("Percent", point[index]))
                            .foregroundStyle(by: .value("Reading", title))
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                    }
                }
            }
            .chartYScale(domain: 0...100)
            .chartYAxis {
                AxisMarks(values: [0, 50, 100]) { value in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel { if let percent = value.as(Int.self) { Text("\(percent)%") } }
                }
            }
            .chartForegroundStyleScale(["CPU": Color.accentColor, "Memory": Color.purple])
            .chartLegend(position: .top, alignment: .leading)
            .frame(height: 150)
            .padding(16)
        }
    }
}

/// Scheduled jobs come as a header row per app, then its jobs: a panel for each.
private struct JobPanels: View {
    var rows: [Row]

    var body: some View {
        let groups = rows.reduce(into: [(String, [Row])]()) { groups, row in
            if row.isHeader { groups.append((row.title, [])) } else if !groups.isEmpty { groups[groups.count - 1].1.append(row) }
        }
        ForEach(groups, id: \.0) { title, items in
            Panel(title: title) { ForEach(Array(items.enumerated()), id: \.offset) { Line($1) } }
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
