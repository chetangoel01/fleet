// The Raspberry Pi beside m1-server, which watches the Macs and holds m1-server's Time Machine drive: its card on the
// first screen and its page. Everything here comes from fleet-watch's /status (pi/fleet-watch.py). A watcher from
// before 2026-12-08 gives fewer readings, and the rows it does not give are left out.

import SwiftUI

/// The Pi's picture: Fleet's own drawing of a Raspberry Pi 4 board from above (iOS/icon/raspberry-pi.svg), standing
/// where each Mac has the picture macOS draws of it. No logo. Grey and faint while the Pi does not answer.
struct PiPicture: View {
    var width: CGFloat
    var off = false

    var body: some View {
        Image("RaspberryPi")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: width, height: width * 0.72)
            .grayscale(off ? 1 : 0)
            .opacity(off ? 0.5 : 1)
            .accessibilityHidden(true)
    }
}

/// The Pi as a card like a Mac's: its picture, its power, CPU, memory and the SD card's free space, then its
/// temperature, the backup drive, the last backup and its uptime with its services. Shown once the Pi has answered;
/// while it does not, its last answer stays, greyed, under "Not answering". Its own warnings, in their colour,
/// under its power, as on a Mac's card.
struct PiCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        if let pi = store.pi {
            let off = !store.piAnswering
            let drive = store.piDrive
            let hot = (pi.tempC ?? 0) >= 80 || pi.slowedNow
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    PiPicture(width: 124, off: off)
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Raspberry Pi").font(.title3.weight(.semibold)).foregroundStyle(off ? .secondary : .primary).lineLimit(1)
                            if off {
                                Text("Not answering").font(.footnote).foregroundStyle(.secondary)
                            } else {
                                if pi.underVoltageNow == true {
                                    Label("Power too low", systemImage: "bolt.trianglebadge.exclamationmark").font(.footnote).foregroundStyle(.red)
                                } else if pi.underVoltageNow == false {
                                    Label(pi.shortModel.map { "\($0) · Power good" } ?? "Power good", systemImage: "bolt")
                                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                                ForEach(Array(piProblems(pi, drive).enumerated()), id: \.offset) { ProblemLabel(problem: $1) }
                            }
                        }
                        HStack(alignment: .top, spacing: 0) {
                            if let cpu = pi.cpuShare {
                                Reading(value: "\(Int(cpu.rounded()))%", title: hot ? "CPU \(Int((pi.tempC ?? 0).rounded()))°" : "CPU", hot: hot)
                            }
                            if let memory = pi.memoryUsedPct { Reading(value: "\(Int(memory.rounded()))%", title: "Memory") }
                            if let free = pi.sdFreeGb { Reading(value: gigabytes(free), title: "Free") }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Divider().padding(.bottom, 4)
                    if let temperature = pi.tempC {
                        let state = pi.throttleKnown ? (pi.slowedNow ? " · slowed down" : " · not throttled") : ""
                        Fact(symbol: "thermometer.medium", text: "\(Int(temperature.rounded())) °C" + state, label: "Temperature")
                    }
                    if let row = PiPage.driveRow(drive) { Fact(symbol: "externaldrive", text: "Backup drive · \(row.value)", label: "Backup drive") }
                    if let backup = backupFact(drive) { Fact(symbol: "clock.arrow.circlepath", text: backup, label: "Time Machine") }
                    let up = pi.uptimeS.map { "Up \(span($0))" }
                    let services = pi.services.flatMap { all -> String? in
                        guard !all.isEmpty else { return nil }
                        let running = all.filter(\.active).count
                        return running == all.count ? "\(all.count) services running" : "\(running) of \(all.count) services running"
                    }
                    if up != nil || services != nil {
                        Fact(symbol: "clock", text: [up, services].compactMap { $0 }.joined(separator: " · "), label: "Uptime")
                    }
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

    /// What Time Machine is doing on the drive: writing now (the last sample's speed, while the Mac is connected),
    /// else when it last finished a backup there.
    private func backupFact(_ drive: Status.PiDrive?) -> String? {
        guard let drive else { return nil }
        if drive.fresh, drive.macConnected == true, let speed = drive.writeMbs, speed >= 1 {
            return "Backing up \(drive.mac) · \(Int(speed.rounded())) MB/s"
        }
        guard let last = drive.backups?.last else { return nil }
        return "Backed up \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))"
    }
}

/// The Pi's page, laid out like a Mac's: its picture over its model, operating system and uptime, and its warnings;
/// then its readings as rows, its storage, Time Machine on its drive, the network, its services and what it runs.
struct PiPage: View {
    static let id = "fleet-watch on the Raspberry Pi"     // its place among the Macs' names in navigation
    @Environment(Store.self) private var store

