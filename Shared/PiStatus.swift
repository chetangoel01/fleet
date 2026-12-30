// The Raspberry Pi beside m1-server, as both apps show it: its own warnings and the rows of its readings, from what
// fleet-watch (pi/fleet-watch.py) answers on /status. Foundation, and CryptoKit for the sign-up's proof: both on the
// iPhone too, so the iPhone target builds it. A watcher from before 2026-12-08 gives fewer readings, and the rows it
// does not give are left out.

import CryptoKit
import Foundation

/// What fleet-watch's /status carries: the Pi itself, the Time Machine drive plugged into it, and what it holds for
/// the iPhone's notifications. A watcher answers with `"watcher": "fleet-watch"` beside these.
struct Watched: Decodable {
    var pi: Status.Pi?
    var drive: Status.PiDrive?
    var push: Status.Push?
}

/// A watcher's answer, or why there was none.
enum WatcherAnswer {
    case answered(Watched)
    case failed(String)
}

/// Asks a watcher for its status. A file URL reads a saved answer, as `--status` does for a Mac.
func fetchWatcher(_ url: URL) async -> WatcherAnswer {
    var request = URLRequest(url: url)
    request.timeoutInterval = 6
    do {
        let (data, _) = try await helperSession(for: url).data(for: request)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let answer = try decoder.decode(Watched.self, from: data)
        return answer.pi == nil ? .failed("unexpected answer: no Pi in it") : .answered(answer)
    } catch let error as DecodingError {
        return .failed("unexpected answer: \(error)")
    } catch {
        return .failed(error.localizedDescription)
    }
}

/// The iPhone's sign-up with the watcher (`/push/register`, in pi/fleet-watch.py): its token for notifications, its topic
/// and team, and the Macs to watch, as "name@address". It carries X-Fleet, which no web page can send and without which the
/// watcher of 2026-12-23 on refuses it, and with Fleet's key X-Fleet-Proof, which that watcher asks for once the key is on
/// the Pi too: the hex HMAC-SHA256, under the key, of "fleet-watch sign-up", a newline and the query as sent, so the key
/// itself never crosses the network (`proof` in the watcher).
func signUpRequest(to watcher: URL, token: String, topic: String, team: String, watch: [String], key: String?) -> URLRequest? {
    var parts = URLComponents()
    parts.path = "push/register"
    parts.queryItems = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "topic", value: topic),
                        URLQueryItem(name: "team", value: team)] + watch.map { URLQueryItem(name: "watch", value: $0) }
    guard let url = parts.string.flatMap({ URL(string: $0, relativeTo: watcher) })?.absoluteURL else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 6)
    request.httpMethod = "POST"
    request.setValue("1", forHTTPHeaderField: "X-Fleet")
    if let key {
        let signed = Data("fleet-watch sign-up\n\(url.query(percentEncoded: true) ?? "")".utf8)
        let proof = HMAC<SHA256>.authenticationCode(for: signed, using: SymmetricKey(data: Data(key.utf8)))
        request.setValue(proof.map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "X-Fleet-Proof")
    }
    return request
}

/// The Pi's own warnings, said once where it is shown: a service stopped, its notifications not going out (with `push`,
/// what it holds for them), the firmware slowing it down, the backup drive gone or failing, Time Machine not finishing a
/// backup for over a day. Power too low has its own line on the iPhone's card; `power` puts it first among these, for the
/// Mac's menu and pages.
func piProblems(_ pi: Status.Pi, _ drive: Status.PiDrive?, power: Bool = false, push: Status.Push? = nil, now: Date = Date()) -> [Problem] {
    var found: [Problem] = []
    let subject = "Raspberry Pi"
    if power, pi.underVoltageNow == true {
        found.append(Problem(subject: subject, detail: "power too low", level: .bad, key: "power"))
    }
    for service in pi.services ?? [] where !service.active {
        found.append(Problem(subject: subject, detail: "\(serviceName(service.unit)) stopped", level: .bad, key: "service:\(service.unit)"))
    }
    found += alertProblems(push, now: now)
    if let slowdown = pi.slowdown {
        found.append(Problem(subject: subject, detail: slowdown, level: .warn, key: "slowdown"))
    }
    if let drive, drive.fresh {
        if drive.mounted == false {
            // "drive", short enough for the menu: "backup drive not mounted" was cut there (2026-12-23).
            found.append(Problem(subject: subject, detail: "drive not mounted", level: .bad, key: "drive"))
        } else if let health = drive.health, health != "PASSED" {
            found.append(Problem(subject: subject, detail: "backup drive failing", level: .bad, key: "drive health"))
        }
    }
    // As a Mac's own late backup says it ("last backup 14 days ago" was cut in the menu, where m1-server's read "backup 8
    // days old", 2026-12-23), and as of `now`, which for a Pi that stopped answering is when it last did.
    if let last = drive?.backups?.last, now.timeIntervalSince(last) > 26 * 3600 {
        found.append(Problem(subject: subject, detail: "backup \(span(now.timeIntervalSince(last))) old", level: .warn, kind: .backup, key: "backup"))
    }
    return found
}

