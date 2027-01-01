// What Fleet's apps share: the status a helper sends, the warnings it raises and the readings
// both the Mac app and the iPhone app show. Foundation and CryptoKit only, so the iPhone target builds it too.

import CryptoKit
import Foundation

// MARK: - What the helper sends

struct Status: Decodable {
    var host: String
    var build: String?              // the helper's version
    var key: String?                // a mark of the key its commands need, from 0.3.4; nil while that Mac has none
    var locked: Bool?               // its screen is locked, from 0.3.7
    var wakes: [String]?            // the Macs it can send the wake packet to, by name, from 0.3.7
    var restartStoppedBy: String?   // the app that would not quit for a restart, while the Mac waits on it; helpers after 0.4.1
    var restartOff: Bool?           // Restart turned off on that Mac for the iPhones, in its Fleet menu; helpers after 0.4.9
    var uptimeS: Double?
    var disks: Disks
    var memory: Memory
    var files: Files
    var power: Power
    var containers: Containers
    var jobs: Jobs
    var busiest: Busiest
    var awake: Awake
    var thermal: Thermal
    var timeMachine: TimeMachine
    var brew: Brew
    var schedules: Schedules?       // these are newer than the rest; a helper without them still decodes
    var hardware: Hardware?
    var cpu: CPU?
    var network: Network?
    var tailnet: Tailnet?
    var cooling: Cooling?
    var syncthing: Syncthing?
    var history: History?
    var remoteLogin: RemoteLogin?   // for setting up Terminal and Files, from 0.4.9
    /// What a Mac's helper brings up on its screen when asked, "sharing" and "tailscale" (`/open/<place>`), from 0.4.14.
    var opens: [String]?
    var time: Date?                 // the helper's clock when it answered
    /// What a helper on another system says it is: "linux" or "windows" (helper/). A Mac's helper says nothing.
    var system: String?
    /// The marks (`keyMark`) of the iPhones pairing let in, and where it answers on the home network: helpers that pair.
    var phones: [String]?
    var lan: Lan?
    /// The commands a helper on another system takes, as "restart" and "containers": a Mac's helper says nothing, and
    /// its version says what it takes.
    var commands: [String]?
    var updates: Updates?           // the packages a Linux machine's package manager would upgrade

    /// Whether it is a Mac, whose helper is fleetd. A machine whose helper is helper/'s says which system it runs.
    var isMac: Bool { system == nil }
    /// Whether a helper on another system takes this command (`commands`).
    func offers(_ command: String) -> Bool { commands?.contains(command) == true }

    /// Drives short of space. Time Machine's are left out: a backup drive fills up by design.
    var lowDisks: [Disk] { (disks.items ?? []).filter { $0.low && timeMachine.destinations?.contains($0.name) != true } }

