// Fleet's menu bar item: one icon, and a menu that shows how each Mac is doing. The window
// (FleetWindow.swift) shows the same answers with more room.
//
// A status is fetched from each Mac's helper (fleetd), and this Mac's Tailscale is asked whether
// this Mac is on the tailnet, when the app starts, each time the menu opens, when the window opens
// or comes to the front, every 30 minutes, and in the seconds after an action it ran, so the change
// shows. The menu opens at once on the last readings and fills in as the answers land.
//
//   Fleet.app/Contents/MacOS/Fleet                  run in the menu bar
//   Fleet.app/Contents/MacOS/Fleet --dump           print the menu as text, and its width, and exit
//   Fleet.app/Contents/MacOS/Fleet --open           run, and open the menu once at launch
//   Fleet.app/Contents/MacOS/Fleet --window PAGE    run, open the window on PAGE and print its window number
//   Fleet.app/Contents/MacOS/Fleet --status FILE    with any of the above: show one saved status in place of the three Macs
//   Fleet.app/Contents/MacOS/Fleet --pi FILE        with any of the above: show one saved answer of the Raspberry Pi's watcher
//   Fleet.app/Contents/MacOS/Fleet --dark           with --open or --window: draw them dark, whatever the Mac's setting
//   Fleet.app/Contents/MacOS/Fleet --tailnet FILE   with any of the above: read a saved `tailscale status --json` as this Mac's
//                                                   Tailscale; a FILE that is not there is a Tailscale that does not run, and
//                                                   "offline" a Mac with no network

import AppKit
import Observation
import ServiceManagement
import SystemConfiguration

// The status, the warnings and the readings are in Shared/FleetStatus.swift, which the iPhone app builds too.

/// The Macs shown, in menu order. The one this runs on is asked over loopback; the others by their
/// Tailscale address, where Tailscale forwards port 4791 to their helper
/// (`tailscale serve --bg --tcp 4791 tcp://127.0.0.1:4790` on each; 4790 itself is the helper's).
/// Addresses, not names: a Mac whose Tailscale DNS is off (mini, 2026-12-03) cannot look the names up.
/// A Mac asked by name is given its address when Tailscale lists it (`readdress`).
var machines: [Machine] = {
    // "--samples": the made-up computers the iPhone app shows newcomers, the first of them as this Mac (see `showsSamples`).
    if showsSamples {
        return Samples.computers.enumerated().map { index, sample in
            Machine(name: sample.name, url: URL(string: "\(Samples.scheme)://\(sample.name)/status")!, ssh: index == 0 ? nil : sample.name,
                    sleeps: !sample.alwaysOn, server: sample.alwaysOn, system: sample.system, key: Samples.key)
        }
    }
    // "--status FILE" shows one saved status in place of the three Macs, as a server, for states that are rare live.
    if let flag = CommandLine.arguments.firstIndex(of: "--status"), let file = CommandLine.arguments.dropFirst(flag + 1).first {
        return [Machine(name: "saved status", url: URL(fileURLWithPath: file), server: true)]
    }
    // Either of this Mac's names will do: macOS can add " (2)" to the computer name by itself, as it did on m1-server.
    let here = [SCDynamicStoreCopyComputerName(nil, nil) as String?, SCDynamicStoreCopyLocalHostName(nil) as String?]
    let addresses = launchAddresses
    // Any other Mac starts with itself alone, by the name its owner gave it, and adds the machines it finds.
    let macs = !isOwnFleet ? [Machine(name: here.compactMap { $0 }.first ?? "This Mac", url: URL(string: "http://127.0.0.1:4790/status")!)]
        : ownFleet.map { name in
        here.contains(name)
            ? Machine(name: name, url: URL(string: "http://127.0.0.1:4790/status")!, server: name == "m1-server")
            : Machine(name: name, url: URL(string: "http://\(addresses[name] ?? name):4791/status")!, ssh: name, lan: name == "m1-server" ? "m1-server-lan" : nil,
                      sleeps: name != "m1-server", server: name == "m1-server")
    }
    // After the Macs, the Linux machines and Windows PCs whose helper has answered this Mac before (`Fleet.discover` finds them).
    let kept = { (key: String) in (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { name in name != piName && !macs.contains { $0.name == name } } }
    return macs + kept(linuxKey).map { helperMachine($0, address: addresses[$0], system: "linux") }
        + kept(windowsKey).map { helperMachine($0, address: addresses[$0], system: "windows") }
}()

/// The three Macs Fleet was first written for, each of which lists all three with what is known of each (which one is a
/// server, which sleeps, which has a second way in over its own network), and the Raspberry Pi beside them. Fleet on
/// any other Mac lists none of them.
let ownFleet = ["m1-server", "mini", "m5-macbook"]
let isOwnFleet: Bool = {
    if showsSamples { return false }
    let here = [SCDynamicStoreCopyComputerName(nil, nil) as String?, SCDynamicStoreCopyLocalHostName(nil) as String?]
    return ownFleet.contains { here.contains($0) }
}()

/// `--samples`: the four made-up computers of Shared/Samples.swift (iOS/Samples) in place of any real one, answering
/// from the app itself, with no Pi, nothing read from this Mac's Tailscale and one made-up iPhone paired, for pictures of
/// Fleet that show nobody's own computers (the site's). What is sent to them is acted out in the app and goes nowhere.
let showsSamples = CommandLine.arguments.contains("--samples")

/// Where the names of the Linux machines and Windows PCs with Fleet's helper are kept, once one has answered this Mac.
let linuxKey = "linuxMachines"
let windowsKey = "windowsMachines"

/// A Linux machine or Windows PC with Fleet's helper (helper/), asked at its Tailscale address on port 4791, where the
/// helper answers by itself, and reached over ssh by its name on the tailnet (a Windows PC with OpenSSH's server on).
/// Always on, as a server is: not answering is worth a warning.
func helperMachine(_ name: String, address: String?, system: String) -> Machine {
    Machine(name: name, url: URL(string: "http://\(address ?? name):4791/status")!, ssh: name, server: true, system: system)
}

/// What this Mac's Tailscale said when the app started, and each device's address in it, for the Macs and the Pi alike.
let launchTailnet = readTailnet(saved: savedTailnet)
let launchAddresses = launchTailnet.addresses

/// The Raspberry Pi beside m1-server, by its name on the tailnet and in `~/.ssh/config`. Its watcher
/// (pi/fleet-watch.py) answers on the port the other Macs' helpers do, on its Tailscale address only, with the Pi's own
/// health and the Time Machine drive plugged into it.
let piName = "raspberrypi"

/// ssh to the Pi: the `pi` entry in `~/.ssh/config`, pointed at the Pi's Tailscale address while that is known. The
/// entry names the Pi `raspberrypi`, which a Mac whose Tailscale DNS is off cannot look up (mini, 2026-12-09: the name
/// went to a public address and ssh found no route).
var piSSH: String {
    guard let host = watcherURL?.host, host != piName, watcherURL?.isFileURL == false else { return "pi" }
    return "-o HostName=\(host) pi"
}

/// Where the Pi's watcher is asked: its Tailscale address, as for the Macs, or its name while Tailscale does not list
/// it. `--pi FILE` reads a saved answer in its place. With a saved Mac status (`--status`, `--dump FILE`) and no
/// `--pi`, there is no Pi.
var watcherURL: URL? = {
    let arguments = CommandLine.arguments
    if let flag = arguments.firstIndex(of: "--pi"), let file = arguments.dropFirst(flag + 1).first { return URL(fileURLWithPath: file) }
    if arguments.contains("--status") || !isOwnFleet { return nil }
    if let flag = arguments.firstIndex(of: "--dump"), let next = arguments.dropFirst(flag + 1).first, !next.hasPrefix("-") { return nil }
    return URL(string: "http://\(launchAddresses[piName] ?? piName):4791/status")
}()

/// Points each other Mac, and the Pi, at the address Tailscale now lists for it: one asked by name until Tailscale listed
/// it, and one whose address has changed since (a device added to the tailnet again gets a new one), which until
/// 2026-12-23 went on being asked at the old address until Fleet restarted. One Tailscale does not list keeps what it
/// has. Says whether one changed.
func readdress(from addresses: [String: String]) -> Bool {
    var changed = false
    for index in machines.indices where machines[index].ssh != nil {
        guard let address = addresses[machines[index].name], machines[index].url.host != address else { continue }
        machines[index].url = URL(string: "http://\(address):4791/status")!
        changed = true
    }
    if let url = watcherURL, !url.isFileURL, let address = addresses[piName], url.host != address {
        watcherURL = URL(string: "http://\(address):4791/status")
        changed = true
    }
    return changed
}

// MARK: This Mac on the tailnet

/// What this Mac's own Tailscale says: whether this Mac is on the tailnet at all, and what the tailnet says of each other
/// device. Read when the app starts and again each time the Macs are asked (`Fleet.refresh`), so that a Mac that does
/// not answer can be told apart from this Mac being off the tailnet. Until 0.4.6 it was read only while a Mac was missing
/// from it, and with Tailscale off on this Mac every other Mac read "not answering" and warned (Chetan, 2026-12-12).
nonisolated struct Tailnet: Sendable {
    /// This Mac's own side of it.
    nonisolated enum Here: Sendable, Equatable {
        case connected      // running, and in touch with Tailscale's servers
        case noNetwork      // no network at all: Wi-Fi off and no cable
        case absent         // no Tailscale on this Mac
        case notRunning     // its tool reached no Tailscale: the app quit, or its daemon not running
        case stopped        // switched off ("Stopped")
        case signedOut      // waiting for a sign-in, or for an admin to approve this Mac
        case starting       // on its way up
        case disconnected   // running, and out of touch with Tailscale's servers
        case unknown        // its tool did not answer within 3 seconds, or said something unreadable

        /// Off the tailnet for certain: nothing here reaches another device through it.
        var off: Bool { [.noNetwork, .absent, .stopped, .signedOut].contains(self) }
        /// Perhaps off: Tailscale could not be asked, is still starting, or is out of touch with its servers, any of
        /// which may leave the tunnel up. Counted as off only while no other machine answers and one does not.
        var maybeOff: Bool { [.notRunning, .starting, .disconnected].contains(self) }
    }

    nonisolated struct Peer: Sendable {
        var online: Bool        // in touch with Tailscale's servers
        var expired: Bool       // its key expired: it must sign in again
        var lastSeen: Date?     // while offline, when Tailscale's servers last heard from it
        var address: String?    // its Tailscale IPv4 address
        var os: String? = nil   // "macOS", "linux", "windows", "iOS": which may run a helper
    }

    var here: Here
    var peers: [String: Peer] = [:]     // by the first part of its DNS name, and by its host name, in lower case
    var health: [String] = []          // Tailscale's own words for what is wrong, if anything

    /// Each device's Tailscale address by its name.
    var addresses: [String: String] { peers.compactMapValues(\.address) }
}

/// `--tailnet FILE`: a saved answer of Tailscale's in place of this Mac's own (see the top of this file).
let savedTailnet: String? = CommandLine.arguments.firstIndex(of: "--tailnet").flatMap { CommandLine.arguments.dropFirst($0 + 1).first }

/// Whether this Mac's Tailscale is asked at all: not while a saved status stands in for the Macs (`--status FILE`,
/// `--dump FILE`), whose own `tailnet` then says whether Tailscale is off, unless `--tailnet` gives a saved answer too.
let readsTailnet: Bool = {
    let arguments = CommandLine.arguments
    if showsSamples { return false }
    if savedTailnet != nil { return true }
    if arguments.contains("--status") { return false }
    if let flag = arguments.firstIndex(of: "--dump"), let next = arguments.dropFirst(flag + 1).first, !next.hasPrefix("-") { return false }
    return true
}()

/// What this Mac's Tailscale says, from Tailscale's own tool: the app's on m5-macbook, Homebrew's on m1-server and mini.
/// At login on mini on 2026-12-04 the app started 7 seconds after Tailscale and found no Macs in it; a Mac missing from it
/// is asked by name until it is listed.
nonisolated func readTailnet(saved: String? = nil) -> Tailnet {
    if saved == "offline" || (saved == nil && !hasNetwork()) { return Tailnet(here: .noNetwork) }
    if let saved {
        guard let data = FileManager.default.contents(atPath: saved) else { return Tailnet(here: .notRunning) }
        return parseTailnet(data) ?? Tailnet(here: .unknown)
    }
    guard let tool = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale"]
        .first(where: FileManager.default.isExecutableFile(atPath:)) else { return Tailnet(here: .absent) }
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = ["status", "--json"]
    process.environment = ["TAILSCALE_BE_CLI": "1"]     // started without a terminal, the app's binary takes itself for the app
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return Tailnet(here: .unknown) }
    // A Tailscale that does not answer must not hold up the menu: after 3 seconds the Macs are asked by name.
    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if let read = parseTailnet(data) { return read }
    // With --json the tool prints its status whatever the state, so a refusal is a Tailscale it could not reach.
    return Tailnet(here: process.terminationReason == .exit && process.terminationStatus != 0 ? .notRunning : .unknown)
}

