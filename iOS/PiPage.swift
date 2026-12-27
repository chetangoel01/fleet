// The Raspberry Pi beside m1-server, which watches the Macs and holds m1-server's Time Machine drive: its card on the
// first screen and its page. Everything here comes from fleet-watch's /status (pi/fleet-watch.py). A watcher from
// before 2026-12-08 gives fewer readings, and the rows it does not give are left out. Its warnings and rows are in
// Shared/PiStatus.swift, which the Mac app shows too.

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
/// while it does not, its last answer stays, faded, under "Not answering" and when it last did, in red as for an always-on
/// Mac. Its own warnings, in their colour, under its power, as on a Mac's card.
struct PiCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        if let pi = store.pi {
            let off = !store.piAnswering
            let drive = store.piDrive
            let hot = (pi.tempC ?? 0) >= 80 || pi.slowedNow
            let problems = off ? [] : piProblems(pi, drive, push: store.piPush)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    PiPicture(width: 124, off: off)
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Raspberry Pi").font(.title3.weight(.semibold)).foregroundStyle(off ? .secondary : .primary).lineLimit(1)
                            if off {
                                Text(piSilence(store)).font(.footnote).foregroundStyle(store.cutOff ? Color.secondary : Color.red).lineLimit(2)
                            } else {
                                if pi.underVoltageNow == true {
                                    Label("Power too low", systemImage: "bolt.trianglebadge.exclamationmark").font(.footnote).foregroundStyle(.red)
                                } else if pi.underVoltageNow == false {
                                    // How many times power dipped since start-up; "Power good" from a watcher before 2026-12-09.
                                    let power = pi.dips.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Power good"
                                    Label(pi.shortModel.map { "\($0) · \(power)" } ?? power, systemImage: "bolt")
                                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                                ForEach(keyed(problems) { $0.whole }) { ProblemLabel(problem: $0.item) }
                            }
                        }
                        HStack(alignment: .top, spacing: 0) {
                            if let cpu = pi.cpuShare {
                                Reading(value: "\(Int(cpu.rounded()))%", title: hot ? "CPU \(Int((pi.tempC ?? 0).rounded()))°" : "CPU", hot: hot)
                            }
                            if let memory = pi.memoryUsedPct { Reading(value: "\(Int(memory.rounded()))%", title: "Memory") }
                            if let free = pi.sdFreeGb { Reading(value: freeSpace(free), title: "Free") }
                        }
                        .opacity(off ? 0.45 : 1)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Divider().padding(.bottom, 4)
                    if let temperature = pi.tempC {
                        // The day's peak, or how long the firmware slowed the Pi down; words from a watcher before 2026-12-09.
                        let state = pi.slowedNow ? " · slowed down" : pi.tempMaxCDay.map { " · peak \(Int($0.rounded())) °C \(pi.day)" }
                            ?? (pi.throttleKnown ? " · not throttled" : "")
                        Fact(symbol: "thermometer.medium", text: "\(Int(temperature.rounded())) °C" + state, label: "Temperature")
                    }
                    if let row = piDriveRow(drive) { Fact(symbol: "externaldrive", text: "Backup drive · \(row.value)", label: "Backup drive") }
                    // Not when the warning above says it: "Last backup 14 days ago" and "Backed up 14 days ago" were on one
                    // card (2026-12-23).
                    if let backup = backupFact(drive), !problems.contains(where: { $0.kind == .backup }) {
                        Fact(symbol: "clock.arrow.circlepath", text: backup, label: "Time Machine")
                    }
                    let up = pi.uptimeS.map { "Up \(span($0))" }
                    let services = pi.services.flatMap { all -> String? in
                        guard !all.isEmpty else { return nil }
                        let running = all.filter(\.active).count
                        return running == all.count ? "\(all.count) services running" : "\(running) of \(all.count) services running"
                    }
                    // Not while it does not answer: its uptime and each service running are claims about now, which its page
                    // drops too (the silent card still read "Up 34 days · 6 services running", 2026-12-24).
                    if !off, up != nil || services != nil {
                        Fact(symbol: "clock", text: [up, services].compactMap { $0 }.joined(separator: " · "), label: "Uptime")
                    }
                }
                .padding(.leading, 4)
                .opacity(off ? 0.45 : 1)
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
        return "Backed up \(ago(last))"
    }
}

/// Why the Pi shows its last answer and not a new one: "Not answering · last heard 1:06 PM" (with its day from another
/// day), or "Out of reach" while nothing answers this iPhone at all.
func piSilence(_ store: Store) -> String {
    if store.cutOff { return "Out of reach" }
    guard let heard = store.piHeard else { return "Not answering" }
    return "Not answering · last heard " + heard.formatted(date: Calendar.current.isDateInToday(heard) ? .omitted : .abbreviated, time: .shortened)
}

/// The Pi's card until its watcher first answers, as a Mac's card is until its first answer: its picture and name over
/// grey bars in the shape of its readings, or, once the watcher has not answered, "Not answering" with the picture
/// greyed. Without it the first screen opened with a card for each Mac and none for the Pi, which arrived a moment
/// later ("3 ghost rows not 4", Chetan, 2026-12-10).
struct PiPlaceholder: View {
    @Environment(Store.self) private var store