    struct Disks: Decodable { var state: String; var error: String?; var items: [Disk]? }
    struct Disk: Decodable {
        var name: String; var freeGb: Double; var totalGb: Double
        var path: String? = nil     // where it is mounted: "/" for the startup disk
        /// Worth a warning: under a tenth free, or under 25 GB on a drive where that is also under a fifth. A drive of 125 GB
        /// or more, every Mac's, is low under 25 GB as before; a small one (a VPS's 40 GB, a Pi's SD card) only under its
        /// tenth, since under 25 GB is where it always is (2026-12-29). The tenth stops at 50 GB: m5-macbook's 87 GB free
        /// of 926 GB warned as low, with room for years of updates (2026-12-29).
        var low: Bool { freeGb < min(totalGb * 0.1, 50) || (freeGb < 25 && freeGb < totalGb * 0.2) }
        /// The share of it free, rounded down as the warning's figure is: "3%". Beside a low drive's free space, it says why
        /// one drive is orange and another with as much free is not: 34 GB of m5-macbook's 994 GB is 3%, while 33 GB of
        /// mini's 245 GB is 13% (2026-12-23).
        var freeShare: String { "\(Int((freeGb / max(totalGb, 1) * 100).rounded(.down)))%" }
    }
    /// `freePct` is the kernel's measure of how close the Mac is to running short, not the rest of `usedPct`.
    struct Memory: Decodable { var state: String; var error: String?; var usedPct: Double?; var freePct: Double?; var swapUsedMb: Double? }
    struct Files: Decodable {
        var state: String; var error: String?
        var open: Double?; var limit: Double?; var vnodesFree: Double?; var vnodesLimit: Double?
    }
    struct Power: Decodable {
        var state: String; var error: String?
        var batteryPct: Double?; var charging: Bool?; var onAdapter: Bool?; var wattsIn: Double?; var wattsLoad: Double?
    }
    struct Containers: Decodable { var state: String; var error: String?; var engine: String?; var items: [Container]? }
    struct Container: Decodable { var name: String; var state: String; var status: String; var ports: [Int]?
        var running: Bool { state == "running" }
        /// Done rather than down: it ended with exit code 0, as a setup job does once its work is done (a deploy's database
        /// migration, a bucket made at first start), or as a service does when it is stopped by hand and shuts down cleanly.
        /// Neither is a warning: the VPS's two finished setup jobs and one service stopped by hand were 3 of the 12 warnings
        /// beside the icon (2026-12-29). Grey, with Start still there. A crash ends with another code and still warns.
        var finished: Bool { state == "exited" && status.hasPrefix("Exited (0)") }
        /// Stopped, and not finished: worth a warning.
        var down: Bool { !running && !finished }
    }
    struct Jobs: Decodable { var state: String; var error: String?; var failed: [Job]? }
    /// A background job that last exited badly. `app` is the app it is part of, where its program is inside one (AltTab's
    /// own agent, inside AltTab.app), from a helper of 0.4.8 on.
    struct Job: Decodable { var label: String; var lastExit: Int; var running: Bool; var app: String? }
    struct Busiest: Decodable {
        var state: String; var error: String?; var cpu: CPU?; var memory: Mem?
        struct CPU: Decodable { var name: String; var pct: Double }
        struct Mem: Decodable { var name: String; var mb: Double }
    }
    struct Awake: Decodable {
        var state: String; var error: String?; var heldBy: [Holder]?
        var fleet: Kept?            // nil from a helper that cannot be told to keep its Mac awake
        var sleepAfterMin: Int?     // the Mac's own idle-sleep setting; 0 is never
        var sleepDisabled: Bool?    // set never to sleep, so it refuses Sleep too; from 0.3.5
    }
    struct Kept: Decodable { var on: Bool; var until: Date? }
    /// What an iPhone needs to set up Terminal and Files on the Mac: the account the helper runs as, which an allowed key
    /// signs in to; the Mac's SSH identity, its host keys as "type base64"; the marks (`keyMark`) of the keys the account
    /// lets in; and the mark of the key "Allow this iPhone?" is on the Mac's screen for, while it is.
    struct Lan: Decodable { var port: Int; var fingerprint: String }
    struct RemoteLogin: Decodable, Equatable { var user: String; var hostKeys: [String]?; var allowed: [String]?; var asking: String? }
    struct Holder: Decodable { var process: String }
    struct Thermal: Decodable { var state: String; var error: String?; var cpuC: Double?; var gpuC: Double?; var palmC: Double?; var fansRpm: [Double]? }
    struct TimeMachine: Decodable {
        var state: String; var error: String?; var latest: Date?; var automatic: Bool?; var destinations: [String]?
        var running: Bool?          // backing up now, from 0.3.7
    }
    struct Brew: Decodable { var state: String; var error: String?; var outdated: Int?; var names: [String]? }
    struct Schedules: Decodable { var state: String; var error: String?; var items: [Schedule]? }
    struct Schedule: Decodable { var app: String; var name: String; var schedule: String?; var lastRun: Date?; var nextRun: Date? }
    /// A Mac's model code and case colour; a Linux machine's model in words ("Virtual machine", "Raspberry Pi 4 Model B
    /// Rev 1.5"), its cores and memory, and whether it is a virtual machine. `os` is macOS's version, or a distribution's
    /// own name for itself ("Ubuntu 24.04.1 LTS").
    struct Hardware: Decodable {
        var model: String?; var color: Int?; var os: String?
        var cores: Int?; var memoryGb: Double?; var virtual: Bool?
    }
    /// What a Linux machine's package manager would upgrade, from the lists as the machine last refreshed them: how many,
    /// how many are security fixes, the first names, and whether an update installed already waits for a restart.
    struct Updates: Decodable {
        var state: String; var error: String?
        var count: Int?; var security: Int?; var names: [String]?; var rebootRequired: Bool?; var manager: String?
    }
    struct CPU: Decodable { var state: String; var error: String?; var usagePct: Int?; var coresPct: [Int]? }
    struct Network: Decodable {
        var state: String; var error: String?
        var downBps: Double?; var upBps: Double?; var interface: String?; var kind: String?; var address: String?; var tailscale: String?
        var subnet: String?         // the network it is on, as "10.0.0.0/24"
    }
    /// A point a minute: unix time, CPU %, memory used %, bytes a second down, bytes a second up.
    struct History: Decodable { var points: [[Double]]? }
    /// Cooler's fan control. `curve` and `palmCurve` are points of temperature and fan demand (0 to 1).
    /// `custom` is the curve last applied from the editor, `fanLimits` each fan's slowest and fastest speed, and
    /// `palm` whether the Mac has palm rest sensors for the second curve to follow.
    struct Cooling: Decodable {
        var state: String; var error: String?
        var running: Bool?; var switchable: Bool?; var baselineRpm: Double?; var curve: [[Double]]?; var palmCurve: [[Double]]?; var reason: String?
        var custom: Curves?; var fanLimits: [[Double]]?; var palm: Bool?
        var install: String?        // the installer in that Mac's Fleet.app, when the controller is missing or another version
    }
    struct Curves: Decodable { var baselineRpm: Double; var curve: [[Double]]; var palmCurve: [[Double]] }
    /// `offers` is what a Linux machine does for the tailnet, as its Tailscale settings say: "exit node", "subnet routes", "relay".
    struct Tailnet: Decodable {
        var state: String; var error: String?; var running: Bool?; var peers: [Peer]?; var devices: [TailnetDevice]?; var offers: [String]?
    }
    /// A Mac or Linux machine on the tailnet, online or not, as the helper's Tailscale lists it, from 0.4.9: what the
    /// iPhone offers to add, by its address.
    struct TailnetDevice: Decodable, Hashable { var name: String; var address: String; var os: String; var online: Bool; var dns: String? }
    /// What fleet-watch on the Pi holds for the iPhone's notifications: a mark of the iPhone it tells, and the Macs it
    /// watches for that iPhone, each as "name@host". From the watcher of 2026-12-23 on, whether they can go out: when its
    /// last round ended (one a minute), why that round failed, since when notifications have failed and why, the Macs it
    /// does not ask because they are not on the tailnet, and whether a sign-up must carry the key's proof.
    struct Push: Decodable {
        var device: String?; var watching: [String]
        var lastRound: Date?; var roundError: String?; var failingSince: Date?; var failure: String?
        var notOnTailnet: [String]?; var keyed: Bool?
    }
    /// The Pi's own health, from fleet-watch's status. Power is the firmware's: under-voltage or throttling now, and
    /// whether either happened since the Pi started.
    struct Pi: Decodable {
        var model: String?; var tempC: Double?; var cores: Int?; var load: Double?; var memoryUsedPct: Double?
        var underVoltageNow: Bool?; var throttledNow: Bool?; var underVoltageSinceStart: Bool?; var throttledSinceStart: Bool?
        var sdFreeGb: Double?; var sdTotalGb: Double?; var uptimeS: Double?
        // From the watcher of 2026-12-08 on: what the Pi is and runs, the firmware's other two flags (the clock capped,
        // the soft temperature limit), the CPU's busy share over the last minute and its clock, the load over 1, 5 and
        // 15 minutes, memory and swap in GB, its Tailscale address and wired link, and its services.
        var hostname: String?; var os: String?; var kernel: String?; var arch: String?
        var freqCappedNow: Bool?; var freqCappedSinceStart: Bool?; var softTempLimitNow: Bool?; var softTempLimitSinceStart: Bool?
        var cpuPct: Double?; var cpuMhz: Double?; var cpuMaxMhz: Double?; var loads: [Double]?
        var memoryTotalGb: Double?; var memoryUsedGb: Double?; var swapTotalGb: Double?; var swapUsedGb: Double?
        var tailscaleRunning: Bool?; var tailscaleIp: String?; var ethernetMbps: Int?
        var services: [Service]?
        // From the watcher of 2026-12-09 on: the last day of its rounds (`watchedS` of it, after a restart), with the
        // hottest reading and the seconds the firmware slowed the Pi down or saw its power too low; and from the
        // kernel's log, how many times power dipped since start-up and when it last did.
        var watchedS: Double?; var watchedFrom: Date?; var tempMaxCDay: Double?; var slowedSDay: Double?; var underVoltageSDay: Double?
        var underVoltageEvents: Int?; var underVoltageLast: Date?; var underVoltageCountedFrom: Date?
        /// A systemd unit the Pi is there for, and whether it is running (a timer counts while it waits); from the
        /// watcher of 2026-12-09, since when it runs and, for a timer, when it last fired.
        struct Service: Decodable { var unit: String; var active: Bool; var state: String?; var since: Date?; var last: Date? }
    }
    /// The Time Machine drive plugged into the Pi, for the Mac named `mac`: fleet-watch's copy of its latest sample,
    /// the last day's hottest reading and what was written, the size Time Machine may fill on the share, and the
    /// backups it finished there.
    struct PiDrive: Decodable {
        var mac: String; var at: Date?; var mounted: Bool?; var freeGb: Double?; var totalGb: Double?
        var health: String?; var tempC: Int?; var mediaErrors: Int?
        var usedGb: Double?; var wearPct: Int?; var unsafeShutdowns: Int?; var usbErrors: Int?
        var macConnected: Bool?; var writeMbs: Double?; var hottestCDay: Int?; var writtenGbDay: Double?; var capGb: Double?
        var macDisconnected: Date?      // while it is not connected, the first sample that found it gone (watcher of 2026-12-09)
        var backups: Backups?
        struct Backups: Decodable { var count: Int; var first: Date?; var last: Date? }
        enum CodingKeys: String, CodingKey {
            case mac = "for", at, mounted, freeGb, totalGb, health, tempC, mediaErrors
            case usedGb, wearPct, unsafeShutdowns, usbErrors, macConnected, writeMbs, hottestCDay, writtenGbDay, capGb, macDisconnected, backups
        }
    }
    struct Peer: Decodable { var name: String; var direct: Bool; var active: Bool; var relay: String }
    struct Syncthing: Decodable { var state: String; var error: String?; var folders: [Folder]?; var devices: [Device]? }
    struct Folder: Decodable {
        var name: String; var state: String
        var needItems: Int?; var needBytes: Double?; var errors: Int?      // a paused folder has none of these
        var failing: Bool { state == "error" || (errors ?? 0) > 0 }
    }
    struct Device: Decodable { var name: String; var connected: Bool }
}