    var body: some View {
        ScrollView {
            if let pi = store.pi {
                let drive = store.piDrive
                VStack(alignment: .leading, spacing: 24) {
                    VStack(spacing: 3) {
                        PiPicture(width: 230, off: !store.piAnswering)
                        Text(pi.shortModel.map { "Raspberry \($0)" } ?? "Raspberry Pi").font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        Text([store.piAnswering ? nil : "Not answering", pi.osName, pi.uptimeS.map { "up \(span($0))" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        let problems = store.piAnswering ? piProblems(pi, drive) + (pi.underVoltageNow == true ? [Problem(subject: "Raspberry Pi", detail: "power too low", level: .bad)] : []) : []
                        if !problems.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(problems.enumerated()), id: \.offset) { ProblemLabel(problem: $1) }
                            }
                            .padding(.top, 10)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    Panel { ForEach(Array(readings(pi).enumerated()), id: \.offset) { Line($1) } }

                    Panel(title: "Storage") {
                        if let free = pi.sdFreeGb, let total = pi.sdTotalGb {
                            DriveLine(disk: Status.Disk(name: "SD card", freeGb: free, totalGb: total), low: free / max(total, 1) < 0.1)
                        }
                        if let drive { driveLines(drive) }
                    }

                    if let drive, drive.backups != nil || drive.fresh {
                        Panel(title: "Time Machine", value: drive.mac) {
                            ForEach(Array(backupRows(drive).enumerated()), id: \.offset) { Line($1) }
                        }
                    }

                    if pi.tailscaleRunning != nil || pi.ethernetMbps != nil {
                        Panel(title: "Network", value: pi.tailscaleIp ?? "") {
                            if let running = pi.tailscaleRunning {
                                Line(title: "Tailscale", value: running ? "Connected" : "Off", level: running ? nil : .bad)
                            }
                            if let address = pi.tailscaleIp {
                                Line(title: "Address", value: address)
                                    .contextMenu { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = address } }
                            }
                            if let speed = pi.ethernetMbps {
                                Line(title: "Ethernet", value: speed == 0 ? "Unplugged" : speed >= 1000 ? "\(speed / 1000) Gb/s" : "\(speed) Mb/s")
                            }
                            if let name = pi.hostname { Line(title: "Name", value: name) }
                        }
                    }

                    if let services = pi.services, !services.isEmpty {
                        Panel(title: "Services") {
                            ForEach(services, id: \.unit) { service in
                                Line(title: serviceName(service.unit), value: serviceValue(service, drive), level: service.active ? nil : .bad, note: service.unit)
                            }
                        }
                    }

                    let system = systemRows(pi)
                    if !system.isEmpty {
                        Panel(title: "System") { ForEach(Array(system.enumerated()), id: \.offset) { Line($1) } }
                    }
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
        if drive.fresh, drive.mounted == true, let free = drive.freeGb {
            return Row(title: "Backup drive", value: "\(gigabytes(free)) free" + (drive.tempC.map { " · \($0) °C" } ?? ""))
        }
        return drive.mounted == false ? Row(title: "Backup drive", value: "Not mounted", level: .bad) : unread("Backup drive", nil)
    }

    /// Temperature, power, throttling, CPU, its clock and load, memory and swap.
    private func readings(_ pi: Status.Pi) -> [Row] {
        var rows: [Row] = []
        if let temperature = pi.tempC {
            rows.append(Row(title: "Temperature", value: "\(Int(temperature.rounded())) °C", level: temperature >= 80 ? .warn : nil))
        }
        if let now = pi.underVoltageNow {
            rows.append(now ? Row(title: "Power", value: "Too low", level: .bad)
                            : Row(title: "Power", value: pi.underVoltageSinceStart == true ? "Good · dipped since start-up" : "Good"))
        }
        if pi.throttleKnown {
            let since = pi.throttledSinceStart == true || pi.freqCappedSinceStart == true || pi.softTempLimitSinceStart == true
            if pi.slowedNow {
                let why = pi.throttledNow == true || pi.softTempLimitNow == true ? "Slowed down by heat" : "Clock capped"
                rows.append(Row(title: "Throttling", value: why, level: .warn))
            } else {
                rows.append(Row(title: "Throttling", value: since ? "None · slowed down since start-up" : "None since start-up"))
            }
        }
        if let cpu = pi.cpuShare {
            rows.append(Row(title: "CPU", value: "\(Int(cpu.rounded()))%" + (pi.cores.map { " of \($0) cores" } ?? "")))
        }
        if let now = pi.cpuMhz, let top = pi.cpuMaxMhz {
            rows.append(Row(title: "Clock", value: "\(ghz(now)) of \(ghz(top))"))
        }
        if let loads = pi.loads, loads.count == 3 {
            rows.append(Row(title: "Load", value: loads.map { String(format: "%.2f", $0) }.joined(separator: " · ")))
        }
        if let used = pi.memoryUsedGb, let total = pi.memoryTotalGb {
            rows.append(Row(title: "Memory", value: "\(Int((pi.memoryUsedPct ?? 0).rounded()))% · \(String(format: "%.1f", used)) of \(memorySize(total))"))
        } else if let memory = pi.memoryUsedPct {
            rows.append(Row(title: "Memory", value: "\(Int(memory.rounded()))% used"))
        }
        if let used = pi.swapUsedGb, let total = pi.swapTotalGb, used >= 0.01 {
            rows.append(Row(title: "Swap", value: "\(megabytes(used)) of \(megabytes(total))"))
        }
        return rows
    }

    /// The backup drive as a bar, then its health, wear and the last day's heat and writing.
    @ViewBuilder private func driveLines(_ drive: Status.PiDrive) -> some View {
        if drive.fresh {
            if drive.mounted == true, let free = drive.freeGb, let total = drive.totalGb {
                DriveLine(disk: Status.Disk(name: "Backup drive", freeGb: free, totalGb: total), low: false)
                Line(piDriveHealth(drive))
                if let wear = drive.wearPct {
                    Line(title: "Wear", value: "\(wear)% of its rated life", level: wear >= 80 ? .warn : nil)
                }
                if let hottest = drive.hottestCDay {
                    Line(title: "Hottest in 24 hours", value: "\(hottest) °C", level: hottest >= 80 ? .warn : nil)
                }
                if let written = drive.writtenGbDay { Line(title: "Written in 24 hours", value: gigabytes(written)) }
                if let errors = drive.usbErrors, errors > 0 {
                    Line(title: "USB errors", value: "\(errors) in 5 minutes", level: .warn)
                }
            } else {
                Line(title: "Backup drive", value: "Not mounted", level: .bad)
            }
        } else {
            Line(unread("Backup drive", nil))
        }
    }

    /// The last backup Time Machine finished on the drive, how many it keeps there, what it is doing and the space
    /// it has used of what the share lets it fill.
    private func backupRows(_ drive: Status.PiDrive) -> [Row] {
        var rows: [Row] = []
        let now = Date()
        if let backups = drive.backups {
            if let last = backups.last {
                rows.append(Row(title: "Last backup", value: RelativeDateTimeFormatter().localizedString(for: last, relativeTo: now),
                                level: now.timeIntervalSince(last) > 26 * 3600 ? .warn : nil))
            } else {
                rows.append(Row(title: "Last backup", value: "None yet"))
            }
            if backups.count > 0, let first = backups.first {
                rows.append(Row(title: "Backups kept", value: "\(backups.count) since \(first.formatted(.dateTime.month(.abbreviated).day()))"))
            }
        }
        if drive.fresh, let connected = drive.macConnected {
            let writing = drive.writeMbs.flatMap { $0 >= 1 ? $0 : nil }
            rows.append(Row(title: "Now", value: !connected ? "Not connected" : writing.map { "Backing up · \(Int($0.rounded())) MB/s" } ?? "Connected"))
        }
        if let used = drive.usedGb, let cap = drive.capGb {
            rows.append(Row(title: "Space used", value: "\(gigabytes(used)) of \(gigabytes(cap)) allowed"))
        }
        return rows
    }

    /// What a service is doing: the watcher names the Macs it watches, the drive log when it last wrote.
    private func serviceValue(_ service: Status.Pi.Service, _ drive: Status.PiDrive?) -> String {
        guard service.active else { return service.state == "failed" ? "Failed" : "Stopped" }
        if service.unit == "fleet-watch", let watching = store.piWatching, !watching.isEmpty {
            return "Watching " + watching.map { entry in String(entry.prefix { $0 != "@" }) }.joined(separator: ", ")
        }
        if service.unit == "tm-disk-monitor.timer", let at = drive?.at {
            return "Wrote " + RelativeDateTimeFormatter().localizedString(for: at, relativeTo: Date())
        }
        return service.unit.hasSuffix(".timer") ? "On" : "Running"
    }

    private func systemRows(_ pi: Status.Pi) -> [Row] {
        var rows: [Row] = []
        if let model = pi.model { rows.append(Row(title: "Model", value: model)) }
        if let total = pi.memoryTotalGb { rows.append(Row(title: "Memory", value: memorySize(total))) }
        if let os = pi.os { rows.append(Row(title: "System", value: os)) }
        if let kernel = pi.kernel { rows.append(Row(title: "Kernel", value: kernel)) }
        if let arch = pi.arch { rows.append(Row(title: "Architecture", value: arch == "aarch64" ? "64-bit Arm" : arch)) }
        return rows
    }
}

/// The Pi's own warnings, said once where it is shown: a service stopped, the firmware slowing it down, the backup
/// drive gone or failing, Time Machine not finishing a backup for over a day. Power too low has its own line.
func piProblems(_ pi: Status.Pi, _ drive: Status.PiDrive?) -> [Problem] {
    var found: [Problem] = []
    let subject = "Raspberry Pi"
    for service in pi.services ?? [] where !service.active {
        found.append(Problem(subject: subject, detail: "\(serviceName(service.unit)) stopped", level: .bad))
    }
    if pi.slowedNow {
        found.append(Problem(subject: subject, detail: pi.throttledNow == true || pi.softTempLimitNow == true ? "slowed down by heat" : "clock capped", level: .warn))
    }
    if let drive, drive.fresh {
        if drive.mounted == false {
            found.append(Problem(subject: subject, detail: "backup drive not mounted", level: .bad))
        } else if let health = drive.health, health != "PASSED" {
            found.append(Problem(subject: subject, detail: "backup drive failing", level: .bad))
        }
    }
    if let last = drive?.backups?.last, Date().timeIntervalSince(last) > 26 * 3600 {
        found.append(Problem(subject: subject, detail: "last backup \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))", level: .warn))
    }
    return found
}

/// The backup drive's health as one row: Good, Failing in red when SMART does not pass, or the count of media errors
/// in orange, then its temperature, orange from 80 °C.
func piDriveHealth(_ drive: Status.PiDrive) -> Row {
    let temperature = drive.tempC.map { " · \($0) °C" } ?? ""
    if let health = drive.health, health != "PASSED" { return Row(title: "Drive health", value: "Failing" + temperature, level: .bad) }
    if let errors = drive.mediaErrors, errors > 0 { return Row(title: "Drive health", value: "\(errors) media errors" + temperature, level: .warn) }
    return Row(title: "Drive health", value: (drive.health == nil ? "not read" : "Good") + temperature,
               level: (drive.tempC ?? 0) >= 80 ? .warn : nil)
}

/// What each of the Pi's services is for, by its systemd unit.
func serviceName(_ unit: String) -> String {
    switch unit {
    case "smbd": "Time Machine share"
    case "avahi-daemon": "Bonjour"
    case "tailscaled": "Tailscale"
    case "fleet-watch": "Fleet watcher"
    case "tm-disk-monitor.timer": "Backup drive log"
    case "pi-power-watch.timer": "Power alerts"
    default: unit.hasSuffix(".timer") ? String(unit.dropLast(6)) : unit
    }
}

private func ghz(_ mhz: Double) -> String { String(format: "%.1f GHz", mhz / 1000) }

private func megabytes(_ gb: Double) -> String { gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", gb * 1000) }

/// The memory the Pi was sold with, from what Linux counts (a little under it): 8 GB for 8.2 counted.
private func memorySize(_ counted: Double) -> String {
    let size = [1, 2, 4, 8, 16].first { Double($0) * 1.1 >= counted } ?? Int(counted.rounded())
    return "\(size) GB"
}

extension Status.Pi {
    /// Whether the firmware's flags were read: without them nothing is said about throttling.
    var throttleKnown: Bool { throttledNow != nil }
    /// The firmware slowing the Pi down now: throttled, its clock capped or at its soft temperature limit.
    var slowedNow: Bool { throttledNow == true || freqCappedNow == true || softTempLimitNow == true }
    /// The CPU's busy share over the last minute; from a watcher before 2026-12-08, the load over its cores.
    var cpuShare: Double? {
        if let cpuPct { return cpuPct }
        guard let load, let cores, cores > 0 else { return nil }
        return min(load / Double(cores), 1) * 100
    }
    /// "Pi 4 Model B" from "Raspberry Pi 4 Model B Rev 1.4".
    var shortModel: String? {
        guard let model, model.hasPrefix("Raspberry ") else { return nil }
        let name = model.dropFirst("Raspberry ".count)
        return String(name.range(of: " Rev ").map { name[..<$0.lowerBound] } ?? name)
    }
    /// The operating system without its code name: "Raspberry Pi OS 12".
    var osName: String? { os.map { name in String(name.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces) } }
}

extension Status.PiDrive {
    /// Whether its sample is recent enough to stand for now: one is taken every 5 minutes.
    var fresh: Bool { at.map { Date().timeIntervalSince($0) < 15 * 60 } ?? false }
}