/// Whether the Pi's notifications can go out, from what its watcher of 2026-12-23 on says: its rounds stopped (none for 5
/// minutes, where it runs one a minute: a round that hangs holds up every later one, and the Pi's card looked healthy),
/// the last round failed, a notification did not go out and none has since, or Macs it does not ask because they signed
/// up by an address off the tailnet. Short enough for the menu, with the rest in the note. An older watcher says none of it.
func alertProblems(_ push: Status.Push?, now: Date = Date()) -> [Problem] {
    guard let push else { return [] }
    var found: [Problem] = []
    let subject = "Raspberry Pi"
    let stalled = stalledSince(push, now: now)
    if let last = stalled {
        found.append(Problem(subject: subject, detail: "alerts stalled", level: .bad,
                             note: "The watcher's last round ended \(ago(last, now: now)), and it runs one a minute: no Mac is being watched.", key: "alerts stalled"))
    } else if let error = push.roundError {
        found.append(Problem(subject: subject, detail: "alert round failed", level: .warn, note: error, key: "alert round"))
    }
    if let since = push.failingSince {
        found.append(Problem(subject: subject, detail: "alerts failing", level: .bad,
                             note: "No notification has gone out since \(dayOrTime(since))" + (push.failure.map { ": \($0)" } ?? "."), key: "alerts failing"))
    }
    // Stalled, it watches no Mac at all, which that warning says: not these few again (2026-12-23).
    let unwatched = (push.notOnTailnet ?? []).map { entry in String(entry.prefix { $0 != "@" }) }
    if stalled == nil, !unwatched.isEmpty {
        // The count first, short enough for the menu: "not watching 2 Macs" was cut there (2026-12-23).
        found.append(Problem(subject: subject, detail: "\(unwatched.count) Mac\(unwatched.count == 1 ? "" : "s") not watched", level: .warn,
                             more: unwatched.joined(separator: ", "),
                             note: "Signed up by an address that is not on the tailnet, which the Pi does not ask.", key: "unwatched"))
    }
    return found
}

/// When the watcher's alert rounds stopped, if they have: its last round ended over 5 minutes ago, where it runs one a
/// minute.
func stalledSince(_ push: Status.Push, now: Date = Date()) -> Date? {
    push.lastRound.flatMap { now.timeIntervalSince($0) > 5 * 60 ? $0 : nil }
}