struct Machine {
    var name: String
    var url: URL
    var ssh: String?        // the ssh name actions use to reach it; nil for the Mac this runs on
    var lan: String?        // an ssh name that reaches it over its own network, for when its Tailscale is off
    var sleeps = false      // a Mac that is often asleep or away: being offline is normal, so it raises no warning
    var server = false      // always on and plugged in: running on battery is worth a warning
    var system: String? = nil   // "linux" or "windows" for a machine whose helper is helper/'s; nil for a Mac
    var key: String? = nil      // the key this iPhone made for it when they paired over the home network, which it asks everything with

    var isMac: Bool { system == nil }
}

// MARK: - Actions

/// What clicking a row does. Only keeping a Mac awake changes one by itself: a prompt waits in
/// Claude for Return, and a command runs in a Terminal window where it can be watched and stopped.
enum Action {
    case awake(Machine, minutes: Int?)      // nil lets it sleep again; 0 keeps it awake until told otherwise
    case open(URL)
    case claude(prompt: String)
    case terminal(command: String)          // in a Terminal window: a session, or output worth reading
    case run(String, command: String)       // by the app itself, with no window; the name is for the alert when it fails
    case curves(Machine)                    // the window, on that Mac's fan curve editor
    case page(String)                       // the window, on the page of the Mac (or the Raspberry Pi) of that name
    case wake(String, command: String)      // sends the named Mac its wake packet, then asks after it as it wakes
    case key                                // makes the helpers' key if this Mac has none, saves it on the others and copies it for the iPhone
    case forgetPhone(mark: String, name: String)    // takes an iPhone paired over the home network off this Mac's list, after asking
    case helperSettings                     // System Settings' Login Items, where the helper Fleet started can be turned on again
    case restartFromPhones(Bool)            // lets the iPhones restart this Mac (true), or turns that off
    case pairing(Bool)                      // opens pairing on this Mac for 10 minutes (true), or closes it
    case hide(String, level: Level, until: Date?)   // hides a warning, by its `Row.notice`, until it is fixed (nil) or until then
    case unhide(String)                     // shows a hidden warning again
    case window
    case login
    case quit
}

extension Status.Cooling {
    /// The curve in force, or the one last set while macOS runs the fans.
    var installed: FanProfile? {
        guard let baselineRpm, let curve, let palmCurve else { return nil }
        return FanProfile(name: "Installed", baseline: Int(baselineRpm), chip: curve, palm: palmCurve)
    }
    var saved: FanProfile? {
        custom.map { FanProfile(name: "Custom", baseline: Int($0.baselineRpm), chip: $0.curve, palm: $0.palmCurve) }
    }
}

/// The name of the profile a Mac's fans are on: Automatic while Cooler's controller is off and
/// macOS runs them, Custom for a curve that is none of the profiles above.
func fanProfile(_ cooling: Status.Cooling) -> String {
    guard cooling.running == true else { return "Automatic" }
    func same(_ a: [[Double]]?, _ b: [[Double]]) -> Bool {
        a?.count == b.count && zip(a ?? [], b).allSatisfy { $0.count == 2 && abs($0[0] - $1[0]) < 0.001 && abs($0[1] - $1[1]) < 0.001 }
    }
    return fanProfiles.first { Double($0.baseline) == cooling.baselineRpm && same(cooling.curve, $0.chip) && same(cooling.palmCurve, $0.palm) }?.name ?? "Custom"
}

// MARK: - Claude prompts

/// What each app hands the Claude app as a new Code session's prompt, typed in and not sent. `place` says
/// which Mac and how the session reaches it, which differs between a Mac and the iPhone.
func cleanUpPrompt(_ place: String, system: String? = nil) -> String {
    let items = switch system {
    case "linux": "the package manager's cache, old kernels, the journal's logs, Docker images and build cache, /tmp and home folders' caches"
    case "windows": "temporary folders, Windows Update's downloads, old Windows installations, Docker images and build cache, Downloads, the Recycle Bin"
    default: "caches, Xcode DerivedData and old simulators, Docker images and build cache, brew cache, Downloads, Trash"
    }
    return """
    Free up disk space on \(place).

    Step 1, read-only: report free space per drive and the 15 largest reclaimable items with sizes (\(items)).

    Step 2: wait for me to pick. Delete nothing before I answer.

    Never touch backups, Time Machine history, the Immich library or media folders. Afterwards report the space freed per drive.
    """
}

func memoryPrompt(_ place: String) -> String {
    """
    Check memory on \(place).

    Report memory pressure, swap used and the 10 processes using the most memory, grouped by app. Say which are safe to quit or restart and what each would free.

    Quit nothing until I pick. Leave containers, Syncthing, Caddy and Tailscale running.
    """
}

func stoppedPrompt(_ container: String, _ place: String) -> String {
    """
    The \(container) container on \(place) is not running.

    Read its state and its last 100 log lines, and tell me the cause. If this has happened before, say what the earlier cause was.

    Don't restart or change anything until I say so.
    """
}

/// The session every request to a helper or to the Pi goes through: straight to it, never through a proxy that the
/// system, a VPN or a work profile sets, since these requests are plain http over the tailnet and a command carries the
/// key; and with no cache, since every answer is meant to be fresh. A proxy dictionary left nil, the default, is the
/// system's proxies; an empty one is none.
let directSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [:]
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
}()