/// Whether this Mac has a network: macOS keeps a global route while any connection has one.
nonisolated func hasNetwork() -> Bool {
    ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"].contains { SCDynamicStoreCopyValue(nil, $0 as CFString) != nil }
}

/// `tailscale status --json`: BackendState for this Mac, Self.Online for whether it is in touch with Tailscale's servers,
/// and each peer's name, address, Online, Expired and LastSeen.
nonisolated func parseTailnet(_ data: Data) -> Tailnet? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let state = root["BackendState"] as? String else { return nil }
    let here: Tailnet.Here = switch state {
    case "Running": ((root["Self"] as? [String: Any])?["Online"] as? Bool) == false ? .disconnected : .connected
    case "Stopped": .stopped
    case "NeedsLogin", "NeedsMachineAuth": .signedOut
    case "Starting", "NoState": .starting
    default: .unknown
    }
    // Where two devices could have one name, the device it is: one known by the first part of its DNS name before one
    // known by its host name (only the DNS name is kept unique on a tailnet: a second "mini" is "mini-1"), one on this
    // tailnet before one shared into it, then the one online, then the one seen last. The list is in no set order, and
    // until 2026-12-23 whichever came first took the name.
    var claims: [String: (rank: [Double], peer: Tailnet.Peer)] = [:]
    let ours = (root["MagicDNSSuffix"] as? String)?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    for peer in ((root["Peer"] as? [String: [String: Any]]) ?? [:]).values {
        let found = Tailnet.Peer(online: peer["Online"] as? Bool == true, expired: peer["Expired"] as? Bool == true,
                                 lastSeen: (peer["LastSeen"] as? String).flatMap(tailscaleTime),
                                 address: (peer["TailscaleIPs"] as? [String])?.first { $0.contains(".") }, os: peer["OS"] as? String)
        let dns = (peer["DNSName"] as? String)?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let label = dns?.split(separator: ".").first.map(String.init)
        let host = (peer["HostName"] as? String).flatMap { $0 == "localhost" ? nil : $0.lowercased() }
        let onThisTailnet: Double = ours.map { dns?.hasSuffix("." + $0) == true } == true ? 1 : 0
        let standing = [onThisTailnet, found.online ? 1 : 0, found.lastSeen?.timeIntervalSince1970 ?? 0]
        for (name, byDNS) in [(label, 1.0), (host, 0.0)] {
            guard let name else { continue }
            let rank = [byDNS] + standing
            if claims[name].map({ $0.rank.lexicographicallyPrecedes(rank) }) ?? true { claims[name] = (rank, found) }
        }
    }
    return Tailnet(here: here, peers: claims.mapValues { $0.peer }, health: root["Health"] as? [String] ?? [])
}

/// A time as Tailscale writes it, RFC 3339 with up to nine digits of a second, which ISO8601DateFormatter does not read:
/// the fraction goes. Go's zero time, for never, is nil.
nonisolated func tailscaleTime(_ text: String) -> Date? {
    guard let time = ISO8601DateFormatter().date(from: text.replacing(/\.\d+/, with: "")), time.timeIntervalSince1970 > 0 else { return nil }
    return time
}

/// Why another Mac, or the Pi, does not answer, as far as this Mac's Tailscale can tell.
enum Silence: Equatable {
    case cutOff(Tailnet.Here)   // this Mac is off the tailnet: nothing can be said of the other machine
    case serviceDown            // online on the tailnet: the machine is up, and its helper or watcher is not
    case offline(since: Date?)  // the tailnet lists it offline: asleep, off, or its own Tailscale off
    case expired                // its Tailscale key expired
    case missing                // not on this Mac's tailnet at all
    case unknown                // this Mac's Tailscale could not say

    var isCutOff: Bool { if case .cutOff = self { true } else { false } }
    /// Whether nothing on the tailnet reaches it: its own Tailscale is off or signed out. Open Terminal and Share Screen
    /// cannot get there (the Pi's page offered Open Terminal for a Pi offline for 8 days, 2026-12-23).
    var noRoute: Bool { switch self { case .offline, .expired: true; default: false } }

    /// Whether it is no warning: this Mac off the tailnet, or a Mac that is often asleep or away gone quiet, but not one
    /// that is up with its helper down.
    func expected(sleeps: Bool) -> Bool { isCutOff || (sleeps && self != .serviceDown) }

    /// Shorter still, for the menu and a card too narrow for `word`: "helper down" (m1-server's card a third of a 940-point
    /// window had room for its name alone beside "helper not answering", 2026-12-12, and the menu cut it to "helper not
    /// answeri…" beside a longer name, 2026-12-23).
    func shortWord(_ service: String, now: Date = Date()) -> String { self == .serviceDown ? "\(service) down" : word(service, now: now) }

    /// Short, for a card and a page: "helper not answering", "offline 8 days", "out of reach". How long it has been offline
    /// where Tailscale says since when: "offline" alone did not say whether the Pi had been gone a minute or, as it had, 8
    /// days (2026-12-23).
    func word(_ service: String, now: Date = Date()) -> String {
        switch self {
        case .cutOff: "out of reach"
        case .serviceDown: "\(service) not answering"
        case .offline(let since): since.flatMap { now.timeIntervalSince($0) >= 60 ? "offline \(span(now.timeIntervalSince($0)))" : nil } ?? "offline"
        case .expired: "key expired"
        case .missing: "not on tailnet"
        case .unknown: "not answering"
        }
    }

    /// The same as a sentence, for a tooltip and the page of a machine that does not answer. A name that starts with "the"
    /// ("the Raspberry Pi") gets its capital where it starts the sentence.
    func sentence(_ name: String, _ service: String) -> String {
        let said = said(name, service)
        return said.hasPrefix("the ") ? "T" + said.dropFirst() : said
    }

    private func said(_ name: String, _ service: String) -> String {
        switch self {
        case .cutOff(let here): "\(here.sentence), so Fleet cannot reach \(name) from here."
        case .serviceDown: "\(name) is online on the tailnet, but its \(service) is not answering."
        // The day kept on one line ("Dec" ended one line of the Pi's page and "15" began the next, 2026-12-23), and how long ago.
        case .offline(let since): "Tailscale lists \(name) as offline"
            + (since.map { " since \(dayOrTime($0).replacingOccurrences(of: " ", with: "\u{00A0}")), \(ago($0))" } ?? "")
            + ": asleep, off, or its own Tailscale is off."
        case .expired: "\(name)'s Tailscale key has expired: it must sign in to Tailscale again."
        case .missing: "This Mac's Tailscale does not list \(name): it is not on this tailnet."
        case .unknown: "\(name) is not answering."
        }
    }
}

extension Tailnet.Here {
    /// "Tailscale is off on this Mac", for the window's banner and a silent machine's tooltip.
    var sentence: String {
        switch self {
        case .noNetwork: "This Mac has no network"
        case .absent: "Tailscale is not installed on this Mac"
        case .notRunning: "Tailscale is not running on this Mac"
        case .stopped: "Tailscale is off on this Mac"
        case .signedOut: "Tailscale is signed out on this Mac"
        case .starting: "Tailscale is still starting on this Mac"
        case .disconnected: "Tailscale on this Mac cannot reach its servers"
        case .connected, .unknown: "This Mac is on the tailnet"
        }
    }
}

/// What this Mac's Tailscale says of the machines that do not answer: whether this Mac is itself off the tailnet, and if
/// not, what the tailnet says of each.
struct Reach {
    var tailnet: Tailnet?
    /// Set while this Mac is off the tailnet: then a machine that does not answer is no sign of anything wrong with it.
    private(set) var cutOff: Tailnet.Here?

    /// `answered`: whether another machine answered; `failed`: whether one did not. With nothing failing there is nothing
    /// to be cut off from: a new Mac with no Tailscale, alone or with computers found on its Wi‑Fi, was told in red to
    /// install Tailscale, which Fleet on the home network does not need (seen on clean Macs, 2026-12-29).
    init(tailnet: Tailnet?, answered: Bool, failed: Bool) {
        self.tailnet = tailnet
        guard let here = tailnet?.here, failed else { return }
        if here.off || (here.maybeOff && !answered) { cutOff = here }
    }

    init(tailnet: Tailnet?, fetched: [(Machine, Fetched)], pi: PiState?) {
        let others = fetched.filter { $0.0.ssh != nil }.map(\.1)
        let answered = others.contains { if case .status = $0 { true } else if case .watcher = $0 { true } else { false } } || pi?.answering == true
        let failed = others.contains { if case .failed = $0 { true } else { false } } || pi?.failure != nil
        self.init(tailnet: tailnet, answered: answered, failed: failed)
    }

    /// This Mac's own helper not answering is the helper alone: the Mac is up, since Fleet runs on it.
    func silence(of machine: Machine) -> Silence { machine.ssh == nil ? .serviceDown : silence(of: machine.name) }

    func silence(of name: String) -> Silence {
        if let cutOff { return .cutOff(cutOff) }
        // A Tailscale out of touch with its servers holds an old list.
        guard let tailnet, tailnet.here == .connected else { return .unknown }
        guard let peer = tailnet.peers[name.lowercased()] else { return tailnet.peers.isEmpty ? .unknown : .missing }
        if peer.expired { return .expired }
        return peer.online ? .serviceDown : .offline(since: peer.lastSeen)
    }
}

extension Machine {
    /// Where the browser and Screen Sharing reach another Mac: its Tailscale address, as for its helper. Nil for this Mac.
    var address: String? { ssh == nil ? nil : url.host }
}

extension Action {
    /// The icon drawn before a row that does this.
    var symbol: String {
        switch self {
        case .awake(_, let minutes): minutes == nil ? "cup.and.saucer.fill" : "cup.and.saucer"
        case .open: "arrow.up.forward.square"
        case .claude: "bubble.left"
        case .terminal: "terminal"
        case .run: "bolt"
        case .curves: "slider.horizontal.3"
        case .page: "macwindow"
        case .wake: "sunrise"
        case .key: "key"
        case .forgetPhone: "xmark.circle"
        case .helperSettings: "gearshape"
        case .restartFromPhones(let on): on ? "restart" : "nosign"
        case .pairing(let open): open ? "iphone.radiowaves.left.and.right" : "xmark.circle"
        case .hide: "eye.slash"
        case .unhide: "eye"
        case .window: "macwindow"
        case .login: SMAppService.mainApp.status == .enabled ? "checkmark.circle" : "circle"
        case .quit: "power"
        }
    }
}