/// The backup drive's health as one row, in SMART's terms: "SMART passed · 0 media errors · 33 °C", SMART failed in
/// red, or the count of media errors in orange; its temperature orange from 80 °C.
func piDriveHealth(_ drive: Status.PiDrive) -> Row {
    let temperature = drive.tempC.map { " · \($0) °C" } ?? ""
    let errors = drive.mediaErrors.map { " · \($0) media error\($0 == 1 ? "" : "s")" } ?? ""
    if let health = drive.health, health != "PASSED" { return Row(title: "Drive health", value: "SMART failed" + errors + temperature, level: .bad) }
    if let count = drive.mediaErrors, count > 0 { return Row(title: "Drive health", value: "SMART passed" + errors + temperature, level: .warn) }
    return Row(title: "Drive health", value: (drive.health == nil ? "not read" : "SMART passed" + errors) + temperature,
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

/// What a service is doing: the watcher what is wrong with its alerts (its rounds stopped, its notifications not going
/// out, its last round failed), else the Macs it asks, leaving out those it does not, signed up by an address off the
/// tailnet; the drive log when it last wrote, a timer when it last fired, any other service how long it has run
/// ("Running 3 weeks"); a stopped one since when.
func piServiceValue(_ service: Status.Pi.Service, _ drive: Status.PiDrive?, push: Status.Push?, now: Date = Date()) -> String {
    guard service.active else { return (service.state == "failed" ? "Failed" : "Stopped") + (service.since.map { " " + ago($0, now: now) } ?? "") }
    if service.unit == "fleet-watch", let push {
        if let last = stalledSince(push, now: now) { return "Stalled since " + dayOrTime(last) }
        if let since = push.failingSince { return "Alerts failing since " + dayOrTime(since) }
        if push.roundError != nil { return "Last round failed" }
        let skipped = Set(push.notOnTailnet ?? [])
        let asked = push.watching.filter { !skipped.contains($0) }
        if !asked.isEmpty { return "Watching " + asked.map { entry in String(entry.prefix { $0 != "@" }) }.joined(separator: ", ") }
        if !push.watching.isEmpty { return "Watching no Macs" }
    }
    if service.unit == "tm-disk-monitor.timer", let at = drive?.at { return "Wrote " + ago(at, now: now) }
    if service.unit.hasSuffix(".timer") { return service.last.map { "Ran " + ago($0, now: now) } ?? "On" }
    return service.since.map { "Running " + span(now.timeIntervalSince($0)) } ?? "Running"
}

/// A service's row, as the Mac's menu and window show it: what it is doing, red when it has stopped. The watcher's takes
/// its colour and its tooltip from its alerts' warnings as well (`alertProblems`), so it does not read fine beside them:
/// until 2026-12-23 it named every Mac it had, with a green dot, while its alerts were stalled.
func piServiceRow(_ service: Status.Pi.Service, _ drive: Status.PiDrive?, push: Status.Push?, now: Date = Date()) -> Row {
    var row = Row(title: serviceName(service.unit), value: piServiceValue(service, drive, push: push, now: now),
                  level: service.active ? nil : .bad, dot: service.active ? .ok : .bad, note: service.unit)
    let problems = service.active && service.unit == "fleet-watch" ? alertProblems(push, now: now) : []
    if !problems.isEmpty {
        let level: Level = problems.contains { $0.level == .bad } ? .bad : .warn
        row.level = level
        row.dot = level
        row.note = ([service.unit] + problems.map { problem -> String in
            let whole = problem.whole.prefix(1).uppercased() + problem.whole.dropFirst()
            return problem.note.map { whole + ". " + $0 } ?? whole
        }).joined(separator: "\n")
    }
    return row
}

/// The colour of a list of rows taken together, as their summary's: red where any is, else orange where any is.
func worstLevel(_ rows: [Row]) -> Level? {
    rows.contains { $0.level == .bad } ? .bad : rows.contains { $0.level == .warn } ? .warn : nil
}

/// "12 min", "1 h 5 min": a stretch of the last day.
func piMinutes(_ seconds: Double) -> String {
    let minutes = Int((seconds / 60).rounded())
    return minutes < 60 ? "\(minutes) min" : minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
}

/// "2:14 PM" today, else the day: "Dec 2", or "Dec 2, 2025" in another year.
func dayOrTime(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : calendarDay(date)
}

/// "Dec 2", with the year where it is not this one ("Dec 2, 2025"), so an old date does not pass for a recent one.
func calendarDay(_ date: Date, now: Date = Date()) -> String {
    Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
        ? date.formatted(.dateTime.month(.abbreviated).day()) : date.formatted(.dateTime.month(.abbreviated).day().year())
}

/// The Pi's memory and swap, which its watcher counts in GB of a billion bytes: "512 MB" under 1 GB, "2.1 GB" from there.
/// (Through `megabytes`, which counts a GB as 1,024 MB as macOS does, swap read about 2% low.)
func piGigabytes(_ gb: Double) -> String {
    gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", gb * 1000)
}

/// The memory the Pi was sold with, from what Linux counts (a little under it): 8 GB for 8.2 counted.
func memorySize(_ counted: Double) -> String {
    let size = [1, 2, 4, 8, 16].first { Double($0) * 1.1 >= counted } ?? Int(counted.rounded())
    return "\(size) GB"
}

/// Temperature, power, throttling, CPU, its clock and load, memory and swap.
func piReadings(_ pi: Status.Pi) -> [Row] {
    var rows: [Row] = []
    if let temperature = pi.tempC {
        let peak = pi.tempMaxCDay.map { " · peak \(Int($0.rounded())) °C \(pi.day)" } ?? ""
        rows.append(Row(title: "Temperature", value: "\(Int(temperature.rounded())) °C" + peak, level: temperature >= 80 ? .warn : nil))
    }
    if let now = pi.underVoltageNow {
        // How many times the kernel saw power dip since start-up, and when last; from an older watcher, only whether.
        let value = pi.dipsWithLast.map { now ? "Too low · \($0)" : $0 }
            ?? (now ? "Too low" : pi.underVoltageSinceStart == true ? "Good · dipped since start-up" : "Good")
        rows.append(Row(title: "Power", value: value, level: now ? .bad : nil))
    }
    if let throttling = pi.throttling { rows.append(throttling) }
    if let cpu = pi.cpuShare {
        rows.append(Row(title: "CPU", value: "\(Int(cpu.rounded()))%" + (pi.cores.map { " of \($0) cores" } ?? "")))
    }
    if let now = pi.cpuMhz, let top = pi.cpuMaxMhz {
        rows.append(Row(title: "Clock", value: String(format: "%.1f of %.1f GHz", now / 1000, top / 1000)))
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
        rows.append(Row(title: "Swap", value: "\(piGigabytes(used)) of \(piGigabytes(total))"))
    }
    return rows
}

/// The Time Machine drive on the Pi as one row: its free space and temperature, or why that is not known.
func piDriveRow(_ drive: Status.PiDrive?) -> Row? {
    guard let drive else { return nil }
    if drive.fresh, drive.mounted == true, let free = drive.freeGb {
        return Row(title: "Backup drive", value: "\(freeSpace(free)) free" + (drive.tempC.map { " · \($0) °C" } ?? ""))
    }
    return drive.mounted == false ? Row(title: "Backup drive", value: "Not mounted", level: .bad) : unread("Backup drive", nil)
}

/// The backup drive's health, wear, the last day's heat and writing, and USB errors while there are any. Nothing for
/// a drive whose sample is old or that is not mounted: `piDriveRow` says which.
func piDriveRows(_ drive: Status.PiDrive) -> [Row] {
    guard drive.fresh, drive.mounted == true else { return [] }
    var rows = [piDriveHealth(drive)]
    if let wear = drive.wearPct {
        rows.append(Row(title: "Wear", value: "\(wear)% of its rated life", level: wear >= 80 ? .warn : nil))
    }
    // SMART's count of times the drive lost power without being told first, over its life: the enclosure unplugged or
    // the Pi's power cut.
    if let cuts = drive.unsafeShutdowns { rows.append(Row(title: "Unsafe shutdowns", value: "\(cuts) over its life")) }
    if let hottest = drive.hottestCDay {
        rows.append(Row(title: "Hottest in 24 hours", value: "\(hottest) °C", level: hottest >= 80 ? .warn : nil))
    }
    if let written = drive.writtenGbDay { rows.append(Row(title: "Written in 24 hours", value: gigabytes(written))) }
    if let errors = drive.usbErrors, errors > 0 {
        rows.append(Row(title: "USB errors", value: "\(errors) in 5 minutes", level: .warn))
    }
    return rows
}

/// The last backup Time Machine finished on the drive, how many it keeps there, what it is doing and the space it has
/// used of what the share lets it fill.
func piBackupRows(_ drive: Status.PiDrive, now: Date = Date()) -> [Row] {
    var rows: [Row] = []
    if let backups = drive.backups {
        if let last = backups.last {
            rows.append(Row(title: "Last backup", value: ago(last, now: now),
                            level: now.timeIntervalSince(last) > 26 * 3600 ? .warn : nil))
        } else {
            rows.append(Row(title: "Last backup", value: "None yet"))
        }
        if backups.count > 0, let first = backups.first {
            rows.append(Row(title: "Backups kept", value: "\(backups.count) since \(calendarDay(first, now: now))"))
        }
    }
    if drive.fresh, let connected = drive.macConnected {
        rows.append(Row(title: "Now", value: !connected ? "Not connected" + (drive.macDisconnected.map { " since \(dayOrTime($0))" } ?? "")
                        : drive.writing.map { "Backing up · \(Int($0.rounded())) MB/s" } ?? drive.writeMbs.map { String(format: "Connected · %.1f MB/s", $0) } ?? "Connected"))
    }
    if let used = drive.usedGb, let cap = drive.capGb {
        rows.append(Row(title: "Space used", value: "\(gigabytes(used)) of \(gigabytes(cap)) allowed"))
    }
    return rows
}

/// What the Pi is and runs.
func piSystemRows(_ pi: Status.Pi) -> [Row] {
    var rows: [Row] = []
    if let model = pi.model { rows.append(Row(title: "Model", value: model)) }
    if let total = pi.memoryTotalGb { rows.append(Row(title: "Memory", value: memorySize(total))) }
    if let os = pi.os { rows.append(Row(title: "OS", value: os)) }
    if let kernel = pi.kernel { rows.append(Row(title: "Kernel", value: kernel)) }
    if let arch = pi.arch { rows.append(Row(title: "Architecture", value: arch == "aarch64" ? "64-bit Arm" : arch)) }
    return rows
}

/// The Pi's wired link as words: "1 Gb/s", "100 Mb/s" or "Unplugged".
func ethernet(_ mbps: Int) -> String {
    mbps == 0 ? "Unplugged" : mbps >= 1000 ? "\(mbps / 1000) Gb/s" : "\(mbps) Mb/s"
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
    /// Hot enough to say: 80 °C, where the Pi 4 starts to slow itself, or the firmware slowing it now.
    var hot: Bool { (tempC ?? 0) >= 80 || slowedNow }
    /// Why the firmware slows the Pi down now, in a few words, or nil while it does not. The throttled flag is set for
    /// low power as well as heat, so heat is said only at the soft temperature limit or from 80 °C.
    var slowdown: String? {
        guard slowedNow else { return nil }
        let clock = cpuMhz.map { String(format: " to %.1f GHz", $0 / 1000) } ?? ""
        if softTempLimitNow == true || (tempC ?? 0) >= 80 { return "slowed down by heat at \(Int((tempC ?? 0).rounded())) °C" }
        if underVoltageNow == true { return "slowed down by low power" + clock }
        return throttledNow == true ? "slowed down" + clock : "clock capped" + clock
    }
    /// Whether the firmware slows the Pi down now, or for how long in the last day, with how long its power was too
    /// low; from an older watcher, whether it did since it started. Nil when its flags were not read.
    var throttling: Row? {
        guard throttleKnown else { return nil }
        let low = (underVoltageSDay ?? 0) >= 30 ? " · power low \(piMinutes(underVoltageSDay!))" : ""
        if let slowdown {
            let time = slowedSDay.map { " · \(piMinutes($0)) \(day)" } ?? ""
            return Row(title: "Throttling", value: slowdown.prefix(1).uppercased() + slowdown.dropFirst() + time + low, level: .warn)
        }
        if let slowed = slowedSDay {
            return Row(title: "Throttling", value: "\(piMinutes(slowed)) slowed \(day)" + low)
        }
        let since = throttledSinceStart == true || freqCappedSinceStart == true || softTempLimitSinceStart == true
        return Row(title: "Throttling", value: since ? "Not now · slowed earlier" : "None since start-up")
    }
    /// What a day's figure covers: "in 24 h", or after the watcher restarted, since when it has watched ("since 1:15 AM"),
    /// by the watcher's own clock where it says (an answer read two minutes later said 2:35 for 2:33, 2026-12-09).
    var day: String {
        guard let watched = watchedS, watched < 86000 else { return "in 24 h" }
        return "since " + dayOrTime(watchedFrom ?? Date().addingTimeInterval(-watched))
    }
    /// "0 power dips", from the kernel's log; nil from a watcher before 2026-12-09.
    var dips: String? { underVoltageEvents.map { "\($0) power dip\($0 == 1 ? "" : "s")" } }
    /// How far back the kernel's log counts dips: "since start-up", or "since Dec 5" where the log (kept in memory on
    /// the Pi) has dropped its oldest lines.
    var dipsSince: String {
        guard let from = underVoltageCountedFrom, let up = uptimeS, from.timeIntervalSince(Date().addingTimeInterval(-up)) > 600 else { return "since start-up" }
        return "since " + dayOrTime(from)
    }
    /// "0 dips since start-up", or "3 dips since Dec 5, last 2:14 PM".
    var dipsWithLast: String? {
        underVoltageEvents.map { count in
            "\(count) dip\(count == 1 ? "" : "s") \(dipsSince)" + (count > 0 ? underVoltageLast.map { ", last \(dayOrTime($0))" } ?? "" : "")
        }
    }
}

extension Status.PiDrive {
    /// Whether its sample is recent enough to stand for now: one is taken every 5 minutes.
    var fresh: Bool { at.map { Date().timeIntervalSince($0) < 15 * 60 } ?? false }
    /// The speed Time Machine writes at now, in MB/s, while the last sample shows the Mac connected and writing.
    var writing: Double? { fresh && macConnected == true ? writeMbs.flatMap { $0 >= 1 ? $0 : nil } : nil }
}