/// The session for asking `url`, a helper, the Pi or a service's page: across the iPhone's own Tailscale connection
/// once it is on, for a Tailscale address or name (iOS/Tailnet sets `routedSession` at launch), else `directSession`.
/// The Mac app sets none.
nonisolated(unsafe) var routedSession: (@Sendable (URL) async -> URLSession?)?

func helperSession(for url: URL?) async -> URLSession {
    guard let url else { return directSession }
    // A helper on its home network's port, which must show the certificate kept for it: across Fleet's own Tailscale for
    // a Tailscale address while that carries the app's connections (iOS/Tailnet sets `pinnedRoute`), else straight there.
    if let pin = Pins.shared.pin(for: url) { return await pinnedRoute?(url, pin) ?? Pins.shared.session(pin: pin) }
    return await routedSession?(url) ?? directSession
}

/// The session for a helper on its home network's port at a Tailscale address, checked against `pin`, across Fleet's own
/// Tailscale connection; nil to go straight there. Set by the iPhone app; the Mac app sets none.
nonisolated(unsafe) var pinnedRoute: (@Sendable (URL, String) async -> URLSession?)?

/// Why a helper paired over the home network answers nothing: it has taken this iPhone off, as from Fleet on that Mac.
let notPaired = "no longer lets this iPhone in"
/// Why a Linux machine's or Windows PC's helper answers nothing over Tailscale: from 0.4.12 its status needs a key there.
let keyNeeded = "needs Fleet\u{2019}s key"

enum Fetched {
    case waiting                // asked, or about to be, and not heard from since launch
    case status(Status)
    case failed(String)
    case watcher                // the Raspberry Pi's fleet-watch, which answers on the same port and is no Mac
}

/// Asks a machine for its status. A helper paired over the home network is asked with the key this iPhone made for it;
/// a Linux machine's or Windows PC's helper, which from 0.4.12 answers over Tailscale only with a key, with `key`, the one
/// its commands take. A Mac's helper is asked with none over Tailscale: Fleet's key goes nowhere it is not needed. On its
/// home network's port (https), where a helper answers nothing without a key and the connection checks its certificate
/// first, every helper is asked with it.
func fetch(_ machine: Machine, key: String? = nil) async -> Fetched {
    if Samples.isSample(machine.url) { return await Samples.shared.answer(machine.url) }
    let sent = machine.key ?? (machine.isMac && machine.url.scheme != "https" ? nil : key)
    var request = URLRequest(url: machine.url)
    request.timeoutInterval = 6
    if let sent { request.setValue(sent, forHTTPHeaderField: "X-Fleet-Key") }
    do {
        let (data, response) = try await helperSession(for: request.url).data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        // A helper that pairing let this iPhone into, and that has since taken it off, says so.
        case 403: return .failed(notPaired)
        // One not known yet to be a Linux machine's or a Windows PC's asks for the key: asked again with it.
        case 401 where sent == nil && key != nil:
            var machine = machine
            machine.system = machine.system ?? "linux"
            return await fetch(machine, key: key)
        case 401: return .failed(keyNeeded)
        default: break
        }
        struct Marker: Decodable { var watcher: String? }
        if (try? JSONDecoder().decode(Marker.self, from: data))?.watcher != nil { return .watcher }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return .status(try decoder.decode(Status.self, from: data))
    } catch let error as DecodingError {
        return .failed("unexpected answer: \(error)")
    } catch {
        return .failed(error.localizedDescription)
    }
}

/// Asks a machine every way there is to it at once (`ways`: as asked that way, and whether that is over its home network),
/// and says what came back and which way, by its place in `ways`. The first answer with readings is taken, but one over
/// Tailscale waits a moment for the home network's, which is quicker for what follows and up while Tailscale is not: a
/// home way still asking gets `homeGrace` more. With no answer anywhere, the failure is the `last` way's, the one that
/// answered before, which says the most; a helper's own refusal (`notPaired`, `keyNeeded`) says more than either.
func fetchFirst(_ ways: [(machine: Machine, home: Bool)], key: String?, last: Int = 0) async -> (Fetched, Int?) {
    guard ways.count > 1 else {
        guard let way = ways.first else { return (.failed("no address"), nil) }
        let answer = await fetch(way.machine, key: key)
        if case .failed = answer { return (answer, nil) }
        return (answer, 0)
    }
    return await withTaskGroup(of: (Int, Fetched).self) { group in
        for (index, way) in ways.enumerated() {
            let machine = way.machine
            group.addTask { (index, await fetch(machine, key: key)) }
        }
        var failures: [Int: Fetched] = [:]
        var taken: (Int, Fetched)?
        var waiting = false
        let homeAsking = { (but: Int) in ways.indices.contains { ways[$0].home && failures[$0] == nil && $0 != but } }
        asking: while let (index, answer) = await group.next() {
            if index < 0 {                              // the home way's moment is up
                if taken != nil { break asking }
                continue
            }
            switch answer {
            case .status, .watcher:
                if ways[index].home || !homeAsking(index) { group.cancelAll(); return (answer, index) }
                if taken == nil { taken = (index, answer) }
                if !waiting {
                    waiting = true
                    group.addTask { try? await Task.sleep(for: homeGrace); return (-1, .waiting) }
                }
            default:
                failures[index] = answer
                if taken != nil, !homeAsking(-1) { break asking }
            }
        }
        group.cancelAll()
        if let (index, answer) = taken { return (answer, index) }
        let said = failures.values.first { if case .failed(let why) = $0 { why == notPaired || why == keyNeeded } else { false } }
        return (said ?? failures[last] ?? failures.values.first ?? .failed("no answer"), nil)
    }
}

/// How long an answer over Tailscale waits for the home network's (`fetchFirst`).
let homeGrace = Duration.milliseconds(400)

/// Whether an address is a home network's: private IPv4 (10/8, 172.16/12, 192.168/16) or link-local, or IPv6's unique
/// local or link-local, never a tailnet's.
func isHomeAddress(_ host: String) -> Bool {
    let parts = host.split(separator: ".").compactMap { Int($0) }
    if parts.count == 4 {
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 169 && parts[1] == 254)
    }
    let lower = host.lowercased()
    guard lower.contains(":") else { return false }
    return lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") && !lower.hasPrefix("fd7a:115c:a1e0:")
}

/// Whether an address is a tailnet's: 100.64.0.0/10.
func isTailscaleAddress(_ host: String) -> Bool {
    let parts = host.split(separator: ".").compactMap { Int($0) }
    return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
}

/// Keeps a Mac awake (`minutes` 0 is until told otherwise) or, with nil, lets it sleep again. Says whether
/// the helper took it; the next status shows the hold. Over Tailscale no key goes with it; on a helper's home network
/// port (https), which takes nothing without one, `key` does.
func keepAwake(_ machine: Machine, minutes: Int?, key: String? = nil) async -> Bool {
    await command(machine, minutes.map { $0 == 0 ? "awake/on" : "awake/on?minutes=\($0)" } ?? "awake/off",
                  key: machine.url.scheme == "https" ? key : nil)
}