/// Text as one word for a shell.
func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// Cooler's root script does the switching, and its sudo rule lets an admin run it without a
/// password; it prints why when it refuses.
let applyProfile = "sudo -n '/Library/Application Support/Cooler/apply-profile'"

/// A command that switches a Mac's fans, run there: over ssh for another Mac. A curve goes in on standard input.
func fanCommand(_ machine: Machine, _ script: String, curve: FanProfile? = nil) -> String {
    // In braces here, so a curve piped in reaches every command of the script and not only its first.
    let there = machine.ssh.map { "ssh -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes \($0) \(quoted(script))" } ?? "{ \(script); }"
    return curve.map { "print -r -- \(quoted($0.edit)) | \(there)" } ?? there
}

/// Applies a curve from the editor and keeps it as that Mac's Custom profile, only once Cooler has taken it.
func customCommand(_ machine: Machine, _ curve: FanProfile) -> String {
    fanCommand(machine, """
        f="$HOME/Library/Application Support/Cooler/custom.json"; mkdir -p "$(dirname "$f")" && cat > "$f.new" && \(applyProfile) curve < "$f.new" && mv "$f.new" "$f" || { rm -f "$f.new"; exit 1; }
        """, curve: curve)
}

/// The rows that switch a Mac's fans, then the way into the curve editor.
func fanChoices(_ cooling: Status.Cooling, current: String, on machine: Machine) -> [Row] {
    func row(_ name: String, _ command: String) -> Row {
        Row(title: name, symbol: name == current ? "checkmark.circle" : "circle", action: .run("Fan Profile: \(name)", command: command))
    }
    var rows = [row("Automatic", fanCommand(machine, "\(applyProfile) automatic"))]
    rows += (fanProfiles + [cooling.saved].compactMap { $0 }).map { row($0.name, fanCommand(machine, "\(applyProfile) curve", curve: $0)) }
    return rows + [.separator, Row(title: "Edit Curve…", action: .curves(machine))]
}

func place(_ machine: Machine) -> String {
    guard let ssh = machine.ssh else { return "this Mac (\(machine.name))" }
    return "\(machine.name), working over ssh from this Mac (ssh \(ssh))"
}

/// Where a Mac keeps the key its helper's commands need (see the README's *fleetd*).
let keyFile = "Library/Application Support/Fleet/key"

