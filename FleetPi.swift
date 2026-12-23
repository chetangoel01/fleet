// The Raspberry Pi in Fleet's window: its card on the overview and its page. Everything here comes from the Pi's
// watcher (pi/fleet-watch.py), asked with the Macs (`Fleet.pi`); the rows are the iPhone app's, from
// Shared/PiStatus.swift, so the two say the same thing. The menu's row and flyout are `piRow` in FleetMenu.swift.

import SwiftUI

/// The Pi's picture: the iPhone app's drawing of a Raspberry Pi 4 board from above (iOS/icon/raspberry-pi.svg), carried
/// as a PNG in the app's resources. No logo. Grey and faint while the Pi does not answer.
let piImage: NSImage? = Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("raspberry-pi@3x.png")) }

struct PiPicture: View {
    var width: CGFloat
    var off = false

    var body: some View {
        Group {
            if let piImage {
                Image(nsImage: piImage).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "cpu").resizable().scaledToFit().padding(width * 0.2).foregroundStyle(.secondary)
            }
        }
        .frame(width: width, height: width * 0.72)
        .grayscale(off ? 1 : 0)
        .opacity(off ? 0.5 : 1)
        .accessibilityHidden(true)
    }
}

/// The Pi as a card across the overview, under the Macs': its picture, then as on a Mac's card its CPU (with its
/// temperature), memory and the SD card's free space, and its backup drive as a bar with what Time Machine last did
/// there. While it does not answer, its last answer stays, faded, under why ("watcher not answering", "offline", "out of
/// reach" while this Mac is off the tailnet). Too narrow for the picture,
/// the card goes without it.
struct PiCard: View {
    var state: PiState

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 20) {
                PiPicture(width: 132, off: !state.answering).padding(.vertical, -6)
                facts
            }
            facts
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dimmed(while: state.pending)
        .tile()
        .contentShape(Rectangle())
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Dot(level: state.level)
                Text("Raspberry Pi").font(.headline)
                Spacer(minLength: 12)
                caption.lineLimit(1)
            }
            if let pi = state.pi {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(figures(pi), id: \.title) { Figure(row: $0, compact: true).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    if let drive = state.drive, drive.fresh, drive.mounted == true, let free = drive.freeGb, let total = drive.totalGb {
                        Drive(disk: Status.Disk(name: "Backup drive", freeGb: free, totalGb: total), low: false, compact: true, note: backupNote(drive))
                    }
                }
                .animation(.easeOut(duration: 0.25)) { $0.opacity(state.failure == nil ? 1 : 0.5) }
            }
        }
    }

    /// Beside its name, where a Mac's card has its battery and power: the model and how many times power dipped since
    /// start-up ("power good" from a watcher before 2026-12-09), or "Power too low" in red.
    @ViewBuilder private var caption: some View {
        if state.failure != nil {
            Text(state.why.word("watcher")).foregroundStyle(.secondary)
        } else if let pi = state.pi {
            if pi.underVoltageNow == true {
                Label("Power too low", systemImage: "bolt.trianglebadge.exclamationmark").foregroundStyle(.red)
            } else {
                Label([pi.shortModel, pi.underVoltageNow == false ? pi.dips ?? "power good" : nil].compactMap { $0 }.joined(separator: " · "), systemImage: "bolt")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// CPU with its temperature (in orange while hot or slowed down), memory and the SD card.
    private func figures(_ pi: Status.Pi) -> [Row] {
        var rows: [Row] = []
        if let cpu = pi.cpuShare {
            let load = "\(Int(cpu.rounded()))%", heat = pi.tempC.map { "\(Int($0.rounded()))°" }
            rows.append(Row(title: "CPU", value: ([load, heat].compactMap { $0 }).joined(separator: " · "), level: pi.hot ? .warn : nil, warm: pi.hot ? heat : nil))
        }
        if let memory = pi.memoryUsedPct {
            let used = pi.memoryUsedGb.flatMap { used in pi.memoryTotalGb.map { "\(String(format: "%.1f", used)) of \(memorySize($0))" } }
            rows.append(Row(title: "Memory", value: "\(Int(memory.rounded()))% · " + (used ?? "used")))
        }
        if let free = pi.sdFreeGb {
            rows.append(Row(title: "SD card", value: "\(gigabytes(free)) · free", level: free / max(pi.sdTotalGb ?? free, 1) < 0.1 ? .warn : nil))
        }
        return rows
    }

    /// What Time Machine is doing on the drive: writing now, else when it last finished a backup there.
    private func backupNote(_ drive: Status.PiDrive) -> String? {
        if let speed = drive.writing { return "Backing up \(drive.mac) · \(Int(speed.rounded())) MB/s" }
        return drive.backups?.last.map { "Backed up \(ago($0))" }
    }
}

/// The Pi's page, laid out like a Mac's: its picture, name, model, OS and uptime with Open Terminal; its warnings;
/// a tile each for temperature, CPU, memory and power; its storage; Time Machine on its drive; its services; the
/// network; and what it is and runs.
struct PiPage: View {
    var state: PiState

    var body: some View {
        if let pi = state.pi {
            let drive = state.drive
            let reach = piReach(state.answering ? nil : state.why)
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .center, spacing: 18) {
                    PiPicture(width: 150, off: !state.answering)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Dot(level: state.level)
                            Text("Raspberry Pi").font(.title2.weight(.semibold))
                        }
                        Text(about(pi)).foregroundStyle(.secondary)
                        // One button, so it carries its name.
                        HStack(spacing: 6) {
                            ForEach(reach.prefix(1), id: \.title) { Act(row: $0) }
                        }
                        .padding(.top, 6)
                    }
                }
                // Restart Watcher, while the Pi is on the tailnet and its watcher does not answer.
                if reach.count > 1 {
                    Flow(spacing: 8) { ForEach(reach.dropFirst(), id: \.title) { Act(row: $0) } }.padding(.top, -8)
                }
                if !state.problems.isEmpty {
                    Box(title: "Needs attention", symbol: "exclamationmark.triangle") {
                        // With what a warning counts beside it (the Macs it does not watch), and why in the tooltip.
                        Rows(rows: state.problems.map { Row(title: $0.whole.prefix(1).uppercased() + $0.whole.dropFirst(), level: $0.level, dot: $0.level, note: $0.note) }).tile()
                    }
                }
                Spread(minimum: 160) {        // across the width, as a Mac's tiles
                    ForEach(Array(tiles(pi).enumerated()), id: \.offset) { _, tile in
                        Tile(row: tile.row, share: tile.share, extra: tile.extra)
                    }
                }
                Box(title: "Storage", symbol: "internaldrive") {
                    Spread(minimum: 190) {
                        if let free = pi.sdFreeGb, let total = pi.sdTotalGb {
                            Drive(disk: Status.Disk(name: "SD card", freeGb: free, totalGb: total), low: free / max(total, 1) < 0.1, symbol: "sdcard").tile()
                        }
                        if let drive, drive.fresh, drive.mounted == true, let free = drive.freeGb, let total = drive.totalGb {
                            Drive(disk: Status.Disk(name: "Backup drive", freeGb: free, totalGb: total), low: false, symbol: "clock.arrow.circlepath").tile()
                        }
                    }
                    // The drive's health, wear and the last day's heat and writing; or why its space is not shown.
                    let more: [Row] = drive.map { drive in (drive.fresh && drive.mounted == true ? [] : [piDriveRow(drive)].compactMap { $0 }) + piDriveRows(drive) } ?? []
                    if !more.isEmpty { Rows(rows: more).tile() }
                }
                if let drive, drive.backups != nil || drive.fresh {
                    Box(title: "Time Machine", symbol: "clock.arrow.circlepath", value: drive.mac) { Rows(rows: piBackupRows(drive)).tile() }
                }
                if let services = pi.services, !services.isEmpty {
                    let running = services.filter(\.active).count
                    Box(title: "Services", symbol: "gearshape.2", value: running == services.count ? "\(running) running" : "\(running) of \(services.count) running",
                        level: running == services.count ? nil : .bad) {
                        Rows(rows: services.map { service in
                            Row(title: serviceName(service.unit), value: piServiceValue(service, drive, watching: state.answer?.push?.watching),
                                level: service.active ? nil : .bad, dot: service.active ? .ok : .bad, note: service.unit)
                        })
                        .tile()
                    }
                }
                let links = network(pi)
                if !links.isEmpty {
                    Box(title: "Network", symbol: "network") { Facts(rows: links).tile() }
                }
                let system = piSystemRows(pi) + piReadings(pi).filter { ["Load", "Swap"].contains($0.title) }
                if !system.isEmpty {
                    Box(title: "Details", symbol: "info.circle") { Facts(rows: system).tile() }
                }
            }
            .dimmed(while: state.pending)
        } else {
            ContentUnavailableView {
                VStack(spacing: 8) {
                    PiPicture(width: 160, off: true)
                    Text("Raspberry Pi").font(.title2.weight(.semibold))
                }
            } description: {
                Text(state.failure == nil ? "" : state.why.sentence("the Raspberry Pi", "watcher"))
            } actions: {
                if state.failure != nil {
                    ForEach(piReach(state.why), id: \.title) { Act(row: $0) }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 400)
            .help(state.failure ?? "")
        }
    }

    /// "Raspberry Pi 4 Model B Rev 1.4 · Raspberry Pi OS 12 · up 1 month", after "Offline, last heard at 4:10 PM" (or
    /// "Watcher not answering", "Out of reach") while it does not answer; "last heard Tuesday at 4:10 PM" from another day.
    private func about(_ pi: Status.Pi) -> String {
        let word = state.why.word("watcher")
        let heard = state.answeredAt.map { ", last heard \(answered($0))" } ?? ""
        let silent: String? = state.failure == nil ? nil : word.prefix(1).uppercased() + word.dropFirst() + heard
        return [silent, pi.model, pi.osName, pi.uptimeS.map { "up \(span($0))" }].compactMap { $0 }.joined(separator: " · ")
    }

    /// Temperature with the day's peak (or that the firmware slows the Pi down now), CPU with its clock, memory with a
    /// ring and swap, and power as the dips the kernel saw since start-up.
    private func tiles(_ pi: Status.Pi) -> [(row: Row, share: Double?, extra: String)] {
        var tiles: [(row: Row, share: Double?, extra: String)] = []
        if let temperature = pi.tempC {
            // From a watcher before 2026-12-09, whether it was slowed since start-up in place of the peak.
            let under = pi.slowedNow ? "slowed down now" : pi.tempMaxCDay.map { "peak \(Int($0.rounded()))° \(pi.day)" }
                ?? pi.throttling.map { $0.value.hasPrefix("Not now") ? "slowed earlier" : "not throttled" }
            tiles.append((Row(title: "Temperature", value: (["\(Int(temperature.rounded()))°", under].compactMap { $0 }).joined(separator: " · "),
                              level: pi.hot ? .warn : nil), nil, ""))
        }
        if let cpu = pi.cpuShare {
            let clock = pi.cpuMhz.flatMap { now in pi.cpuMaxMhz.map { String(format: "%.1f of %.1f GHz", now / 1000, $0 / 1000) } }
            tiles.append((Row(title: "CPU", value: (["\(Int(cpu.rounded()))%", clock ?? pi.cores.map { "\($0) cores" }].compactMap { $0 }).joined(separator: " · ")), nil, ""))
        }
        if let memory = pi.memoryUsedPct {
            let used = pi.memoryUsedGb.flatMap { used in pi.memoryTotalGb.map { "\(String(format: "%.1f", used)) of \(memorySize($0))" } }
            let swap = pi.swapUsedGb.flatMap { $0 >= 0.01 ? "\(piGigabytes($0)) swap" : nil } ?? ""
            tiles.append((Row(title: "Memory", value: "\(Int(memory.rounded()))% · " + (used ?? "used")), memory / 100, swap))
        }
        // How many times power dipped since start-up, large, and when it last did; Too low in red while it is. From a
        // watcher before 2026-12-09, Good or Too low with what the firmware saw.
        if let now = pi.underVoltageNow {
            if let count = pi.underVoltageEvents {
                let dips = "\(count) dip\(count == 1 ? "" : "s")"
                let when = now ? "\(dips) \(pi.dipsSince)" : count == 0 ? pi.dipsSince : pi.underVoltageLast.map { "last \(dayOrTime($0))" } ?? pi.dipsSince
                tiles.append((Row(title: "Power", value: "\(now ? "Too low" : dips) · \(when)", level: now ? .bad : nil), nil, ""))
            } else if let power = piReadings(pi).first(where: { $0.title == "Power" }) {
                tiles.append((power, nil, now ? "under-voltage now" : pi.underVoltageSinceStart == true ? "" : "no dips since start-up"))
            }
        }
        return tiles
    }

    /// Tailscale on the Pi and its address, its wired link and name, and how this Mac reaches it over the tailnet.
    private func network(_ pi: Status.Pi) -> [Row] {
        var rows: [Row] = []
        if let running = pi.tailscaleRunning { rows.append(Row(title: "Tailscale", value: running ? "Connected" : "Off")) }
        if let address = pi.tailscaleIp { rows.append(Row(title: "Tailscale address", value: address)) }
        if let speed = pi.ethernetMbps { rows.append(Row(title: "Ethernet", value: ethernet(speed))) }
        if let name = pi.hostname { rows.append(Row(title: "Name", value: name)) }
        let here = fleet.macs.first { $0.machine.ssh == nil }?.status?.tailnet?.peers ?? []
        if let peer = here.first(where: { $0.name.lowercased() == piName }) {
            rows.append(Row(title: "Path from this Mac", value: peer.direct ? "Direct" : peer.active ? "Through Tailscale's \(peer.relay) relay" : "Idle"))
        }
        return rows
    }
}