/// Sends a helper a command, with the header a web page cannot add, and says whether the helper did it.
func command(_ machine: Machine, _ path: String, key: String? = nil, headers: [String: String] = [:], timeout: Double = 6) async -> Bool {
    guard let url = URL(string: path, relativeTo: machine.url) else { return false }
    if Samples.isSample(url) { return await Samples.shared.command(url) }
    let answer = try? await helperSession(for: url).data(for: commandRequest(machine, url, key: key, headers: headers, timeout: timeout))
    return (answer?.1 as? HTTPURLResponse)?.statusCode == 200
}

/// Sends a helper a command whose refusal says why, as an update's does (`{"error": …}`): nil when the helper did it,
/// else its reason, or what kept its answer away.
func commandRefusal(_ machine: Machine, _ path: String, key: String? = nil, timeout: Double = 6) async -> String? {
    guard let url = URL(string: path, relativeTo: machine.url) else { return "No address for \(machine.name)." }
    if Samples.isSample(url) { return await Samples.shared.command(url) ? nil : "The sample computer did not take it." }
    do {
        let (data, response) = try await helperSession(for: url).data(for: commandRequest(machine, url, key: key, headers: [:], timeout: timeout))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 { return nil }
        struct Refusal: Decodable { var error: String }
        if let refusal = try? JSONDecoder().decode(Refusal.self, from: data) { return refusal.error }
        return code == 404 ? "\(machine.name)'s helper does not take it." : "\(machine.name)'s helper answered \(code)."
    } catch {
        return error.localizedDescription
    }
}

private func commandRequest(_ machine: Machine, _ url: URL, key: String?, headers: [String: String], timeout: Double) -> URLRequest {
    let key = machine.key ?? key    // a helper paired over the home network takes its own key
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("1", forHTTPHeaderField: "X-Fleet")
    if let key { request.setValue(key, forHTTPHeaderField: "X-Fleet-Key") }     // every command but keep-awake needs it
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.timeoutInterval = timeout
    return request
}

// MARK: - Turning statuses into rows

/// How a dot or a value is coloured. `off` is a Mac that has not answered.
enum Level: String { case ok, warn, bad, off }

/// One line of a menu. A row with `children` opens a submenu.
struct Row {
    var title: String
    var value: String = ""
    var level: Level?            // colours the value: warn or bad
    var dot: Level?              // a status dot before the title
    var note: String?            // tooltip: why a reading could not be taken, or more about the row
    var symbol: String?          // an icon of the row's own, in place of its action's
    var extras: [Row] = []       // further actions on the same thing, offered on a right-click in the window
    var isHeader = false
    var isSeparator = false
    var action: Action?
    var children: [Row] = []
    var dim = false              // from a Mac asked again and not yet heard from: the reading may be old
    var warm: String?            // the part of the value in the level's colour, where only it is the warning (a hot CPU's temperature)
    var more: String?            // what the value counts (Syncthing's failing folders): beside it in the window, in the menu's tooltip
    var notice: String?          // a warning's own name ("m1-server|backup"), by which the Mac app hides it until it is fixed
    var fixes: [Row] = []        // what puts a warning right (Back Up Now on a late backup): a button at its end in the window
    var alternate = false        // in the menu, shown in place of the row before it while Option is held

    static let separator = Row(title: "", isSeparator: true)
    static func header(_ title: String) -> Row { Row(title: title, isHeader: true) }
}

func gigabytes(_ gb: Double) -> String {
    gb >= 1000 ? String(format: "%.1f TB", gb / 1000) : String(format: "%.0f GB", gb)
}

/// Free space as `gigabytes` writes it, but under a terabyte rounded down, as a warning about it has to be (one that
/// fires under 25 GB must not say "25 GB free"); a terabyte figure keeps its nearest tenth, which rounding down would cut
/// by up to 100 GB. Every free figure goes through it, so a drive's row, card and warning read the same number: until
/// 2026-12-23 a warning said 18 GB free where the drive's row, rounded to the nearest, said 19.
func freeSpace(_ gb: Double) -> String {
    gigabytes(gb < 1000 ? gb.rounded(.down) : gb)
}

func rate(_ bytesPerSecond: Double) -> String {
    bytesPerSecond >= 1_000_000 ? String(format: "%.1f MB/s", bytesPerSecond / 1_000_000) : String(format: "%.0f KB/s", bytesPerSecond / 1000)
}

extension Status {
    /// Whether its helper is at least this version: what it can be told to do depends on that. A build that is no version
    /// number ("cedca16", a commit) is none: compared as text, its letters came after every digit and it passed every check.
    func helper(atLeast version: String) -> Bool {
        guard let build, build.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil else { return false }
        return build.compare(version, options: .numeric) != .orderedAscending
    }

    /// Whether its helper takes commands sent with `key`: it is one that holds a key (0.3.4 on), and the mark of that key
    /// in its status is this one's. Another Mac's key, or one made again since, would be refused.
    func takes(_ key: String?) -> Bool {
        guard let key else { return false }
        if phones?.contains(keyMark(key)) == true { return true }       // a key this iPhone made for it when they paired
        guard helper(atLeast: "0.3.4"), let theirs = self.key else { return false }
        return theirs == keyMark(key)
    }
}