/// The key this Mac made for the helpers (Copy iPhone Key), which every helper that takes commands holds. Nil until made.
func helperKey() -> String? {
    let key = (try? String(contentsOfFile: NSHomeDirectory() + "/" + keyFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return key.utf8.count >= 32 ? key : nil
}

/// Makes this Mac's key if it has none, then saves it on each other Mac, so all hold the one the
/// iPhone is given. The key goes over ssh on standard input and is on no command line.
let keyCommand: String = {
    let save = #"umask 077; f="$HOME/\#(keyFile)"; mkdir -p "${f%/*}" && cat > "$f.new" && mv "$f.new" "$f""#
    return #"""
        f="$HOME/\#(keyFile)"
        if [[ $(tr -d '[:space:]' 2>/dev/null < "$f" | wc -c) -lt 32 ]]; then
          mkdir -p "${f:h}" && (umask 077; head -c 32 /dev/urandom | xxd -p -c 64 > "$f") || exit 1
        fi
        chmod 600 "$f"; missed=()
        for mac in \#(machines.filter(\.isMac).compactMap(\.ssh).joined(separator: " ")); do
          ssh -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes $mac \#(quoted(save)) < "$f" || missed+=($mac)
        done
        (( $#missed == 0 )) || { print "The key was copied, but not saved on ${(j:, :)missed}. Choose Copy iPhone Key again on this Mac once it answers."; exit 1 }
        """#
}()

let syncPrompt = """
    Make the assistant setup the same on m5-macbook, mini and m1-server.

    First run ~/tools/instruction-check/check.sh and chezmoi status here, then compare rules files, Claude and Codex settings, hooks, plugins, MCP servers and skills on the other two over ssh. Show me every difference as a table before changing anything.

    m5-macbook's version wins; merge lists such as allow rules. Skip machine-specific items: device IDs, simulator approvals, window state, scheduled tasks, and the xcode-remote server and hook on the mini.

    Don't change security settings, sign-ins or keys. List those for me to apply with sync-security-settings.py.
    """

/// An interactive login shell, so brew is on the path and a shell wrapper around it applies.
/// The first line says which Mac is being upgraded: the Terminal window is always on this one.
/// A command for a Terminal window, run on `machine` through a login shell so Homebrew's and
/// Docker's tools are found. The window always opens on this Mac, so its first line says where the command runs.
func onMac(_ machine: Machine, _ command: String) -> String {
    let shell = machine.isMac ? "zsh -lic '\(command)'" : "sh -lc '\(command)'"     // a Linux machine may have no zsh
    guard let ssh = machine.ssh else { return "print 'On this Mac (\(machine.name))'\n\(shell)" }
    return "print 'On \(machine.name), over ssh from this Mac'\nssh -t \(ssh) \"\(shell)\""
}

/// The same for a command the app runs by itself (`Action.run`): nothing to read a first line, and
/// ssh may not ask for anything, since there is nobody to answer.
func quietly(_ machine: Machine, _ command: String) -> String {
    let shell = machine.isMac ? "zsh -lic '\(command)'" : "sh -lc '\(command)'"
    guard let ssh = machine.ssh else { return shell }
    // Without the port forwards of an interactive session, whose warnings would land in the failure alert.
    return "ssh -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes \(ssh) \"\(shell)\""
}

/// `readings` and what can be done to the Mac: the quick icons, the other actions and the fan profile's choices.
func details(_ status: Status, on machine: Machine, now: Date) -> Details {
    var groups = readings(status, on: machine, now: now)
    let kept = status.awake.fleet, backup = status.timeMachine

    if let ssh = machine.ssh {
        if machine.isMac {
            groups.quick.append(Row(title: "Share Screen", symbol: "rectangle.on.rectangle", action: .open(URL(string: "vnc://\(machine.address ?? ssh)")!)))
        }
        groups.quick.append(Row(title: "Open Terminal", action: .terminal(command: "ssh \(ssh)")))
    }
    if let kept {
        groups.quick.append(kept.on
            ? Row(title: "Stop Keeping Awake", action: .awake(machine, minutes: nil))
            : Row(title: "Keep Awake", symbol: "cup.and.saucer", children: [
                Row(title: "Keep Awake", action: .awake(machine, minutes: 0)),
                Row(title: "Keep Awake for 2 Hours", action: .awake(machine, minutes: 120))]))
    }
    // The rest is upkeep, in the window's Maintenance menu and the menu's Maintenance submenu (2026-12-30: nine buttons of
    // one weight, Back Up Now beside Share Screen, ran to three ragged rows on m1-server's page).
    if backup.automatic == true {
        groups.actions.append(Row(title: "Back Up Now", symbol: "clock.arrow.circlepath", action: .run("Back Up Now", command: quietly(machine, "tmutil startbackup"))))
    }
    if let cooling = status.cooling, cooling.state == "ok", cooling.switchable == true {
        let current = fanProfile(cooling)
        groups.fan = Row(title: "Fan Profile", value: current, note: cooling.reason, symbol: "fan", children: fanChoices(cooling, current: current, on: machine))
    }
    if let installer = status.cooling?.install {
        // In a Terminal window: the installer runs as root, and sudo asks for the password there. An update goes in the fan
        // menu, under the profiles it serves, where there is one; else, as the first install, with the upkeep.
        let command = "sudo \(quoted(installer))"
        let row = Row(title: status.cooling?.state == "none" ? "Install Fan Control…" : "Update Fan Control…", symbol: "fan",
                      action: .terminal(command: machine.ssh.map { "print 'On \(machine.name), over ssh from this Mac'\nssh -t \($0) \(quoted(command))" } ?? command))
        if groups.fan != nil { groups.fan?.children.append(row) } else { groups.actions.append(row) }
    }
    for stopped in status.containers.items ?? [] where !stopped.running {
        groups.actions.append(Row(title: "Start \(stopped.name)", symbol: "play", action: .run("Start \(stopped.name)", command: quietly(machine, "docker start \(stopped.name)"))))
    }
    groups.actions.append(Row(title: "Clean Up Disk…", action: .claude(prompt: cleanUpPrompt(place(machine), system: machine.system))))
    groups.actions.append(Row(title: "Free Up Memory…", action: .claude(prompt: memoryPrompt(place(machine)))))
    if let outdated = status.brew.outdated, outdated > 0 {
        groups.actions.append(Row(title: "Upgrade \(outdated) Brew Package\(outdated == 1 ? "" : "s")",
                                  note: status.brew.names?.joined(separator: ", "),
                                  action: .terminal(command: onMac(machine, "brew update && brew upgrade"))))
    }
    // A Linux machine's updates, in a Terminal window, where sudo asks for the password and the package manager asks to go on.
    if let updates = status.updates, let count = updates.count, count > 0,
       let upgrade = ["apt": "sudo apt-get update && sudo apt-get upgrade", "dnf": "sudo dnf upgrade"][updates.manager ?? ""] {
        groups.actions.append(Row(title: "Upgrade \(count) Package\(count == 1 ? "" : "s")", note: updates.names?.joined(separator: ", "),
                                  action: .terminal(command: onMac(machine, upgrade))))
    }
    return groups
}

// In a Terminal window, not by the app: when Tailscale wants a sign-in it prints a link and waits. The app's tool where
// there is the app (m5-macbook), else Homebrew's (m1-server and mini), which the command before 0.4.6 did not try. No
// dollar sign or quote in it, since it goes inside both.
let tailscaleUp = "if [[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then TAILSCALE_BE_CLI=1 /Applications/Tailscale.app/Contents/MacOS/Tailscale up; "
    + "else /opt/homebrew/bin/tailscale up; fi && print connected"

/// The warning at the top of the menu while this Mac is off the tailnet, in place of one for each machine that does not
/// answer: what is wrong here, and what puts it back where Fleet can.
func hereRow(_ here: Tailnet.Here, health: [String] = []) -> Row {
    let terminal = Action.terminal(command: "print 'On this Mac'\nzsh -lic '\(tailscaleUp)'")
    let app = URL(fileURLWithPath: "/Applications/Tailscale.app")
    let note = ([here.sentence + "."] + health).joined(separator: "\n")
    switch here {
    case .stopped:
        return Row(title: "Connect Tailscale", value: "off on this Mac", level: .bad, dot: .bad, note: note, action: terminal)
    case .signedOut:
        // "signed out", short enough to leave the title whole: beside "signed out here" it read "Sign In to Tailsc…" (2026-12-23).
        return Row(title: "Sign In to Tailscale", value: "signed out", level: .bad, dot: .bad, note: note, action: terminal)
    case .notRunning:
        // Homebrew's daemon is started as root, which Fleet does not guess at.
        let open = FileManager.default.fileExists(atPath: app.path)
        return Row(title: open ? "Open Tailscale" : "Tailscale", value: "not running here", level: .bad, dot: .bad, note: note,
                   action: open ? .open(app) : nil)
    case .noNetwork:
        // Named for what it opens, as the window's banner makes a button of it: "No Network" named a state (2026-12-23).
        return Row(title: "Network Settings", value: "no network", level: .bad, dot: .bad, note: note,
                   action: URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension").map { Action.open($0) })
    case .absent:
        return Row(title: "Install Tailscale", value: "not on this Mac", level: .bad, dot: .bad, note: note,
                   action: URL(string: "https://tailscale.com/download/mac").map { Action.open($0) })
    case .starting:
        return Row(title: "Tailscale", value: "starting here", level: .bad, dot: .bad, note: note)
    case .disconnected, .connected, .unknown:
        return Row(title: "Tailscale", value: "offline on this Mac", level: .bad, dot: .bad, note: note)
    }
}

// MARK: Waking a sleeping Mac

/// What waking each Mac takes, by name: the hardware address ("mac") of the connection it last
/// answered on and the network that was ("subnet"), with that connection's interface and address
/// so a change is noticed. Kept in this Mac's preferences.
func links() -> [String: [String: String]] {
    UserDefaults.standard.dictionary(forKey: "links") as? [String: [String: String]] ?? [:]
}

/// Remembers another Mac's hardware address while it answers. macOS shows that address only to its
/// own tools, so `ifconfig` is asked over ssh: once, and again when the Mac's connection changes.
@MainActor var learning: Set<String> = []
@MainActor func learnLink(of machine: Machine, from status: Status) {
    guard machine.isMac, let ssh = machine.ssh, let network = status.network, let interface = network.interface,
          let address = network.address, let subnet = network.subnet,
          interface.allSatisfy({ $0.isLetter || $0.isNumber }), !learning.contains(machine.name) else { return }
    let known = links()[machine.name]
    guard known?["interface"] != interface || known?["address"] != address else { return }
    learning.insert(machine.name)
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    process.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ClearAllForwardings=yes", ssh, "/sbin/ifconfig \(interface)"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { _ in
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let mac = said.firstMatch(of: /ether ([0-9a-f:]{17})/).map { String($0.1) }
        DispatchQueue.main.async {
            learning.remove(machine.name)
            guard let mac else { return }
            var all = links()
            all[machine.name] = ["mac": mac, "subnet": subnet, "interface": interface, "address": address]
            UserDefaults.standard.set(all, forKey: "links")
        }
    }
    do { try process.run() } catch { learning.remove(machine.name) }
}

/// Where each other machine's helper answers on its home network, and the fingerprint of the certificate it shows there,
/// by the machine's name: `["host": "192.168.1.20", "port": "4792", "cert": …]`, from its answers over Tailscale (helpers
/// 0.4.10 on). It is asked there too, so a machine at home answers while Tailscale is off on either side.
func homeWays() -> [String: [String: String]] {
    UserDefaults.standard.dictionary(forKey: "homeWays") as? [String: [String: String]] ?? [:]
}

/// Another machine as asked on its home network's port (https), which checks the certificate kept for it before the key
/// goes, while one is known.
func homeWay(of machine: Machine) -> Machine? {
    guard machine.ssh != nil, let way = homeWays()[machine.name], let host = way["host"], let port = way["port"], way["cert"] != nil,
          let url = URL(string: "https://\(host.contains(":") ? "[\(host)]" : host):\(port)/status") else { return nil }
    var home = machine
    home.url = url
    return home
}

/// Takes the home network's address and certificate an answer over Tailscale gives. One that came over the home network
/// changes nothing: the address that answered stays, though the helper names another (a Mac on Wi‑Fi and Ethernet both).
/// A machine whose address is on no home network (a server's, on the open internet) has no home way.
@MainActor func learnHomeWay(of machine: Machine, from status: Status, overHome: Bool) {
    guard machine.ssh != nil, !overHome, let lan = status.lan, let host = status.network?.address, isHomeAddress(host) else { return }
    let way = ["host": host, "port": String(lan.port), "cert": lan.fingerprint]
    var all = homeWays()
    guard all[machine.name] != way else { return }
    all[machine.name] = way
    UserDefaults.standard.set(all, forKey: "homeWays")
    pinHomeWays()
}

/// Asks a machine for its status, with the key: another one whose home network is known, there and by Tailscale at once,
/// its answer there taken first (`fetchFirst`). Says whether the answer came over the home network. `wasHome`: its last did.
func askWays(_ machine: Machine, wasHome: Bool = false) async -> (Fetched, home: Bool) {
    let key = helperKey()
    guard let way = homeWay(of: machine) else { return (await fetch(machine, key: key), false) }
    let (answer, which) = await fetchFirst([(way, true), (machine, false)], key: key, last: wasHome ? 0 : 1)
    return (answer, which == 0)
}

/// Tells the helpers' sessions which certificate each home way must show (`Pins`).
func pinHomeWays() {
    Pins.shared.set(Dictionary(homeWays().values.compactMap { way in
        way["host"].flatMap { host in way["port"].flatMap { port in way["cert"].map { ("\(host):\(port)", $0) } } }
    }) { first, _ in first })
}

/// Offered for a Mac that is not answering when its hardware address is remembered and a Mac that
/// does answer is on the network it was last on: only from there can the wake packet reach it.
func wakeRow(_ machine: Machine, among fetched: [(Machine, Fetched)], why: Silence) -> Row? {
    // Online and silent is a helper that is down, not a Mac that is asleep.
    guard why != .serviceDown,
          let link = links()[machine.name], let mac = link["mac"], let subnet = link["subnet"] else { return nil }
    let near = fetched.compactMap { other, result -> Machine? in
        if case .status(let status) = result, status.network?.subnet == subnet { other } else { nil }
    }
    guard !near.isEmpty else { return nil }
    // Another Mac first: sent from here, macOS may first ask to let Fleet onto the local network.
    let senders = near.filter { $0.ssh != nil }.map {
        "ssh -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes \($0.ssh!) '/Applications/Fleet.app/Contents/Helpers/fleetd --wake \(mac)'"
    } + near.filter { $0.ssh == nil }.map { _ in "\(quoted(Bundle.main.bundlePath + "/Contents/Helpers/fleetd")) --wake \(mac)" }
    return Row(title: "Wake", action: .wake(machine.name, command: senders.joined(separator: " || ")))
}

/// What can still be done to another Mac that did not answer, by what this Mac's Tailscale says about it.
func reachRows(_ machine: Machine, why: Silence) -> [Row] {
    guard let ssh = machine.ssh else { return [] }
    switch why {
    case .cutOff:
        // Nothing from here reaches it while this Mac is off the tailnet: the warning at the top says what to do.
        return []
    case .offline, .expired:
        // With its Tailscale off or signed out, only a route over its own network reaches it.
        guard let lan = machine.lan else { return [] }
        return [Row(title: "Reconnect Tailscale", symbol: "network",
                    action: .terminal(command: "print 'On \(machine.name), over its own network (ssh \(lan))'\nssh -t \(lan) '\(tailscaleUp)'"))]
    default:
        break
    }
    guard machine.isMac else {
        // A Linux machine's helper is a systemd service: started again as root, so in a Terminal window where sudo can ask.
        return [Row(title: "Open Terminal", action: .terminal(command: "ssh \(ssh)"))] + (why != .serviceDown ? [] : [
            Row(title: "Restart Helper", symbol: "arrow.clockwise",
                action: .terminal(command: "print 'On \(machine.name), over ssh from this Mac'\nssh -t \(ssh) 'sudo systemctl restart fleetd && echo restarted'"))])
    }
    var rows = [Row(title: "Share Screen", symbol: "rectangle.on.rectangle", action: .open(URL(string: "vnc://\(machine.address ?? ssh)")!)),
                Row(title: "Open Terminal", action: .terminal(command: "ssh \(ssh)"))]
    if why == .serviceDown {
        // The dollar sign is escaped so the user number is worked out on that Mac.
        rows.append(Row(title: "Restart Helper", symbol: "arrow.clockwise",
                        action: .run("Restart Helper", command: quietly(machine, "launchctl kickstart -k gui/\\$(id -u)/com.chetangoel.fleetd"))))
    }
    return rows
}

func dimmed(_ rows: [Row]) -> [Row] {
    rows.map { row in
        var row = row
        row.dim = true
        row.children = dimmed(row.children)
        return row
    }
}

/// The whole menu, and what the menu bar icon carries beside it.
struct Contents {
    var rows: [Row]
    var alerts: [Row]           // what needs attention; how many is shown beside the icon
    var here: Row?              // among them, first, while this Mac is off the tailnet: the window shows it as a banner
    var hidden: [Row] = []      // the warnings hidden until they are fixed (`Notices`), for the window to list on request
}

/// One Mac's containers. A running one with a port opens in the browser.
func containerRows(_ items: [Status.Container], on machine: Machine) -> [Row] {
    items.map { item in
        let up = item.running
        // Only for another Mac: here it would be a raw localhost address. 6881 is the torrent
        // port, which no browser can open.
        let port = up ? machine.address.flatMap { _ in item.ports?.first { $0 != 6881 } } : nil
        let address = port.flatMap { port in machine.address.map { "\($0):\(port)" } }
        // The port alone, which is what tells one service from another: the Mac's address is the same on every row
        // (and is a long tailnet address), so it goes in the tooltip, and the row opens it.
        let note = [address, item.status].compactMap { $0 }.joined(separator: " · ")
        // One that finished its work, or was stopped by hand and shut down cleanly, is grey and says so, not red.
        return Row(title: item.name, value: port.map { ":\($0)" } ?? (up ? "" : item.finished ? "finished" : item.state),
                   level: item.down ? .bad : nil, dot: up ? .ok : item.finished ? .off : .bad,
                   note: note.isEmpty ? nil : note,
                   extras: [Row(title: up ? "Restart" : "Start", action: .run("\(up ? "Restart" : "Start") \(item.name)", command: quietly(machine, "docker \(up ? "restart" : "start") \(item.name)"))),
                            Row(title: "Show Logs", action: .terminal(command: onMac(machine, "docker logs --tail 200 -f \(item.name)")))],
                   action: address.flatMap { URL(string: "http://\($0)") }.map { .open($0) })
    }
}

/// `pending` names the Macs asked again and not yet heard from. Their rows are dimmed. `pi` is the Raspberry Pi's
/// watcher, nil where there is none. `reach` is what this Mac's Tailscale says of the machines that do not answer.
func menuRows(_ fetched: [(Machine, Fetched)], pi: PiState? = nil, reach: Reach, pending: Set<String> = [], now: Date) -> Contents {
    var pi = pi
    pi?.why = reach.silence(of: piName)
    var alerts: [Row] = [], macs: [Row] = [], services: [Row] = [], scheduled: [Row] = []
    var afterPi: [Row] = []     // a late backup the Pi's silence explains, under the Pi's own warning
    var fan: [Row] = []         // this Mac's fan profile, on the first screen since there is no other Mac it could mean
    var containers = 0, running = 0, jobs = 0, failures = 0
    var stopped: [Row] = []
    let dockerHosts = fetched.filter { if case .status(let status) = $0.1 { status.containers.items?.isEmpty == false } else { false } }.count

    for (machine, result) in fetched {
        func mine(_ rows: [Row]) -> [Row] { pending.contains(machine.name) ? dimmed(rows) : rows }
        guard case .status(let status) = result else {
            if case .failed(let reason) = result {
                // Why, from this Mac's Tailscale. While this Mac is off the tailnet, no Mac's silence is its own fault, and
                // the one warning is the one at the top.
                let why = reach.silence(of: machine)
                let what = why.shortWord("helper", now: now)
                let expected = why.expected(sleeps: machine.sleeps)
                let note = why.sentence(machine.name, "helper") + "\n" + reason
                let key = noticeKey(machine.name, "silent")
                if !expected {
                    alerts += mine([Row(title: machine.name, value: what, level: .bad, dot: .bad, note: note, action: .page(machine.name), notice: key)])
                }
                // Grey once its warning is hidden, as for a Mac that often sleeps.
                let quiet = expected || notices.isHidden(key, level: .bad, now: now)
                macs += mine([Row(title: machine.name, value: what, dot: quiet ? .off : .bad, note: note,
                                  children: [wakeRow(machine, among: fetched, why: why)].compactMap { $0 } + reachRows(machine, why: why))])
            } else {
                macs.append(Row(title: machine.name, dot: .off))
            }
            continue
        }

        let found = blamingPi(problems(status, on: machine, now: now), on: machine, pi: pi)
        let groups = details(status, on: machine, now: now)
        // Each warning opens its Mac's page, where the reading or the container it is about is. One the Pi's silence explains
        // goes under the Pi's. In the window, what puts it right is a button at its end.
        for problem in found {
            let row = mine([Row(title: problem.subject, value: problem.detail, level: problem.level, dot: problem.level, note: problem.note,
                                action: .page(machine.name), more: problem.more, notice: noticeKey(machine.name, problem.id),
                                fixes: fixes(for: problem, in: groups))])
            if problem.kind == .backup, problem.more != nil { afterPi += row } else { alerts += row }
        }
        // From this Mac's own helper, where this Mac's Tailscale was not asked (a saved status); else `reach` says.
        if reach.tailnet == nil, machine.ssh == nil, status.tailnet?.running == false {
            alerts += mine([Row(title: "Connect Tailscale", value: "off on this Mac", level: .bad, dot: .bad,
                                action: .terminal(command: onMac(machine, tailscaleUp)))])
        }
        // This Mac's fan profile goes on the first screen, where there is no other Mac it could mean; another Mac's in its flyout.
        let ownFan = machine.ssh == nil ? [] : [groups.fan].compactMap { $0 }
        // What keeps it awake as the first and how many more: the menu is 236 points wide. The whole list is the tooltip.
        let flyout = groups.flyout.map { row in
            guard row.title == "Kept awake by" else { return row }
            var short = row
            short.value = holdersShort(holders(status))
            return short
        }
        // Its dot by the warnings it shows: one hidden until it is fixed no longer colours it.
        macs += mine([Row(title: machine.name, value: summary(status), dot: ownLevel(unhidden(found, on: machine.name, now: now), on: machine),
                          children: flyout + ownFan)])
        if machine.ssh == nil, var row = groups.fan { row.symbol = nil; fan += mine([row]) }    // no icon, to line up with the rows above it

        if let items = status.containers.items, !items.isEmpty {
            let rows = (dockerHosts > 1 ? [.header(machine.name)] : []) + containerRows(items, on: machine)
            stopped += mine(items.filter(\.down).map {
                Row(title: "Find Out Why \($0.name) Stopped…", action: .claude(prompt: stoppedPrompt($0.name, place(machine))))
            })
            services += mine(rows)
            containers += items.filter { !$0.finished }.count     // a finished one is not counted as down
            running += items.filter(\.running).count
        } else if status.containers.state == "unknown" {
            services += mine([unread("Containers on \(machine.name)", status.containers.error)])
        }

        let ofThisMac = jobRows(status, on: machine, now: now)
        scheduled += mine(ofThisMac.rows)
        jobs += ofThisMac.jobs
        failures += ofThisMac.failures
    }

    // The Pi after the Macs, its warnings after theirs.
    if let pi {
        let shown = piRow(pi, now: now)
        alerts += shown.alerts
        macs.append(shown.row)
    }
    alerts += afterPi
    // Those hidden until they are fixed are out of the menu and the count beside the icon; the window lists them on request.
    let hidden = alerts.filter { notices.isHidden($0.notice, level: $0.level, now: now) }
    alerts.removeAll { notices.isHidden($0.notice, level: $0.level, now: now) }

    // The helper Fleet started for itself, turned off in Login Items: this Mac then answers nothing, and only the person
    // can turn it on again, there.
    if helperTurnedOff {
        alerts.insert(Row(title: "Fleet's helper is off", value: "Turn On…", level: .bad, dot: .bad,
                          note: "It was turned off in System Settings, under Login Items. Without it, this Mac answers nothing.",
                          action: .helperSettings), at: 0)
    }

    // This Mac off the tailnet first: it is why nothing else answers.
    let here = reach.cutOff.map { hereRow($0, health: reach.tailnet?.health ?? []) }
    if let here { alerts.insert(here, at: 0) }

    // With Option held, each warning that can be hidden says Hide Until Fixed in place of what is wrong, as the Wi-Fi menu shows
    // more with Option. "Hide m1-server" before the warning was cut to "backup 14 days…" (2026-12-30).
    var rows = alerts.flatMap { alert -> [Row] in
        guard let key = alert.notice else { return [alert] }
        return [alert, Row(title: alert.title, value: "Hide Until Fixed", dot: alert.dot, action: .hide(key, level: alert.level ?? .warn, until: nil),
                           alternate: true)]
    }
    if !alerts.isEmpty { rows.append(.separator) }
    rows.append(.header("Machines"))
    rows += macs
    rows.append(.separator)
    if !services.isEmpty {
        let all = running == containers
        rows.append(Row(title: "Services", value: all ? "\(running) up" : "\(running) of \(containers) up", level: all ? nil : .bad,
                        children: services + (stopped.isEmpty ? [] : [.separator] + stopped), dim: services.contains { $0.dim }))
    }
    if !scheduled.isEmpty {
        rows.append(Row(title: "Scheduled jobs", value: jobCount(jobs: jobs, failures: failures), level: failures > 0 ? .warn : nil,
                        children: scheduled, dim: scheduled.contains { $0.dim }))
    }
    rows += fan
    rows += [.separator, phonesRow(pairedPhones(), restartOff: restartTurnedOffHere(), pairingUntil: pairingOpenUntil())]
    rows += [.separator] + (isOwnFleet ? [Row(title: "Sync Assistant Setup…", action: .claude(prompt: syncPrompt))] : [])
    rows += [Row(title: "Copy iPhone Key", action: .key),
             Row(title: "Open Fleet Window", action: .window), Row(title: "Open at Login", action: .login),
             Row(title: "Quit Fleet", action: .quit)]
    return Contents(rows: rows, alerts: alerts, here: here, hidden: hidden)
}

// MARK: - The Raspberry Pi

/// The Raspberry Pi as the menu and the window show it: its last answer, kept while it does not answer so the window
/// can show it greyed, why the last ask failed, and whether it has been asked again and not heard from.
struct PiState {
    var answer: Watched?            // nil until it first answers
    var answeredAt: Date?           // when that answer landed
    var failure: String?            // why the last ask failed; nil once it answers again
    var pending = false
    var why = Silence.unknown       // while it does not answer, what this Mac's Tailscale says of it (`Fleet.pi` sets it)
    /// The Mac whose Time Machine backs up to the drive on the Pi, from its last answer, kept between launches: a Pi that has
    /// not answered since Fleet opened (offline since before, as on 2026-12-23) still explains that Mac's late backup.
    var backsUp: String? = UserDefaults.standard.string(forKey: "piBacksUp")

    var pi: Status.Pi? { answer?.pi }
    var drive: Status.PiDrive? { answer?.drive }
    var answering: Bool { answer != nil && failure == nil }
    /// Its warnings while it answers, power too low first; with them, whether its notifications can go out.
    var problems: [Problem] { answering ? heard : [] }
    /// Its warnings as of its last answer, which the window shows faded with the rest of that answer while it does not
    /// answer: its page dropped them, and the readings it kept looked current (2026-12-23).
    var heard: [Problem] { pi.map { piProblems($0, drive, power: true, push: answer?.push, now: answeredAt ?? Date()) } ?? [] }
    /// Its dot: red while it does not answer, since it is always on, unless this Mac is off the tailnet; grey until it
    /// first answers; else its warnings'. A warning hidden until it is fixed (`Notices`) colours nothing, its silence included.
    var level: Level {
        if failure != nil { return why.isCutOff || notices.isHidden(noticeKey(piName, "silent"), level: .bad) ? .off : .bad }
        if answer == nil { return .off }
        let shown = unhidden(problems, on: piName)
        return shown.contains { $0.level == .bad } ? .bad : shown.isEmpty ? .ok : .warn
    }

    mutating func take(_ answer: WatcherAnswer, at time: Date = Date()) {
        switch answer {
        case .answered(let watched):
            self.answer = watched
            answeredAt = time
            failure = nil
            if let mac = watched.drive?.mac, mac != backsUp {
                backsUp = mac
                UserDefaults.standard.set(mac, forKey: "piBacksUp")
            }
        case .failed(let reason):
            failure = reason
        }
    }
}

/// A late backup on the Mac that backs up to the Raspberry Pi, while the Pi does not answer, says so: the Pi is the likely
/// cause. "m1-server backup 8 days old" and "Raspberry Pi offline" read as two problems, with nothing to tie them
/// (2026-12-23). Not while only its watcher is down, which leaves Time Machine's share on the Pi up, nor while this Mac is
/// off the tailnet, where nothing can be said of the Pi. `pi.why` must be set.
func blamingPi(_ found: [Problem], on machine: Machine, pi: PiState?) -> [Problem] {
    guard let pi, pi.failure != nil, pi.why != .serviceDown, !pi.why.isCutOff, machine.name == pi.drive?.mac ?? pi.backsUp else { return found }
    let word = if case .offline = pi.why { "offline" } else { pi.why.word("watcher") }
    return found.map { problem in
        guard problem.kind == .backup else { return problem }
        var blamed = problem
        blamed.more = "Raspberry Pi \(word)"
        blamed.note = "\(machine.name) backs up to the drive on the Raspberry Pi, which is not answering."
        return blamed
    }
}

/// The Pi's row under Machines, its readings and what can be done to it in its flyout, and its warnings for the top of
/// the menu. Its value is its temperature, and "backing up" while Time Machine writes to its drive: a battery's
/// percentage and watts, as on a Mac's row, it has none of.
func piRow(_ state: PiState, now: Date = Date()) -> (row: Row, alerts: [Row]) {
    let title = "Raspberry Pi"
    func mine(_ rows: [Row]) -> [Row] { state.pending ? dimmed(rows) : rows }
    if let failure = state.failure {
        // As for a Mac: online on the tailnet and silent is a watcher that is down, not a Pi that is off; and with this Mac
        // off the tailnet, no warning of its own.
        let what = state.why.shortWord("watcher", now: now)
        let note = state.why.sentence("the Raspberry Pi", "watcher") + "\n" + failure
        let row = Row(title: title, value: what, dot: state.level, note: note, children: piReach(state.why))
        return (mine([row])[0], state.why.isCutOff ? [] : mine([Row(title: title, value: what, level: .bad, dot: .bad, note: note, action: .page(piName),
                                                                       notice: noticeKey(piName, "silent"))]))
    }
    guard let pi = state.pi else { return (Row(title: title, dot: .off), []) }
    let value = [state.drive?.writing == nil ? nil : "backing up", pi.tempC.map { "\(Int($0.rounded())) °C" }].compactMap { $0 }.joined(separator: " · ")
    let alerts = state.problems.map { Row(title: $0.subject, value: $0.detail, level: $0.level, dot: $0.level, note: $0.note, action: .page(piName), more: $0.more,
                                          notice: noticeKey(piName, $0.id)) }
    return (mine([Row(title: title, value: value, dot: state.level, children: piFlyout(state))])[0], mine(alerts))
}

/// The Pi's flyout, kept to what is worth a glance from the menu bar: its readings without the clock and the load,
/// uptime; the SD card, the backup drive and its health, the last backup and what Time Machine is doing; its services;
/// then a terminal on it. The window's page has the rest.
func piFlyout(_ state: PiState) -> [Row] {
    guard let pi = state.pi else { return piReach(state.answering ? nil : state.why) }
    let drive = state.drive
    var rows = piReadings(pi).filter { !["Clock", "Load"].contains($0.title) }.map { piShort($0, pi) }
    if let up = pi.uptimeS { rows.append(Row(title: "Up", value: span(up))) }
    rows.append(.separator)
    if let free = pi.sdFreeGb {
        rows.append(Row(title: "SD card", value: "\(freeSpace(free)) free", level: free / max(pi.sdTotalGb ?? free, 1) < 0.1 ? .warn : nil))
    }
    if let drive {
        if var row = piDriveRow(drive) {
            // Its temperature is on Drive health, the row under it.
            if drive.fresh, drive.mounted == true, let free = drive.freeGb { row.value = "\(freeSpace(free)) free" }
            rows.append(row)
        }
        // Health always; wear, heat and USB errors only once they are worth a look.
        rows += piDriveRows(drive).filter { $0.title == "Drive health" || $0.level != nil }.map { piShort($0, pi) }
        rows += piBackupRows(drive).filter { ["Last backup", "Now"].contains($0.title) }.map { row in
            var row = row
            if row.title == "Now" {
                row.title = "Time Machine"
                // "Disconnected 1:45 AM": "Not connected since…" was cut (2026-12-09). The whole of it in the tooltip.
                if drive.macConnected == false, let gone = drive.macDisconnected {
                    row.note = row.value
                    row.value = "Disconnected \(dayOrTime(gone))"
                }
            }
            return row
        }
    }
    if let services = pi.services, !services.isEmpty {
        rows.append(.separator)
        let running = services.filter(\.active).count
        let children = services.map { piServiceRow($0, drive, push: state.answer?.push) }
        rows.append(Row(title: "Services", value: running == services.count ? "\(running) running" : "\(running) of \(services.count) running",
                        level: worstLevel(children), children: children))
    }
    rows.append(.separator)
    return rows + piReach(nil)
}

/// A reading short enough for the menu, which cuts a long value with "…": the whole of it in the tooltip. Temperature
/// without the day's peak; power as the count of dips and the last; a slowdown by its cause; Drive health without
/// SMART's name.
func piShort(_ row: Row, _ pi: Status.Pi) -> Row {
    var short = row
    switch row.title {
    case "Temperature":
        short.value = row.value.components(separatedBy: " · ")[0]
    case "Power":
        guard let count = pi.underVoltageEvents else { return row }
        let dips = "\(count) dip\(count == 1 ? "" : "s")"
        short.value = pi.underVoltageNow == true ? "Too low · \(dips)" : count == 0 ? dips : dips + (pi.underVoltageLast.map { " · last \(dayOrTime($0))" } ?? "")
    case "Throttling":
        // Not slowed now: the minutes of the day without what they cover ("0 min slowed since 2:33…" was cut, 2026-12-09).
        guard pi.slowedNow else {
            guard let slowed = pi.slowedSDay else { return row }
            short.value = Int((slowed / 60).rounded()) == 0 ? "Not slowed" : "Slowed \(piMinutes(slowed))"
            break
        }
        short.value = pi.softTempLimitNow == true || (pi.tempC ?? 0) >= 80 ? "Slowed by heat" : pi.underVoltageNow == true ? "Slowed by low power"
            : pi.throttledNow == true ? "Slowed down" : "Clock capped"
    case "Drive health":
        short.value = row.value.replacingOccurrences(of: "SMART passed", with: "Passed").replacingOccurrences(of: "SMART failed", with: "Failed")
            .replacingOccurrences(of: " media error", with: " error")
    default:
        return row
    }
    if short.value != row.value { short.note = row.value }
    return short
}

/// What can be done to the Pi from here: a terminal on it, and Restart Watcher while it is online on the tailnet and
/// its watcher is not answering; nothing while this Mac is off the tailnet, or while the Pi is offline or its key has
/// expired, when nothing on the tailnet reaches it. `why` is nil while it answers. The watcher runs as a user with sudo
/// for it (see the README's *The watcher on the Pi*).
func piReach(_ why: Silence?) -> [Row] {
    if let why, why.isCutOff || why.noRoute { return [] }
    var rows = [Row(title: "Open Terminal", action: .terminal(command: "ssh \(piSSH)"))]
    if why == .serviceDown {
        rows.append(Row(title: "Restart Watcher", symbol: "arrow.clockwise",
                        action: .run("Restart Watcher", command: "ssh -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes \(piSSH) 'sudo -n systemctl restart fleet-watch'")))
    }
    return rows
}

func dump(_ rows: [Row], indent: String = "") -> String {
    rows.map { row in
        if row.isSeparator { return "\(indent)----" }
        if row.isHeader { return "\(indent)[\(row.title)]" }
        let does = switch row.action {
        case .awake(let machine, let minutes):
            "  →  " + (minutes.map { $0 == 0 ? "keeps \(machine.name) awake until told to stop" : "keeps \(machine.name) awake for \($0) minutes" }
                       ?? "lets \(machine.name) sleep again")
        case .open(let url): "  →  opens \(url.absoluteString)"
        case .claude(let prompt): "  →  Claude prompt (\(prompt.count) characters)"
        case .terminal(let command): "  →  Terminal: \(command)"
        case .run(_, let command), .wake(_, let command): "  →  runs: \(command)"
        case .curves(let machine): "  →  opens \(machine.name)'s fan curve editor"
        case .page(let name): "  →  opens \(name)'s page in the window"
        case .window: "  →  opens the window"
        case .key: "  →  runs: \(keyCommand)\n      then copies the key"
        case .login: "  →  turns opening at login on or off"
        case .forgetPhone(let mark, _): "  →  forgets the iPhone \(mark), after asking"
        case .helperSettings: "  →  opens Login Items in System Settings"
        case .restartFromPhones(let on): on ? "  →  lets the iPhones restart this Mac" : "  →  stops the iPhones restarting this Mac"
        case .pairing(let open): open ? "  →  takes pairing for 10 minutes" : "  →  stops taking pairing"
        case .hide(let key, _, let until): "  →  hides \(key) " + (until.map { "until \($0.formatted())" } ?? "until it is fixed")
        case .unhide(let key): "  →  shows \(key) again"
        case .quit: "  →  quits"
        case nil: ""
        }
        // What is drawn before the title: a status dot, or the icon of the action.
        let mark = row.dot.map { "(\($0.rawValue)) " } ?? (row.symbol ?? row.action?.symbol).map { "{\($0)} " } ?? ""
        let value = row.value.isEmpty ? "" : "  —  \(row.value)" + (row.level.map { " (\($0.rawValue))" } ?? "") + (row.dim ? " (dim)" : "")
        // What the menu cuts, as it draws it, so a check can catch a value cut to "helper not answeri…" (2026-12-23).
        let shown = shownText(row)
        let cut = shown.title == row.title && shown.value == row.value ? "" : "  [cut: \(shown.title)\(shown.value.isEmpty ? "" : "  —  " + shown.value)]"
        let line = "\(indent)\(row.alternate ? "⌥ " : "")\(mark)\(row.title)\(value)\(does)\(cut)"
        return row.children.isEmpty ? line : line + "\n" + dump(row.children, indent: indent + "    ")
    }.joined(separator: "\n")
}

// MARK: - Drawing rows

/// Every menu's text is this wide, in points, so no menu grows with its longest name.
/// A title or value that does not fit is cut with "…" and shown whole in the tooltip.
let textWidth: CGFloat = 236
let imageRoom: CGFloat = 22      // what a dot or icon takes from the text beside it

func symbolImage(_ name: String) -> NSImage {
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { fatalError("no system symbol named \(name)") }
    return image
}

/// A dot or an icon set in a row's own text. A menu item's `image` would make AppKit keep an image
/// column for every row of that menu, the ones without one too. An icon goes in as the symbol
/// itself, which is what lets it take the text's colour: white on a highlighted row, light in Dark Mode.
func inText(_ image: NSImage, font: NSFont) -> NSAttributedString {
    let image = image.withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .regular, scale: .small)) ?? image
    let attachment = NSTextAttachment()
    attachment.image = image
    attachment.bounds = NSRect(x: 0, y: ((font.capHeight - image.size.height) / 2).rounded(), width: image.size.width, height: image.size.height)
    return NSAttributedString(attachment: attachment)
}

func dotImage(_ level: Level) -> NSImage {
    NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
        let color: NSColor = switch level {
        case .ok: .systemGreen
        case .warn: .systemOrange
        case .bad: .systemRed
        case .off: .tertiaryLabelColor
        }
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 4, y: 4, width: 8, height: 8)).fill()
        return true
    }
}

/// A row's title and value as the menu draws them, each cut with "…" where it does not fit: a value gets half the row, or
/// all that a short title leaves. A row with a dot or an icon starts with it; one without starts at the menu's edge.
/// Values end in one column either way.
func shownText(_ row: Row, font: NSFont = NSFont.menuFont(ofSize: 0)) -> (title: String, value: String) {
    let room = textWidth - (row.dot != nil || row.symbol != nil || row.action != nil ? imageRoom : 0)
    let titleWidth = (row.title as NSString).size(withAttributes: [.font: font]).width
    let value = fitted(row.value, to: max(room * 0.5, room - titleWidth - 14), font: font)
    let valueWidth = value.isEmpty ? 0 : (value as NSString).size(withAttributes: [.font: font]).width + 14
    return (fitted(row.title, to: room - valueWidth, font: font), value)
}

func fitted(_ text: String, to width: CGFloat, font: NSFont) -> String {
    func measured(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
    if measured(text) <= width { return text }
    var cut = text
    while !cut.isEmpty, measured(cut + "…") > width { cut.removeLast() }
    return cut.trimmingCharacters(in: .whitespaces) + "…"
}

/// Brings `menu` in line with `rows`. A row keeps the menu item it had, found by its title, so a
/// flyout the user has open stays open and stays that row's when a late answer changes the
/// numbers or adds and removes rows around it.
func sync(_ menu: NSMenu, with rows: [Row], target: AnyObject?, action: Selector?) {
    for (index, row) in rows.enumerated() {
        func isThisRow(_ item: NSMenuItem) -> Bool {
            if row.isSeparator { return item.isSeparatorItem }
            if row.isHeader { return item.isSectionHeader && item.title == row.title }
            return !item.isSeparatorItem && !item.isSectionHeader && item.title == row.title && item.hasSubmenu == !row.children.isEmpty
        }
        // Items between here and this row's own item belong to rows that are gone. Separators all
        // look alike, so one only counts as this row's when it is already in this place.
        let rest = menu.items[min(index, menu.items.count)...]
        if let found = row.isSeparator ? rest.prefix(1).firstIndex(where: isThisRow) : rest.firstIndex(where: isThisRow) {
            for _ in index..<found { menu.removeItem(at: index) }
        } else {
            menu.insertItem(row.isSeparator ? .separator() : row.isHeader ? .sectionHeader(title: row.title) : NSMenuItem(), at: index)
        }
        if row.isSeparator || row.isHeader { continue }
        let item = menu.items[index]

        let font = NSFont.menuFont(ofSize: 0)
        let image = row.dot.map(dotImage) ?? (row.symbol ?? row.action?.symbol).map(symbolImage)
        let (title, value) = shownText(row, font: font)
        let style = NSMutableParagraphStyle()
        // Icons differ in width, so each is centred in the same 16 points and the title starts after them.
        style.tabStops = (image == nil ? [] : [NSTextTab(textAlignment: .center, location: 8), NSTextTab(textAlignment: .left, location: imageRoom)])
            + [NSTextTab(textAlignment: .right, location: textWidth)]
        style.lineBreakMode = .byClipping
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
        let text = NSMutableAttributedString()
        if let image {
            text.append(NSAttributedString(string: "\t"))
            text.append(inText(image, font: font))
            text.append(NSAttributedString(string: "\t"))
            text.addAttributes(attributes, range: NSRange(location: 0, length: text.length))
        }
        text.append(NSAttributedString(string: title, attributes: attributes))
        if !value.isEmpty {
            let level: NSColor? = row.level == .bad ? .systemRed : row.level == .warn ? .systemOrange : nil
            // Only the warm part in the level's colour where the row names one (a hot CPU's temperature), else all of it. A
            // row asked again and not yet answered is greyed, but a warning keeps its colour: greyed, an orange or red
            // warning read as the grey of a machine out of reach (2026-12-23).
            let plain: NSColor = row.dim ? .tertiaryLabelColor : .secondaryLabelColor
            let color: NSColor = row.warm == nil ? level ?? plain : plain
            let start = text.length + 1
            text.append(NSAttributedString(string: "\t" + value, attributes: [.font: font, .paragraphStyle: style, .foregroundColor: color]))
            if let warm = row.warm, let level {
                let found = (value as NSString).range(of: warm)
                if found.location != NSNotFound { text.addAttribute(.foregroundColor, value: level, range: NSRange(location: start + found.location, length: found.length)) }
            }
        }
        item.title = row.title
        item.attributedTitle = text
        let whole = [title == row.title ? nil : row.title, value == row.value ? nil : row.value, row.more, row.note].compactMap { $0 }
        item.toolTip = whole.isEmpty ? nil : whole.joined(separator: "\n")
        item.isAlternate = row.alternate
        item.keyEquivalentModifierMask = row.alternate ? .option : .command
        item.representedObject = row.action
        item.target = row.action == nil ? nil : target
        item.action = row.action == nil ? nil : action
        if row.children.isEmpty {
            item.submenu = nil
        } else {
            let submenu = item.submenu ?? NSMenu()
            submenu.autoenablesItems = false
            sync(submenu, with: row.children, target: target, action: action)
            if item.submenu == nil { item.submenu = submenu }
        }
    }
    while menu.items.count > rows.count { menu.removeItem(at: menu.items.count - 1) }
}

/// The width of the widest menu under `menu`, itself included, without opening any of them.
func widest(_ menu: NSMenu) -> CGFloat {
    menu.items.compactMap(\.submenu).map(widest).reduce(menu.size.width, max)
}

// MARK: - Answers and actions, shared by the menu and the window

/// A Mac's last answer with readings, and when it landed: the window shows it greyed while the Mac does not answer.
/// Kept only while Fleet runs.
struct Seen {
    var status: Status
    var at: Date
}

/// Each Mac's latest answer.
@Observable
final class Fleet {
    private(set) var answers = [Fetched](repeating: .waiting, count: machines.count)
    private(set) var seen = [Seen?](repeating: nil, count: machines.count)    // each Mac's last answer with readings
    private(set) var pending: Set<Int> = []              // asked and not yet heard from
    private(set) var atHome: Set<String> = []            // the machines that last answered on their home network (`homeWay`)
    private(set) var answeredAt: Date?                   // when the latest answer landed
    private(set) var watcher: PiState? = watcherURL == nil ? nil : PiState()      // the Raspberry Pi, where there is one
    private(set) var tailnet: Tailnet? = readsTailnet ? launchTailnet : nil      // what this Mac's Tailscale last said
    @ObservationIgnored private var askedAt = Date.distantPast
    @ObservationIgnored private var asked = [Int](repeating: 0, count: machines.count)      // how many times each has been asked
    @ObservationIgnored private var piAsked = 0
    @ObservationIgnored private var tailnetAsked = 0
    @ObservationIgnored var probed: Set<String> = []        // the addresses `discover` has asked, once each while Fleet runs
    @ObservationIgnored var changed: () -> Void = {}     // the menu redraws itself here; the window observes

    /// What this Mac's Tailscale says of the machines that do not answer, and whether this Mac is off the tailnet.
    var reach: Reach { Reach(tailnet: tailnet, fetched: Array(zip(machines, answers)), pi: watcher) }

    /// Each machine as it last answered: on its home network, where it did, else by Tailscale. Keep Awake and its picture
    /// go that way.
    var reached: [Machine] { machines.map { machine in atHome.contains(machine.name) ? homeWay(of: machine) ?? machine : machine } }

    /// Puts a machine on the list, after the others, with the answer that found it, and keeps the other systems' names
    /// for the next start. Every list that follows `machines` grows with it, in the same turn.
    func adopt(_ machine: Machine, answer: Status) {
        machines.append(machine)
        answers.append(.status(answer))
        seen.append(Seen(status: answer, at: Date()))
        asked.append(0)
        UserDefaults.standard.set(machines.filter { $0.system == "linux" }.map(\.name), forKey: linuxKey)
        UserDefaults.standard.set(machines.filter { $0.system == "windows" }.map(\.name), forKey: windowsKey)
        answeredAt = Date()
        changed()
    }

    /// The Raspberry Pi with what this Mac's Tailscale says of it.
    var pi: PiState? {
        guard var state = watcher else { return nil }
        state.why = reach.silence(of: piName)
        return state
    }

    var contents: Contents {
        menuRows(Array(zip(reached, answers)), pi: watcher, reach: reach, pending: Set(pending.map { machines[$0].name }), now: Date())
    }

    /// Asks every Mac at once. Until a Mac answers, its last readings stay, dimmed. Each answer
    /// is shown as it lands, so a Mac that is asleep holds up only its own rows.
    /// `unlessWithin` skips asking when the last ask was that recent: the helper would send the
    /// same five-second snapshot again.
    func refresh(unlessWithin seconds: Double = 0) {
        guard Date().timeIntervalSince(askedAt) >= seconds else { return }
        askedAt = Date()
        // This Mac's Tailscale each time, off the main thread since it may take up to 3 seconds: whether this Mac is on the
        // tailnet, and what the tailnet says of each machine. A Mac it now lists is asked again by address.
        if readsTailnet {
            tailnetAsked += 1
            let ask = tailnetAsked, saved = savedTailnet
            Task {
                let read = await Task.detached { readTailnet(saved: saved) }.value
                guard tailnetAsked == ask else { return }
                tailnet = read
                if readdress(from: read.addresses) { refresh() }
                discover(read)
                changed()
            }
        }
        pinHomeWays()
        for index in machines.indices {
            asked[index] += 1
            let ask = asked[index]
            pending.insert(index)
            Task {
                let machine = machines[index]
                let (answer, home) = await askWays(machine, wasHome: atHome.contains(machine.name))
                guard asked[index] == ask else { return }      // asked again since: that answer is the one to show
                answers[index] = answer
                if case .status(let status) = answer {
                    if home { atHome.insert(machine.name) } else { atHome.remove(machine.name) }
                    learnHomeWay(of: machine, from: status, overHome: home)
                    learnLink(of: machines[index], from: status)
                    seen[index] = Seen(status: status, at: Date())
                    notices.heard(from: machines[index].name, found: byKey(problems(status, on: machines[index], now: Date())))
                }
                pending.remove(index)
                answeredAt = Date()
                changed()
            }
        }
        // The Pi the same way: its last answer stays, dimmed, until it answers again.
        if let url = watcherURL {
            piAsked += 1
            let ask = piAsked
            watcher?.pending = true
            Task {
                let answer = await fetchWatcher(url)
                guard piAsked == ask else { return }
                watcher?.take(answer)
                watcher?.pending = false
                if let watcher, watcher.answering { notices.heard(from: piName, found: byKey(watcher.problems)) }
                answeredAt = Date()
                changed()
            }
        }
        changed()
    }
}

extension Fleet {
    /// Finds the Linux machines and Windows PCs on the tailnet that run Fleet's helper (helper/) and are not on the list yet:
    /// each is asked once while Fleet runs, at its Tailscale address, and one whose helper answers for its system joins the list
    /// after the Macs, under the name its helper gives (its name on the tailnet), and is kept for the next start. Tailscale
    /// lists a machine under two names where its own differs from its tailnet name, so it is asked by its address, once.
    func discover(_ read: Tailnet) {
        for peer in read.peers.values where (peer.os == "linux" || peer.os == "windows") && peer.online {
            guard let address = peer.address, read.peers[piName]?.address != address, !probed.contains(address),
                  !machines.contains(where: { $0.url.host == address }) else { continue }
            probed.insert(address)
            Task {
                guard case .status(let status) = await fetch(helperMachine(address, address: address, system: peer.os ?? "linux"), key: helperKey()),
                      let system = status.system, system == peer.os,
                      !machines.contains(where: { $0.url.host == address || $0.name == status.host }) else { return }
                adopt(helperMachine(status.host, address: address, system: system), answer: status)
            }
        }
    }
}

let fleet = Fleet()

/// Runs a command with no window, and nothing said when it works: the statuses asked for afterwards show the change.
/// They are asked for at once and, once it worked, again `asksAgain` seconds later, since the answer at once is often
/// from before the change: a helper keeps its snapshot for 5 seconds, a helper or watcher just restarted is not
/// listening yet, and a backup or a fan switch takes a moment to show (until 2026-12-23 it asked once, and the window
/// went on showing things as they were). When it fails, what the command printed is the explanation. One still running
/// after `limit` seconds, an ssh that hangs say, is stopped with all it started, and said so. `then` hears how it went.
func runQuietly(_ name: String, _ command: String, asksAgain: [Double] = [6, 15], limit: Double = 60, then: (@MainActor (Bool) -> Void)? = nil) {
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-c", command]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = output
    let overdue = Overdue()
    process.terminationHandler = { finished in
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async {
            let worked = finished.terminationStatus == 0 && !overdue.stopped
            fleet.refresh()
            if worked {
                for wait in asksAgain { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { fleet.refresh() } }
            }
            then?(worked)
            guard !worked else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "\(name) did not work"
            let stopped = overdue.stopped ? "It was still running after \(Int(limit)) seconds, so Fleet stopped it." : nil
            let printed = said.isEmpty ? nil : String(said.suffix(600))
            alert.informativeText = [stopped, printed].compactMap { $0 }.joined(separator: "\n\n")
            if alert.informativeText.isEmpty { alert.informativeText = "The command ended with status \(finished.terminationStatus)." }
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
    do { try process.run() } catch { then?(false); NSAlert(error: error).runModal(); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
        guard process.isRunning else { return }
        overdue.stopped = true
        let root = process.processIdentifier
        DispatchQueue.global().async { stopAll(from: root) }
    }
}

/// Whether a command `runQuietly` ran went past its limit and was stopped.
final class Overdue { var stopped = false }

/// Stops a command and all it started, the deepest first: zsh started for a pipeline or an interactive login shell keeps
/// its children when it gets SIGTERM (an interactive shell ignores it), and those hold the output open. What is still
/// running 3 seconds later is killed. The parents come from `ps`, which every Mac has.
nonisolated func stopAll(from root: pid_t) {
    let ps = Process(), output = Pipe()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-A", "-o", "pid=", "-o", "ppid="]
    ps.standardInput = FileHandle.nullDevice
    ps.standardOutput = output
    ps.standardError = FileHandle.nullDevice
    var tree = [root]
    if (try? ps.run()) != nil {
        let listed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        var children: [pid_t: [pid_t]] = [:]
        for line in listed.split(separator: "\n") {
            let numbers = line.split(separator: " ").compactMap { pid_t($0) }
            if numbers.count == 2 { children[numbers[1], default: []].append(numbers[0]) }
        }
        var next = 0
        while next < tree.count {
            tree += children[tree[next]] ?? []
            next += 1
        }
    }
    for pid in tree.reversed() { kill(pid, SIGTERM) }
    let stopping = tree
    DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
        for pid in stopping where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }
}

func carryOut(_ action: Action) {
    switch action {
    case .awake(let machine, let minutes):
        Task {
            if await keepAwake(machine, minutes: minutes, key: helperKey()) { fleet.refresh() } else { NSSound.beep() }
        }
    case .quit:
        NSApp.terminate(nil)
    case .window:
        openWindow()
    case .login:
        // macOS keeps the login item; the row's circle shows what it holds the next time the menu opens.
        let item = SMAppService.mainApp
        do { if item.status == .enabled { try item.unregister() } else { try item.register() } } catch { NSSound.beep() }
    case .open(let url):
        NSWorkspace.shared.open(url)
    case .claude(let prompt):
        // The Claude app's link opens a new Code session with the prompt typed in and not sent.
        var link = URLComponents(string: "claude://code/new")!
        link.queryItems = [URLQueryItem(name: "q", value: prompt)]
        if let url = link.url { NSWorkspace.shared.open(url) }
    case .run(let name, let command):
        runQuietly(name, command)
    case .forgetPhone(let mark, let name):
        forgetPhone(mark: mark, name: name)
    case .helperSettings:
        SMAppService.openSystemSettingsLoginItems()
    case .restartFromPhones(let on):
        restartFromPhones(on)
    case .pairing(let open):
        takePairing(open)
    case .hide(let key, let level, let until):
        notices.hide(key, level: level, until: until)
        fleet.changed()
    case .unhide(let key):
        notices.show(key)
        fleet.changed()
    case .key:
        runQuietly("Copy iPhone Key", keyCommand) { _ in
            // Copied even when a Mac that is off was not given it: the alert names that Mac.
            guard let key = helperKey() else { return }
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(key, forType: .string)
            board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))   // clipboard managers skip what carries this
            // Two minutes to paste it on the iPhone, by the wall clock, which runs on while the Mac sleeps (the wait it
            // had stopped with the Mac and was lost when Fleet quit); Fleet also takes it off when it quits or starts.
            DispatchQueue.main.asyncAfter(wallDeadline: .now() + 120) { takeKeyOffClipboard() }
        }
    case .wake(let name, let command):
        // A Mac takes some seconds to wake and to rejoin the tailnet, so it is asked after a few times.
        runQuietly("Wake \(name)", command, asksAgain: [8, 20, 40])
    case .curves(let machine):
        shown.curves = machine.name
        openWindow(.machine(machine.name))
    case .page(let name):
        openWindow(Page(named: name) ?? .overview)
    case .terminal(let command):
        // Opening a .command file runs it in a Terminal window, without asking for permission to control Terminal. A file
        // of its own each time, which takes itself away once Terminal has started it: two opened at once both ran the
        // second's command through one shared file (2026-12-23).
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.chetangoel.fleet")
        let script = folder.appendingPathComponent("run-\(UUID().uuidString).command")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            sweepScripts(in: folder)
            try "#!/bin/zsh\nrm -f -- \"$0\"\n\(command)\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// Takes away the scripts of Terminal windows that never started them, a day on, and the one file all shared before.
func sweepScripts(in folder: URL) {
    let old = Date().addingTimeInterval(-86400)
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    for file in files where file.pathExtension == "command" && file.lastPathComponent.hasPrefix("run") {
        let made = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if made < old { try? FileManager.default.removeItem(at: file) }
    }
}

/// Takes this Mac's key off the clipboard while it is still there: two minutes after Copy iPhone Key, and when Fleet
/// quits or starts, so a key copied just before a quit, a crash or a sleep does not stay on it. Whatever else was copied
/// since is left alone.
func takeKeyOffClipboard() {
    guard let key = helperKey() else { return }
    let board = NSPasteboard.general
    if board.string(forType: .string) == key { board.clearContents() }
}

// MARK: - The menu bar item

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()

    static func main() {
        if let flag = CommandLine.arguments.firstIndex(of: "--dump") {
            // "--dump status.json" shows the menu a saved status would give, for rows that are rare live.
            let saved = CommandLine.arguments.dropFirst(flag + 1).first.flatMap { $0.hasPrefix("-") ? nil : Machine(name: "saved status", url: URL(fileURLWithPath: $0), server: true) }
            Task {
                let fetched = if let saved { [(saved, await fetch(saved, key: helperKey()))] } else { await fetchAll() }
                var pi: PiState?
                if let url = watcherURL {
                    let answer = await fetchWatcher(url)
                    pi = PiState()
                    pi?.take(answer)
                }
                let reach = Reach(tailnet: readsTailnet ? launchTailnet : nil, fetched: fetched, pi: pi)
                let contents = menuRows(fetched, pi: pi, reach: reach, now: Date())
                let menu = NSMenu()
                let began = Date()
                sync(menu, with: contents.rows, target: nil, action: nil)       // also proves every icon exists
                let drawn = Int(Date().timeIntervalSince(began) * 1000)
                let beside = contents.alerts.isEmpty ? "nothing" : "\(contents.alerts.count), needs attention"
                let home = fetched.filter { $0.0.url.scheme == "https" }.map(\.0.name)
                let here = reach.tailnet.map { "\($0.here)" + (reach.cutOff == nil ? "" : ", cut off") } ?? "not asked"
                print(dump(contents.rows) + "\n\nbeside the icon: \(beside)\nthis Mac's Tailscale: \(here)\nwidest menu: \(Int(widest(menu))) pt\nmenus drawn in \(drawn) ms"
                      + (home.isEmpty ? "" : "\nanswered on the home network: \(home.joined(separator: ", "))"))
                exit(0)
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    /// Every Mac's answer, asked at once, each as it answered: on its home network, where it did (`askWays`). For `--dump`;
    /// the menu and the window use `fleet`.
    static func fetchAll() async -> [(Machine, Fetched)] {
        pinHomeWays()
        return await withTaskGroup(of: (Int, Fetched, Bool).self) { group in
            for (index, machine) in machines.enumerated() {
                group.addTask { let (answer, home) = await askWays(machine); return (index, answer, home) }
            }
            var results = [(Fetched, Bool)?](repeating: nil, count: machines.count)
            for await (index, fetched, home) in group { results[index] = (fetched, home) }
            return zip(machines, results).map { machine, result in
                (result?.1 == true ? homeWay(of: machine) ?? machine : machine, result?.0 ?? .failed("no answer"))
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = symbolImage("server.rack")
        item.button?.setAccessibilityLabel("Fleet")
        // The menu belongs to the item, so a click opens it at once on the last readings.
        // Nothing waits for the network; `menuWillOpen` asks again and answers fill in as they land.
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        // An app with no Dock icon has no menu bar of its own, and so no Command-W unless something carries it.
        let windowKeys = NSMenu()
        windowKeys.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let holder = NSMenuItem()
        holder.submenu = windowKeys
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(holder)
        fleet.changed = { [weak self] in self?.show() }
        startHelper()               // on a Mac where Fleet was not put by Homebrew, the first time it opens
        // So an iPhone can pair at once, the first time Fleet opens on a Mac: the window opens, with Pair your iPhone.
        if takePairingOnFirstOpen() { openWindow(.overview) }
        fleet.refresh()
        takeKeyOffClipboard()       // a key left there when Fleet last stopped
        let arguments = CommandLine.arguments
        // "--recheck SECONDS" asks again that often instead of every 30 minutes, for checking the re-check.
        recheck(every: arguments.firstIndex(of: "--recheck").flatMap { arguments.dropFirst($0 + 1).first }.flatMap { Double($0) } ?? 30 * 60)
        // "--dark" draws the window and the menu dark whatever the Mac's own setting, for checking them in Dark Mode;
        // macOS 27 ignores -AppleInterfaceStyle on the command line.
        if arguments.contains("--dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
            menu.appearance = NSAppearance(named: .darkAqua)
        }
        // "--light" draws them light on a Mac set to Dark Mode, for pictures in the light look.
        if arguments.contains("--light") {
            NSApp.appearance = NSAppearance(named: .aqua)
            menu.appearance = NSAppearance(named: .aqua)
        }
        // "--open" opens the menu once at launch, and "--window PAGE" the window, for checking them on screen.
        if arguments.contains("--open") { perform(#selector(openMenuForChecking), with: nil, afterDelay: 0.1) }
        if let flag = arguments.firstIndex(of: "--window") {
            // "--height N" after the page makes the window that tall, to capture a page whole.
            let height = arguments.firstIndex(of: "--height").flatMap { arguments.dropFirst($0 + 1).first }.flatMap { Double($0) }
            openWindow(arguments.dropFirst(flag + 1).first.flatMap(Page.init(named:)) ?? .overview, printNumber: true, checkHeight: height.map { CGFloat($0) })
        }
    }

    /// "--open": the menu on its own, under the menu bar 80 points from the right, rather than from the menu bar item.
    /// A second copy's item is often hidden behind the camera on a full menu bar, and its menu then opened partly off
    /// the screen, where a picture of it could not be taken whole. (macOS 27 puts the menu against the menu bar
    /// whatever height it is asked for, so only the across is chosen here.)
    @objc private func openMenuForChecking() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: screen.maxX - menu.size.width - 80, y: screen.maxY), in: nil)
    }

    func menuWillOpen(_ menu: NSMenu) {
        fleet.refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        takeKeyOffClipboard()
    }

    /// Asks every Mac again every 30 minutes, as opening the menu does (chosen by Chetan on 2026-12-10), unless the
    /// menu or the window asked in the last minute. Until then Fleet asked only when opened, and on mini and
    /// m1-server, which are seldom opened, the hardware addresses it keeps for Wake went stale: m1-server's helper
    /// went on offering to wake m5-macbook on m1-server's network after m5-macbook had moved to mini's. The wait
    /// does not run while the Mac sleeps.
    private func recheck(every seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            fleet.refresh(unlessWithin: min(60, seconds / 2))
            self?.recheck(every: seconds)
        }
    }

    /// Opening the app while it is running (from Finder, Spotlight or `open`) shows its window, and until a first iPhone is
    /// paired opens pairing too (`Welcome.reopened`).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Welcome.reopened()
        return false
    }

    private func show() {
        let contents = fleet.contents
        sync(menu, with: contents.rows, target: self, action: #selector(run(_:)))
        // Beside the icon: how many things needed attention the last time the helpers were asked.
        guard let button = item.button else { return }
        let beside = contents.alerts.isEmpty ? "" : "\(contents.alerts.count)"
        button.attributedTitle = NSAttributedString(string: beside, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium), .foregroundColor: NSColor.systemOrange,
        ])
        button.imagePosition = beside.isEmpty ? .imageOnly : .imageLeading
    }

    @objc private func run(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? Action { carryOut(action) }
    }
}
