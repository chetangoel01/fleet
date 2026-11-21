// The first screen: what needs attention, a card per Mac, then every container and the downloads.

import SwiftUI

struct Overview: View {
    @Environment(Store.self) private var store
    @State private var editing = false

    var body: some View {
        NavigationStack {
            Group {
                if store.saved.isEmpty {
                    ContentUnavailableView {
                        Label("No Macs", systemImage: "desktopcomputer")
                    } description: {
                        Text("Add a Mac by its name on your tailnet. It needs Fleet's helper running and port 4791 forwarded.")
                    } actions: {
                        Button("Add a Mac") { editing = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    content
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Fleet")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Macs", systemImage: "list.bullet") { editing = true }
                }
            }
            .navigationDestination(for: String.self) { name in MacPage(name: name) }
            .sheet(isPresented: $editing) { MacsEditor() }
        }
    }

    private var content: some View {
        let macs = store.macs
        let alerts = store.alerts
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let at = store.answeredAt {
                    Text("As of \(at.formatted(date: .omitted, time: .shortened))")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .padding(.top, -12)
                }
                if !alerts.isEmpty {
                    Panel(title: "Needs attention") {
                        ForEach(Array(alerts.enumerated()), id: \.offset) { _, problem in
                            Line(title: problem.subject, value: problem.detail, level: problem.level, dot: problem.level)
                        }
                    }
                    .transition(.opacity)
                }
                VStack(spacing: 12) {
                    ForEach(macs) { mac in
                        NavigationLink(value: mac.id) { Card(mac: mac) }.buttonStyle(Pressable())
                    }
                }
                Services(macs: macs)
                Downloads(macs: macs)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            // The cards move down for a warning that arrives, in place of a jump.
            .animation(.snappy(duration: 0.25), value: alerts.count)
        }
        .refreshable { await store.refresh() }
    }
}

/// What tells one Mac's state at a glance: power, CPU, memory and the drive closest to full.
struct Card: View {
    var mac: Mac

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: symbol(mac.status?.hardware))
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Dot(level: mac.level)
                        Text(mac.id).font(.headline)
                    }
                    Text(mac.caption).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            if let status = mac.status {
                HStack(spacing: 18) {
                    if let cpu = status.cpu?.usagePct {
                        // Orange is for the temperature, so a hot CPU says it under the ring.
                        let heat = status.thermal.cpuC.flatMap { $0 >= 90 ? $0 : nil }
                        Gauge(title: heat.map { "CPU \(Int($0.rounded()))°" } ?? "CPU", percent: Double(cpu), tint: heat == nil ? .accentColor : .orange)
                    }
                    if let used = status.memory.usedPct {
                        Gauge(title: "Memory", percent: used, tint: (status.memory.freePct ?? 100) < 10 ? .orange : .accentColor)
                    }
                    if let disk = tightest(status) {
                        DriveBar(disk: disk, low: status.lowDisks.contains { $0.name == disk.name })
                            .padding(.bottom, 18)
                    }
                }
                ForEach(Array(mac.found.filter { $0.subject == mac.id }.enumerated()), id: \.offset) { _, problem in
                    Label(problem.detail.prefix(1).uppercased() + problem.detail.dropFirst(), systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(problem.level.color)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .opacity(mac.pending && mac.status != nil ? 0.55 : 1)
        .animation(.easeOut(duration: 0.2), value: mac.pending)
        .contentShape(Rectangle())
        .foregroundStyle(.primary)
    }
}

/// Every container on every Mac. A running one with a port opens in Safari, over the tailnet.
struct Services: View {
    var macs: [Mac]

    var body: some View {
        let hosts = macs.compactMap { mac in mac.status?.containers.items.flatMap { $0.isEmpty ? nil : (mac.id, $0) } }
        let stopped = hosts.flatMap(\.1).filter { $0.state != "running" }.count
        if !hosts.isEmpty {
            Panel(title: "Services", value: stopped > 0 ? "\(stopped) stopped" : "\(hosts.flatMap(\.1).count)") {
                ForEach(hosts, id: \.0) { host, items in
                    ForEach(items, id: \.name) { item in ContainerLine(item: item, host: host, named: hosts.count > 1) }
                }
            }
        }
    }
}

struct ContainerLine: View {
    var item: Status.Container
    var host: String
    var named = false

    var body: some View {
        let up = item.state == "running"
        // 6881 is the torrent port, which no browser can open.
        let port = up ? item.ports?.first { $0 != 6881 } : nil
        let link = port.flatMap { URL(string: "http://\(host):\($0)") }
        let value = up ? port.map { "\(host):\($0)" } ?? (named ? host : "") : item.state
        let line = Line(title: item.name, value: value, level: up ? nil : .bad, dot: up ? .ok : .bad)
        if let link {
            Link(destination: link) { line.contentShape(Rectangle()) }.foregroundStyle(.primary)
        } else {
            line
        }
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
                    VStack(alignment: .leading, spacing: 6) {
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