    var body: some View {
        let off = !store.piAnswering
        HStack(spacing: 14) {
            PiPicture(width: 124, off: off)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Raspberry Pi").font(.title3.weight(.semibold)).foregroundStyle(off ? .secondary : .primary).lineLimit(1)
                    if off {
                        Text(store.cutOff ? "Out of reach" : "Not answering").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Label("Pi 4 · Power good", systemImage: "bolt").font(.footnote).redacted(reason: .placeholder)
                    }
                }
                if !off {
                    HStack(spacing: 0) {
                        Reading(value: "00%", title: "CPU")
                        Reading(value: "00%", title: "Memory")
                        Reading(value: "000 GB", title: "Free")
                    }
                    .redacted(reason: .placeholder)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .animation(.easeOut(duration: 0.25), value: off)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
        .accessibilityElement(children: .combine)
    }
}

/// The Pi's page, laid out like a Mac's: its picture over its model, operating system and uptime, and its warnings;
/// then its readings as rows, its storage, Time Machine on its drive, the network, its services and what it runs.
/// Terminal and Files reach it under its picture, as they do a Mac.
struct PiPage: View {
    static let id = "fleet-watch on the Raspberry Pi"     // its place among the Macs' names in navigation
    @Environment(Store.self) private var store
    @State private var remote = RemoteRoute()

    private var host: RemoteHost? {
        store.piAddress.map { RemoteHost(address: $0, name: "Raspberry Pi", isMac: false) }
    }

    var body: some View {
        ScrollView {
            if let pi = store.pi {
                let drive = store.piDrive
                let silent = !store.piAnswering
                VStack(alignment: .leading, spacing: 24) {
                    VStack(spacing: 3) {
                        PiPicture(width: 230, off: silent)
                        Text(pi.shortModel.map { "Raspberry \($0)" } ?? "Raspberry Pi").font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        // Its uptime only while it answers: an old one read as now.
                        Text([pi.osName, silent ? nil : pi.uptimeS.map { "up \(span($0))" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        // Above its last answer, in red as for an always-on Mac: "Not answering" in grey in the line under its
                        // name read as a detail, over readings that looked current (2026-12-23).
                        if silent {
                            Text(piSilence(store)).font(.subheadline.weight(.medium)).foregroundStyle(store.cutOff ? Color.secondary : Color.red)
                                .multilineTextAlignment(.center).padding(.top, 6)
                        }
                        // Power too low first, as on the card, where it has its own line; here each with why, where known.
                        // While it does not answer, those of its last answer, faded with it.
                        let problems = piProblems(pi, drive, power: true, push: store.piPush, now: silent ? store.piHeard ?? Date() : Date())
                        if !problems.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(keyed(problems) { $0.whole }) { ProblemLabel(problem: $0.item, noted: true) }
                            }
                            .padding(.top, 10)
                            .opacity(silent ? 0.45 : 1)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    if let host { RemoteActions(host: host, route: remote) }

                    Group {
                        Panel { ForEach(Array(piReadings(pi).enumerated()), id: \.offset) { Line($1) } }

                        Panel(title: "Storage") {
                            if let free = pi.sdFreeGb, let total = pi.sdTotalGb {
                                DriveLine(disk: Status.Disk(name: "SD card", freeGb: free, totalGb: total), low: free / max(total, 1) < 0.1)
                            }
                            if let drive { driveLines(drive) }
                        }

                        if let drive, drive.backups != nil || drive.fresh {
                            Panel(title: "Time Machine", value: drive.mac) {
                                ForEach(Array(piBackupRows(drive).enumerated()), id: \.offset) { Line($1) }
                            }
                        }

                        if pi.tailscaleRunning != nil || pi.ethernetMbps != nil {
                            Panel(title: "Network") {
                                // Not while it does not answer: Connected is a claim about now.
                                if !silent, let running = pi.tailscaleRunning {
                                    Line(title: "Tailscale", value: running ? "Connected" : "Off", level: running ? nil : .bad)
                                }
                                if let address = pi.tailscaleIp {
                                    Line(title: "Address", value: address)
                                        .contextMenu { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = address } }
                                }
                                if let speed = pi.ethernetMbps {
                                    Line(title: "Ethernet", value: ethernet(speed))
                                }
                                if let name = pi.hostname { Line(title: "Name", value: name) }
                            }
                        }

                        // Not while it does not answer: each Running is a claim about now.
                        if !silent, let services = pi.services, !services.isEmpty {
                            Panel(title: "Services") {
                                ForEach(services, id: \.unit) { service in
                                    // The watcher's row coloured by its alerts, as on the Mac; their reasons are in the warnings above.
                                    let row = piServiceRow(service, drive, push: store.piPush)
                                    Line(title: row.title, value: row.value, level: row.level, note: service.unit)
                                }
                            }
                        }

                        let system = piSystemRows(pi)
                        if !system.isEmpty {
                            Panel(title: "System") { ForEach(Array(system.enumerated()), id: \.offset) { Line($1) } }
                        }
                    }
                    // Its last answer, faded while it does not answer, as a Mac's is.
                    .opacity(silent ? 0.45 : 1)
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
        .remoteRoutes(remote, host: host)
    }

    /// The backup drive as a bar, then its health, wear and the last day's heat and writing.
    @ViewBuilder private func driveLines(_ drive: Status.PiDrive) -> some View {
        if drive.fresh {
            if drive.mounted == true, let free = drive.freeGb, let total = drive.totalGb {
                DriveLine(disk: Status.Disk(name: "Backup drive", freeGb: free, totalGb: total), low: false)
                ForEach(Array(piDriveRows(drive).enumerated()), id: \.offset) { Line($1) }
            } else {
                Line(title: "Backup drive", value: "Not mounted", level: .bad)
            }
        } else {
            Line(unread("Backup drive", nil))
        }
    }
}