/// What a status says of a key: the first eight characters of its SHA-256, enough to tell whether two are the same and
/// nothing to work the key out from. The helper makes it the same way (`mark` in fleetd).
func keyMark(_ key: String) -> String {
    SHA256.hash(data: Data(key.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
}

/// A process by the name a person would know: a reverse-DNS one such as com.apple.Virtualization.VirtualMachine
/// by its last part; python3.12 and foo.1.2 stay whole.
func processName(_ name: String) -> String {
    let parts = name.split(separator: ".")
    return parts.count >= 3 && !name.contains(" ") && parts.last!.first!.isLetter ? String(parts.last!) : name
}

/// What keeps a Mac awake. Fleet's own hold comes first, under its name and with its end; the helper's process
/// is not listed again.
func holders(_ status: Status) -> [String] {
    let kept = status.awake.fleet
    var holders: [String] = kept?.on == true ? ["Fleet" + (kept?.until.map { " until " + $0.formatted(date: .omitted, time: .shortened) } ?? "")] : []
    for holder in status.awake.heldBy ?? [] where !["powerd", "runningboardd", "fleetd"].contains(holder.process) && !holders.contains(holder.process) {
        holders.append(holder.process)
    }
    return holders
}

func megabytes(_ mb: Double) -> String {
    mb >= 1000 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}

/// A length of time in its largest unit up to days: "12 min", "5 hr", "34 days". Days from a day up, not weeks or
/// months, since "1 month" says as little as "4 weeks" (2026-12-09: "make it all a little more quantitative").
func span(_ seconds: Double) -> String {
    if seconds >= 86400 {
        let days = Int(seconds / 86400)
        return days == 1 ? "1 day" : "\(days) days"
    }
    let formatter = DateComponentsFormatter()
    formatter.unitsStyle = .short
    formatter.maximumUnitCount = 1
    return formatter.string(from: seconds) ?? ""
}

/// "34 min ago", "5 hr ago", "2 days ago", in `span`'s units; "just now" under a minute.
func ago(_ date: Date, now: Date = Date()) -> String {
    let seconds = now.timeIntervalSince(date)
    return seconds < 60 ? "just now" : "\(span(seconds)) ago"
}

/// "daily 07:15" or "daily 9, 14, 19" for a schedule that runs every day at set times, from Claude's
/// cron line or Codex's rule. Anything else is shown as the app wrote it.
func readable(_ schedule: String) -> String {
    var hours = "", minute = ""
    let cron = schedule.split(separator: " ")
    if cron.count == 5, cron[2...].allSatisfy({ $0 == "*" }) {
        (minute, hours) = (String(cron[0]), String(cron[1]))
    } else if schedule.hasPrefix("FREQ=DAILY;") {
        for part in schedule.split(separator: ";") {
            if part.hasPrefix("BYHOUR=") { hours = String(part.dropFirst(7)) }
            if part.hasPrefix("BYMINUTE=") { minute = String(part.dropFirst(9)) }
        }
    }
    let each = hours.split(separator: ",").map { Int($0) }
    guard let minute = Int(minute), !each.isEmpty, !each.contains(nil) else { return schedule }
    // Several times on the hour read better as "daily 6, 8, 10".
    if each.count > 1, minute == 0 { return "daily " + each.compactMap { $0.map(String.init) }.joined(separator: ", ") }
    return "daily " + each.compactMap { $0.map { String(format: "%02d:%02d", $0, minute) } }.joined(separator: ", ")
}

func unread(_ title: String, _ error: String?) -> Row {
    Row(title: title, value: "not read", note: error)
}

/// Something that needs attention: a row at the top of the menu and a count beside the icon.
/// `more` names what the detail counts (Syncthing's failing folders): the menu shows it in the tooltip, as the detail
/// alone fills the menu's width; the window and the iPhone show it beside the detail.
struct Problem { var subject: String; var detail: String; var level: Level; var more: String? = nil
    var note: String? = nil     // why, where it is known (the Pi's notifications failing): the tooltip
    var kind = Kind.other       // what it is about, where a reading or another warning says the same
    /// What it is, in words that stay the same while its figures change ("backup" for "backup 14 days old", then 15): the
    /// Mac app hides a warning by it until it is fixed. One without falls back to its detail without the figures.
    var key = ""
    var whole: String { detail + (more.map { " · \($0)" } ?? "") }
    var id: String { key.isEmpty ? detail.filter { !$0.isNumber } : key }

    /// A drive short of space, by name, which a card's free space already shows in orange; Time Machine late, which the
    /// Mac app ties to the Raspberry Pi when the Mac backs up to it and the Pi does not answer.
    enum Kind: Equatable { case other, disk(String), backup }
}

func problems(_ status: Status, on machine: Machine, now: Date) -> [Problem] {
    var found: [Problem] = []
    for container in status.containers.items ?? [] where container.down {
        found.append(Problem(subject: container.name, detail: container.state, level: .bad, key: "container:\(container.name)"))
    }
    if status.containers.state == "unknown" {
        // "down", short enough for the menu: "OrbStack not answering" was cut there (2026-12-23).
        found.append(Problem(subject: machine.name, detail: "\(status.containers.engine ?? "Docker") down", level: .bad, key: "containers"))
    }
    // One warning, the count first: three rows of "Syncthing has errors…", cut alike, could not be told apart (2026-12-09).
    let failing = (status.syncthing?.folders ?? []).filter(\.failing).map(\.name)
    // "Syncthing: 3 failing" fits the menu's width, with the names in its tooltip ("Syncthing errors in 3…" and
    // "Syncthing: 1 failin…" with the names after it were cut).
    if !failing.isEmpty {
        found.append(Problem(subject: machine.name, detail: "Syncthing: \(failing.count) failing", level: .warn, more: failing.joined(separator: ", "), key: "syncthing"))
    }
    // Each figure rounded away from its threshold, so a warning never shows the threshold itself: 14.6% of vnodes free
    // read "15% of vnodes free" against a limit of 15% (2026-12-23).
    if let free = status.files.vnodesFree, let limit = status.files.vnodesLimit, free < limit * 0.15 {
        found.append(Problem(subject: machine.name, detail: "\(Int((free / limit * 100).rounded(.down)))% of vnodes free", level: .bad, key: "vnodes"))
    }
    if let open = status.files.open, let limit = status.files.limit, open > limit * 0.8 {
        found.append(Problem(subject: machine.name, detail: "open files at \(Int((open / limit * 100).rounded(.up)))%", level: .warn, key: "files"))
    }
    // The share free beside the space, which says why one drive is orange and another with as much free is not; the drive's
    // name only where it is not the startup disk, which "14 GB free" alone means. "Macintosh HD 34 GB free" was cut in the
    // menu (2026-12-23), and so was "Macintosh HD 14 GB free (6%)" on mini, which has a second drive (2026-12-24).
    for disk in status.lowDisks {
        found.append(Problem(subject: machine.name, detail: (disk.path == "/" ? "" : "\(disk.name) ") + "\(freeSpace(disk.freeGb)) free (\(disk.freeShare))",
                             level: .warn, kind: .disk(disk.name), key: "disk:\(disk.name)"))
    }
    if machine.server, status.power.onAdapter == false {
        found.append(Problem(subject: machine.name, detail: "on battery" + (status.power.batteryPct.map { ", \(Int($0))%" } ?? ""), level: .warn, key: "battery"))
    }
    // Only where Time Machine runs by itself. Two days is one missed daily backup and a margin.
    // A Linux machine's updates: security fixes waiting, and an update installed that waits for a restart.
    if let updates = status.updates, updates.state == "ok" {
        if let security = updates.security, security > 0 {
            found.append(Problem(subject: machine.name, detail: security == 1 ? "1 security update" : "\(security) security updates", level: .warn,
                                 note: updates.names?.joined(separator: ", "), key: "security"))
        }
        if updates.rebootRequired == true {
            found.append(Problem(subject: machine.name, detail: "restart to finish updates", level: .warn, key: "restart"))
        }
    }
    if status.timeMachine.automatic == true, let latest = status.timeMachine.latest, now.timeIntervalSince(latest) > 2 * 86400 {
        // Its age in days, short enough for the menu ("last backup 3 wee…" was cut, 2026-12-09).
        found.append(Problem(subject: machine.name, detail: "backup \(span(now.timeIntervalSince(latest))) old", level: .warn, kind: .backup, key: "backup"))
    }
    return found
}

/// A Mac's own dot follows its own problems; a stopped container shows under Services.
func ownLevel(_ found: [Problem], on machine: Machine) -> Level {
    let own = found.filter { $0.subject == machine.name }
    return own.contains { $0.level == .bad } ? .bad : own.isEmpty ? .ok : .warn
}

func summary(_ status: Status) -> String {
    var parts: [String] = []
    if let battery = status.power.batteryPct { parts.append("\(Int(battery))%") }
    if let watts = status.power.onAdapter == false ? status.power.wattsLoad : status.power.wattsIn {
        parts.append(wattage(watts))
    }
    return parts.joined(separator: " · ")
}

/// "6.5 W" under 10 W, "24 W" from there: one form in the row and in its flyout, which said 7 W and 6.5 W (2026-12-09).
func wattage(_ watts: Double) -> String {
    watts < 9.95 ? String(format: "%.1f W", watts) : "\(Int(watts.rounded())) W"
}

/// "caffeinate", or "caffeinate +2", where the whole list has no room: it was cut in the menu and on the iPhone, and
/// "Amphetamine and 2 more" still was (2026-12-09). The window, which has room, shows it whole.
func holdersShort(_ awake: [String]) -> String {
    awake.count > 1 ? "\(awake[0]) +\(awake.count - 1)" : awake.first ?? ""
}

/// Running down: on battery, not charging, at 20% or less. Worth a look on any Mac, not only one that is always on.
func lowBattery(_ status: Status) -> Bool {
    status.power.onAdapter == false && status.power.charging != true && (status.power.batteryPct ?? 100) <= 20
}

/// The glyph that says which number of `summary` is the battery: its charge, a bolt while charging, or a plug for a
/// Mac without one.
func powerSymbol(_ power: Status.Power) -> String {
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

/// Syncthing in a few words: what is wrong, else what is left to fetch, else whether it can hear from the
/// other devices. One of them being offline is normal, so that is only counted.
func syncing(_ syncthing: Status.Syncthing) -> Row {
    let folders = syncthing.folders ?? [], devices = syncthing.devices ?? []
    let failing = folders.filter(\.failing), paused = folders.filter { $0.state == "paused" }
    let items = folders.reduce(0) { $0 + ($1.needItems ?? 0) }, bytes = folders.reduce(0) { $0 + ($1.needBytes ?? 0) }
    let connected = devices.filter(\.connected)
    let state = failing.count > 1 ? "errors in \(failing.count) folders" : !failing.isEmpty ? "errors in " + failing[0].name
        : items > 0 ? "\(items) to sync" + (bytes >= 1_000_000 ? ", " + megabytes(bytes / 1_048_576) : "")
        : !paused.isEmpty ? "paused: " + paused.map(\.name).joined(separator: ", ")
        : connected.isEmpty ? nil : "up to date"
    // The devices that are not connected, counted ("2 of 2 connected" after "up to date" was cut in the menu, 2026-12-09).
    let offline = devices.count - connected.count
    return Row(title: "Syncthing", value: [state, offline > 0 ? "\(offline) offline" : nil].compactMap { $0 }.joined(separator: " · "), level: failing.isEmpty ? nil : .warn,
               note: ((failing.isEmpty ? [] : ["Errors in " + failing.map(\.name).joined(separator: ", ")])
                      + devices.map { "\($0.name): \($0.connected ? "connected" : "not connected")" }).joined(separator: "\n"))
}

/// One Mac's readings in the groups the window lays out. The menu's flyout shows them as one list.
struct Details {
    var now: [Row] = []         // what to look at first: battery, power, CPU, memory
    var more: [Row] = []        // background: swap, the busiest process, what keeps it awake, uptime
    var storage: [Row] = []     // drives and the last backup
    var quick: [Row] = []       // what is done to a Mac most, as buttons in the window: share its screen, open a terminal, keep it awake
    var actions: [Row] = []     // the upkeep: back it up, start a stopped container, upgrade, and Claude's clean-ups
    var fan: Row?               // the Mac's fan profile and the choices: beside the buttons in the window; in the menu, on the first screen for this Mac and in the flyout for another
    /// The upkeep as one menu, what Fleet does first and what it asks Claude to do under its own heading: its job is done in
    /// a Claude session, which only a speech bubble said (2026-12-23).
    var maintenance: Row? {
        guard !actions.isEmpty else { return nil }
        let claude = actions.filter { if case .claude? = $0.action { true } else { false } }
        let own = actions.filter { if case .claude? = $0.action { false } else { true } }
        let asked = claude.isEmpty ? [] : (own.isEmpty ? [] : [Row.separator]) + [Row.header("Ask Claude")] + claude
        return Row(title: "Maintenance", symbol: "wrench.and.screwdriver", children: own + asked)
    }
    /// In the menu a choice is spread out, each option a row of its own; the upkeep is a submenu.
    var flyout: [Row] { now + more + [.separator] + storage + [.separator] + quick.flatMap { $0.children.isEmpty ? [$0] : $0.children } + [maintenance].compactMap { $0 } }
}

/// One Mac's readings, in the groups the window lays out: everything in `Details` but what can be done to it.
func readings(_ status: Status, on machine: Machine, now: Date) -> Details {
    var groups = Details()

    let power = status.power
    if power.state == "unknown" { groups.now.append(unread("Power", power.error)) }
    if let battery = power.batteryPct {
        let how = power.charging == true ? ", charging" : power.onAdapter == true ? ", plugged in" : ""
        groups.now.append(Row(title: "Battery", value: "\(Int(battery))%\(how)"))
    }
    if let watts = power.onAdapter == false ? power.wattsLoad : power.wattsIn {
        groups.now.append(Row(title: "Power", value: wattage(watts)))
    }

    // A hot CPU and nearly full memory are coloured where they stand; they pass by themselves and raise no warning.
    let thermal = status.thermal
    let fastest = thermal.fansRpm?.max() ?? 0
    let hot = (thermal.cpuC ?? 0) >= 90
    let load = status.cpu?.usagePct.map { "\($0)%" }, heat = thermal.cpuC.map { "\(Int($0.rounded()))°" }
    // The share first always, as on the iPhone; when hot, only the temperature is orange (chetan, 2026-12-09: a hot Mac
    // said "107° · 99%" where the others said "75% · 88°").
    let cpu = ([load, heat] + [fastest > 0 ? "fans \(Int(fastest)) rpm" : nil]).compactMap { $0 }
    if !cpu.isEmpty {
        groups.now.append(Row(title: "CPU", value: cpu.joined(separator: " · "), level: hot ? .warn : nil, warm: hot ? heat : nil))
    } else if thermal.state == "unknown" {
        groups.now.append(unread("CPU", thermal.error))
    }

    let memory = status.memory
    if memory.state == "ok" {
        // A helper older than 0.2.1 sends no memory in use, and its Mac goes without the row.
        if let used = memory.usedPct {
            groups.now.append(Row(title: "Memory", value: "\(Int(used))% used", level: (memory.freePct ?? 100) < 10 ? .warn : nil))
        }
        if let swap = memory.swapUsedMb, swap >= 100 { groups.more.append(Row(title: "Swap", value: megabytes(swap))) }
    } else if memory.state == "unknown" {
        groups.now.append(unread("Memory", memory.error))
    }

    if let network = status.network, let down = network.downBps, let up = network.upBps {
        groups.more.append(Row(title: "Network", value: "↓ \(rate(down)) · ↑ \(rate(up))",
                               note: [network.kind, network.address].compactMap { $0 }.joined(separator: ", ")))
    }
    if let top = status.busiest.cpu {
        // The share first, so a long name is what gets cut; as a share of the whole Mac, as its CPU reading is, where its
        // cores are known ("265% CPU" for a process on several cores read oddly beside a CPU at most 100%, 2026-12-09).
        let cores = status.cpu?.coresPct?.count ?? 0
        let share = cores > 0 ? top.pct / Double(cores) : top.pct
        groups.more.append(Row(title: "Busiest", value: "\(Int(share.rounded()))% CPU · \(processName(top.name))",
                               note: "\(processName(top.name)): \(Int(top.pct.rounded()))% of one core, as Activity Monitor counts" + (cores > 0 ? ", of \(cores) cores" : "")))
    } else if status.busiest.state == "unknown" {
        groups.more.append(unread("Busiest", status.busiest.error))
    }

    let awake = holders(status)
    if !awake.isEmpty {
        groups.more.append(Row(title: "Kept awake by", value: awake.joined(separator: ", "), note: awake.joined(separator: ", ")))
    } else if status.awake.sleepDisabled == true {
        // Set never to sleep (`pmset disablesleep`), whatever its idle timer says: it showed the timer (2026-12-23).
        groups.more.append(Row(title: "Sleeps when idle", value: "never", note: "Set never to sleep, so it refuses Sleep too"))
    } else if let minutes = status.awake.sleepAfterMin {
        groups.more.append(Row(title: "Sleeps when idle", value: minutes == 0 ? "never" : "after \(minutes) min"))
    }
    if let up = status.uptimeS { groups.more.append(Row(title: "Up", value: span(up))) }
    if let updates = status.updates, updates.state == "ok", let count = updates.count {
        let waiting = count == 0 ? "none waiting" : count == 1 ? "1 waiting" : "\(count) waiting"
        groups.more.append(Row(title: "Updates", value: waiting + (updates.rebootRequired == true ? " · restart needed" : ""),
                               level: (updates.security ?? 0) > 0 || updates.rebootRequired == true ? .warn : nil,
                               note: updates.names.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") }))
    } else if status.updates?.state == "unknown" {
        groups.more.append(unread("Updates", status.updates?.error))
    }
    if let offers = status.tailnet?.offers, !offers.isEmpty {
        groups.more.append(Row(title: "For the tailnet", value: offers.joined(separator: ", ")))
    }

    if status.disks.state == "unknown" { groups.storage.append(unread("Drives", status.disks.error)) }
    for disk in status.disks.items ?? [] {
        groups.storage.append(Row(title: disk.name, value: "\(freeSpace(disk.freeGb)) free"))
    }
    let backup = status.timeMachine
    if let latest = backup.latest {
        // In days from a day up, as its warning counts them: "last week" hid how many days it had been (2026-12-23).
        groups.storage.append(Row(title: "Last backup", value: ago(latest, now: now)))
    } else if backup.state == "unknown" {
        groups.storage.append(unread("Last backup", backup.error))
    }
    if let syncthing = status.syncthing, syncthing.state == "ok" {
        groups.storage.append(syncing(syncthing))
    } else if let syncthing = status.syncthing, syncthing.state == "unknown" {
        groups.storage.append(Row(title: "Syncthing", value: syncthing.error == "not running" ? "not running" : "not read", level: .warn, note: syncthing.error))
    }

    // A fan profile that can be switched is an action, which each app adds; one that cannot is a reading.
    if let cooling = status.cooling, cooling.state == "ok", cooling.switchable != true {
        groups.more.append(Row(title: "Fan profile", value: fanProfile(cooling), note: cooling.reason))
    } else if status.cooling?.state == "unknown" {
        groups.more.append(unread("Fan profile", status.cooling?.error))
    }
    return groups
}

/// One Mac's scheduled jobs under a heading per app, then its background jobs that exited badly.
func jobRows(_ status: Status, on machine: Machine, now: Date) -> (rows: [Row], jobs: Int, failures: Int) {
    var rows: [Row] = [], jobs = 0
    // Claude's jobs show when they last ran; Codex records no last run, so its jobs show their schedule.
    for app in ["Claude", "Codex"] {
        let ofApp = (status.schedules?.items ?? []).filter { $0.app == app }
        if ofApp.isEmpty { continue }
        jobs += ofApp.count
        rows.append(.header("\(app) on \(machine.name)"))
        rows += ofApp.map { job in
            let plan = job.schedule.map(readable) ?? job.nextRun.map { "once, \($0.formatted(date: .abbreviated, time: .shortened))" }
            let ran = job.lastRun.map { RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: now) }
            return Row(title: job.name, value: ran ?? plan ?? "", note: ran == nil ? nil : plan)
        }
    }
    // A background job that exited badly once and is running again is not a failure worth a row.
    let failed = (status.jobs.failed ?? []).filter { !$0.running }
    // Another app's own agent is that app's business: listed apart under its app's name, with no warning, and not counted
    // as a failure. AltTab's (com.lwouis.alt-tab-macos, exit 78) made a failure of its own on every Mac it ran on
    // (2026-12-23). A helper before 0.4.8 does not say which app a job is part of, and its jobs all count.
    let mine = failed.filter { $0.app == nil }, apps = failed.filter { $0.app != nil }
    if !mine.isEmpty {
        rows.append(.header("Background jobs on \(machine.name)"))
        rows += mine.map { Row(title: $0.label, value: "exit \($0.lastExit)", level: .warn) }
    }
    if !apps.isEmpty {
        rows.append(.header("Other apps on \(machine.name)"))
        rows += apps.map { Row(title: $0.app ?? $0.label, value: "exit \($0.lastExit)", note: $0.label) }
    }
    return (rows, jobs, mine.count)
}

/// The count beside Scheduled jobs: every job its rows list, then how many of them failed. "4 · 2 failed" counted four
/// Claude jobs, and two background jobs that were not among them (2026-12-23).
func jobCount(jobs: Int, failures: Int) -> String {
    if failures == 0 { return jobs == 0 ? "" : "\(jobs)" }
    return jobs == 0 ? "\(failures) failed" : "\(jobs + failures) · \(failures) failed"
}
