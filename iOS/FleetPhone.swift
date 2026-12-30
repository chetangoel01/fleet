// Fleet for iPhone: the menu bar item's answers, asked of each Mac's helper over the tailnet.
//
// It keeps no timers. It asks every Mac when it opens, when it comes back to the front (unless it
// asked in the last 5 seconds, since the helper would send the same snapshot) and on a pull to
// refresh, and after a command only the Mac it went to. The Macs are the ones added on the phone, by
// their names on the tailnet.

import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

@main
struct FleetPhone: App {
    @State private var store = Store()
    @UIApplicationDelegateAdaptor(Notifications.self) private var notifications
    @Environment(\.scenePhase) private var phase
    /// Whether Bonjour is watching for the computers paired over the home network, to follow them to a new address.
    @State private var following = false

    init() {
        // The helpers' and the Pi's http go across Fleet's own Tailscale once it is signed in (iOS/Tailnet).
        routedSession = { @Sendable url in await Tailnet.session(for: url) }
        pinnedRoute = { @Sendable url, pin in await Tailnet.pinnedSession(for: url, pin: pin) }
        Tailnet.shared.start("launch")
    }

    var body: some Scene {
        WindowGroup {
            Overview()
                .environment(store)
                .remoteLockCover()
                .onChange(of: phase, initial: true) { _, now in
                    let want = now == .active && store.saved.contains { $0.pin != nil }
                    guard want != following else { return }
                    following = want
                    if want { NearbyBrowser.shared.start() } else { NearbyBrowser.shared.stop() }
                }
                .onChange(of: NearbyBrowser.shared.found) { _, found in Task { await store.relocate(found) } }
                .task(id: phase) {
                    notifications.store = store
                    if phase == .active {
                        await Tailnet.shared.resume()
                        await store.refresh(unlessWithin: 5)
                        await store.alerts()
                        await store.follow()
                    }
                }
        }
    }
}

/// Takes this iPhone's token for notifications, which iOS hands to an app delegate alone, and lets a notification
/// show while Fleet is open, which iOS otherwise drops. Says which way the screen may turn, which only it can.
final class Notifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var store: Store?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        store?.deviceToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await store?.register() }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Upright, but for a Mac's terminal or screen, which may turn for the width.
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Turning.allowed ? .allButUpsideDown : .portrait
    }
}

/// A Mac as added on the phone. One that is always on raises a warning when it stops answering
/// or runs on battery; one that is not (a laptop that travels, a Mac that sleeps) goes grey.
struct Saved: Codable, Hashable, Identifiable {
    var name: String
    var alwaysOn = false
    var title: String?          // the name it gave in its last answer, for a Mac added by its address
    var seen: Date?             // when it last answered, for a Mac that has stopped
    var model: String?          // its model code from that answer, so a Mac that has stopped keeps its picture
    var change: Change?         // a restart or sleep sent from this iPhone, until the Mac shows how it went
    var watcher: Bool?          // the Raspberry Pi's watcher, added like a Mac: shown as its panel, not as a card
    var subnet: String?         // the network it was on in that answer, the only one a wake packet for it can reach
    /// "linux" for a machine whose helper is helper/'s, from its answers or, before its first, from the tailnet's list it was
    /// added from; nil for a Mac. So one that has stopped keeps its picture and what can be done to it.
    var system: String?
    /// For a computer paired over the home network: its certificate's fingerprint, which this iPhone talks to nothing but,
    /// and where it answers there, "192.168.1.20:4792", as Bonjour last found it. Asked with the key made for it.
    var pin: String?
    var lan: String?
    /// For one of the sample computers (`Samples`): the name it answers with. Its answers come from the app itself.
    var sample: String?
    /// The other ways to it, from its own answers (`learn`): where its helper answers on its home network, "192.168.1.20:4792",
    /// with its certificate's fingerprint, which that way checks; and its Tailscale address. A computer paired over the home
    /// network has its home address in `lan` and its certificate in `pin` already, so for it only `tailscale` is new.
    var home: String?
    var cert: String?
    var tailscale: String?
    /// Addresses typed in for it (Add Address…), beyond the one it was added by.
    var typed: [String]?
    /// The address it last answered at, which its commands, pictures, Terminal, Files and Screen then go to.
    var via: String?
    var id: String { name }
    /// The address of a computer paired over the home network, for Terminal and Files: its helper's, without the port.
    var lanHost: String? { lan.map(Self.host) }

    /// Asked the way it last answered (`ways`). Shown by its name.
    var machine: Machine {
        if let sample {
            return Machine(name: sample, url: URL(string: "\(Samples.scheme)://\(sample)/status")!, sleeps: !alwaysOn, server: alwaysOn,
                           key: Samples.key)
        }
        return machine(way)
    }

    /// The name it is shown by: the one it gave in its last answer, else the first label of the name it was added by.
    var shown: String { title ?? (Self.isAddress(name) ? name : String(name.prefix { $0 != "." })) }

    /// Asked `way`: a computer paired over the home network with the key made for it, wherever it is asked.
    func machine(_ way: Way) -> Machine {
        Machine(name: shown, url: way.url, sleeps: !alwaysOn, server: alwaysOn, system: system, key: pin.flatMap(PairedKeys.key))
    }

    /// One way to a computer's helper: the address, and how the helper answers there.
    struct Way: Hashable {
        var host: String
        var url: URL
        /// Over its home network: quicker, and up while Tailscale is off on either side, so taken first when both answer.
        var home: Bool
        /// Its home network's port, which checks the helper's certificate and answers nothing without a key. For a computer
        /// added by Tailscale, this iPhone's key for the helpers' commands, which is why it needs one to go this way.
        var needsKey: Bool
    }

    /// Every way to ask it, its home network's first. A computer added by Tailscale is asked where Tailscale forwards port
    /// 4791 to its helper, which answers only to its own name (bare or under ts.net) or its Tailscale address: an iPhone
    /// whose DNS does not go through Tailscale finds no Mac by name, so there the address (100.x) is the one that works.
    /// Once it has answered with its home address and certificate, it is asked there too, on the home network's port
    /// (4792), which takes the key over a connection that checks that certificate. A computer paired over the home network
    /// is asked on that port at every address, with the key made for it.
    var ways: [Way] {
        var ways: [Way] = []
        func add(_ host: String, port: Int, secure: Bool, home: Bool) {
            let host = Self.host(host)
            guard !host.isEmpty, !ways.contains(where: { $0.host == host }),
                  let url = URL(string: "\(secure ? "https" : "http")://\(Self.bracketed(host)):\(port)/status") else { return }
            ways.append(Way(host: host, url: url, home: home, needsKey: secure && pin == nil))
        }
        let homePort = (lan ?? home).flatMap(Self.port) ?? Self.lanPort
        if pin != nil {
            if let lan { add(lan, port: homePort, secure: true, home: true) }
            for host in [tailscale].compactMap({ $0 }) + (typed ?? []) { add(host, port: homePort, secure: true, home: Self.isHomeAddress(Self.host(host))) }
        } else {
            if cert != nil, let home { add(home, port: homePort, secure: true, home: true) }
            add(name, port: Self.helperPort, secure: false, home: false)
            if let tailscale { add(tailscale, port: Self.helperPort, secure: false, home: false) }
            for host in typed ?? [] {
                let home = Self.isHomeAddress(Self.host(host))
                if !home || cert != nil { add(host, port: home ? homePort : Self.helperPort, secure: home, home: home) }
            }
        }
        if ways.isEmpty, let url = URL(string: "http://\(name):\(Self.helperPort)/status") {
            ways.append(Way(host: name, url: url, home: false, needsKey: false))
        }
        return ways
    }

    /// The way it last answered, else its first.
    var way: Way { ways.first { $0.host == via } ?? ways[0] }

    /// Where Terminal, Files and Screen reach it now: the address it last answered at. Its login and SSH identity stay kept
    /// by `remoteAddress`, so a change of way keeps both.
    var reachedHost: String { way.host }
    /// The address its login and SSH identity are kept by: its helper's home address for one paired over the home
    /// network, else the address it was added by.
    var remoteAddress: String { lanHost ?? name }

    /// Takes what an answer, which came `over` that way, says of the other ways to it: its home address and certificate
    /// where it answers on its home network, and its Tailscale address. An address on the open internet (a server's) is no
    /// home network's, and a home address that has just answered stays, though the helper names another (a Mac on both
    /// Wi‑Fi and Ethernet). Says whether anything changed.
    mutating func learn(_ status: Status, over way: Way?) -> Bool {
        let before = self
        if let tailnet = status.network?.tailscale, Self.isTailscaleAddress(tailnet), tailnet != name { tailscale = tailnet }
        if pin == nil, let lan = status.lan {
            cert = lan.fingerprint
            if way?.home != true, let address = status.network?.address, Self.isHomeAddress(address) { home = "\(address):\(lan.port)" }
        }
        return self != before
    }

    /// The port the helpers answer on over the home network, as pairing found it.
    static let lanPort = 4792

    /// The port the helpers are asked on: 4791, where Tailscale forwards. A UI test with a scratch helper on the Mac's
    /// loopback passes another as `-helperPort` (see iOSUITests/remote-test-servers.sh).
    static let helperPort = UserDefaults.standard.integer(forKey: "helperPort") > 0 ? UserDefaults.standard.integer(forKey: "helperPort") : 4791

    /// "192.168.1.20" from "192.168.1.20:4792", or an IPv6 address from "[fe80::1]:4792"; a bare address or name as it is.
    static func host(_ address: String) -> String {
        if address.hasPrefix("["), let end = address.firstIndex(of: "]") { return String(address[address.index(after: address.startIndex)..<end]) }
        return address.filter({ $0 == ":" }).count == 1 ? String(address.prefix { $0 != ":" }) : address
    }

    static func port(_ address: String) -> Int? {
        guard let colon = address.lastIndex(of: ":"), address.filter({ $0 == ":" }).count == 1 || address.hasPrefix("[") else { return nil }
        return Int(address[address.index(after: colon)...])
    }

    static func bracketed(_ host: String) -> String { host.contains(":") ? "[\(host)]" : host }

    /// Whether an address is a home network's: private (10/8, 172.16/12, 192.168/16) or link-local, never a tailnet's.
    static func isHomeAddress(_ host: String) -> Bool {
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
    static func isTailscaleAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func isAddress(_ name: String) -> Bool { name.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/) != nil }

    /// A name that can go in that address: what Tailscale gives a Mac, such as m1-server.
    static func valid(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]*/) != nil
    }
}

/// A restart or sleep this iPhone sent, kept until the Mac's answers show its end: back from a restart (it has started
/// up since), awake again, or a restart that something on the Mac stopped (still on its old start-up minutes later).
struct Change: Codable, Hashable {
    var restart: Bool
    var since: Date
    var stopped = false
}

/// A Mac's last answer with readings, and when it landed, kept while the app runs.
struct Heard {
    var status: Status
    var at: Date
}

/// One Mac as shown: its last answer, and whether it has been asked again since.
struct Mac: Identifiable {
    var saved: Saved
    var fetched: Fetched
    var pending: Bool
    /// Its last answer with readings since the app opened, which its page shows faded while it does not answer.
    var heard: Heard? = nil
    /// Set while nothing answers this iPhone at all, the Pi included (`Store.cutOff`): no Mac is then shown as down.
    var cutOff = false

    var id: String { saved.name }
    var machine: Machine { saved.machine }
    var status: Status? { if case .status(let status) = fetched { status } else { nil } }
    var failure: String? { if case .failed(let reason) = fetched { reason } else { nil } }
    /// Where its helper sends its picture from (0.3.3 on): the one macOS draws for that model and case colour.
    var picture: URL? { URL(string: "picture", relativeTo: machine.url) }
    /// The model code, from this answer or the last one; a Linux machine's model in words.
    var model: String? { status?.hardware?.model ?? saved.model }
    /// Whether it is a Mac, by its answer or the last one: a Linux machine's helper says so, and one added from the
    /// tailnet's list was one there.
    var isMac: Bool { status.map(\.isMac) ?? (saved.system == nil) }
    /// A Linux machine that is a Raspberry Pi, by its model, which has the Pi's picture.
    var isPi: Bool { !isMac && model?.hasPrefix("Raspberry Pi") == true }
    /// A Windows PC, by its helper's word or, before its first answer, the tailnet's list it was added from.
    var isWindows: Bool { (status?.system ?? saved.system) == "windows" }
    /// "the Mac", or a Linux machine by its name, where words say what a command does to it.
    var noun: String { isMac ? "the Mac" : machine.name }
    var found: [Problem] { status.map { problems($0, on: machine, now: Date()) } ?? [] }
    /// A battery down to 20% without its adapter is worth a look on any Mac, not only one that is always on.
    var level: Level {
        if let status {
            let own = ownLevel(found, on: machine)
            return own == .ok && lowBattery(status) ? .warn : own
        }
        return failure != nil && saved.alwaysOn && saved.change == nil && !cutOff ? .bad : .off
    }
    /// Restarting, Going to sleep or Asleep while a change sent from this iPhone runs its course, else nil.
    var changing: String? {
        guard let change = saved.change, !change.stopped else { return nil }
        return change.restart ? "Restarting…" : status == nil ? "Asleep" : "Going to sleep…"
    }
    /// Why there is nothing to show, and when it last answered: "Not answering · seen 2 hours ago", or "Out of reach" while
    /// nothing answers this iPhone at all.
    var absence: String {
        if failure != nil, let changing { return changing }
        let why = failure == nil ? "Asking…" : cutOff ? "Out of reach" : "Not answering"
        guard failure != nil, let seen = saved.seen else { return why }
        return "\(why) · seen \(seen.formatted(.relative(presentation: .named)))"
    }
}

@Observable
final class Store {
    var saved: [Saved] {
        didSet {
            // The sample computers go once a computer of one's own is added: they were for looking around until then.
            if saved.contains(where: { $0.sample == nil }) && saved.contains(where: { $0.sample != nil }) { saved.removeAll { $0.sample != nil } }
            UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "macs")
            // The Pi taken off the list takes its card with it, and what the Pi watches follows the list at once: until
            // 2026-12-23 the card stayed until the app was opened again, and the Pi watched the old list until the app
            // next came back to the front, so a Mac just marked always on was not watched and one deleted still was.
            if let old = Self.watcherName(oldValue), Self.watcherName(saved) != old { forgetPi() }
            if Self.watchList(saved) != Self.watchList(oldValue) || Self.watcherName(saved) != Self.watcherName(oldValue) {
                Task { await register() }
            }
            // A computer paired over the home network and deleted here is told to forget this iPhone, and its key goes.
            let pins = Set(saved.compactMap(\.pin))
            for gone in oldValue where gone.pin.map({ !pins.contains($0) }) == true { forget(gone) }
            Self.pinAddresses(saved)
        }
    }
    private(set) var answers: [String: Fetched] = [:]
    /// Each Mac's last answer with readings since the app opened: a Mac that stops answering keeps it on its page, faded,
    /// as in the Mac app, where the page had dropped every reading for the error its ask got (2026-12-23).
    private(set) var heard: [String: Heard] = [:]
    private(set) var pending: Set<String> = []          // asked and not yet heard from
    private(set) var answeredAt: Date?                  // when a Mac last answered; a failure is not an answer
    @ObservationIgnored private var askedAt = Date.distantPast
    @ObservationIgnored private var asked: [String: Int] = [:]

    init() {
        saved = UserDefaults.standard.data(forKey: "macs").flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
        Self.pinAddresses(saved)
    }

    /// Tells the helpers' sessions which addresses answer on a helper's home network port, and the certificate each must
    /// show: every way to a computer paired over the home network, and the home way to one added by Tailscale. Tells
    /// Terminal, Files and Screen where each computer is reached now (`Dial`).
    private static func pinAddresses(_ saved: [Saved]) {
        var pins: [String: String] = [:]
        for mac in saved where mac.sample == nil {
            guard let pin = mac.pin ?? mac.cert else { continue }
            for way in mac.ways where way.url.scheme == "https" {
                if let port = way.url.port { pins["\(way.host):\(port)"] = pins["\(way.host):\(port)"] ?? pin }
            }
        }
        Pins.shared.set(pins)
        Dial.set(Dictionary(saved.filter { $0.sample == nil }.map { ($0.remoteAddress, $0.reachedHost) }) { first, _ in first })
    }

    /// Whether the list is the sample computers, to look around Fleet with.
    var showingSamples: Bool { saved.contains { $0.sample != nil } }

    /// Puts the sample computers on the list, or takes them off.
    func showSamples(_ show: Bool) {
        if show {
            saved = Samples.computers.map { Saved(name: $0.name, alwaysOn: $0.alwaysOn, system: $0.system, sample: $0.name) }
            Task { await refresh() }
        } else {
            saved.removeAll { $0.sample != nil }
        }
    }

    /// Adds a computer this iPhone has just paired with over the home network, or puts one paired before at its new address.
    func add(paired nearby: Nearby, title: String?, address: String, pin: String) {
        let shown = title ?? nearby.name
        if let index = saved.firstIndex(where: { $0.pin == pin }) {
            saved[index].lan = address
            saved[index].title = shown
            Task { await refresh(named: saved[index].name) }
            return
        }
        // Another computer on the list that calls itself the same gets this one's address after its name.
        var name = shown
        if saved.contains(where: { $0.name.lowercased() == name.lowercased() }) { name += " (\(address.prefix { $0 != ":" }))" }
        saved.append(Saved(name: name, title: shown, model: nearby.model, system: nearby.kind == "mac" ? nil : nearby.kind, pin: pin, lan: address))
        Task { await refresh(named: name) }
    }

    /// Asks a computer paired over the home network to forget this iPhone, and forgets its key here. The computer may be
    /// off or away: its list then keeps this iPhone until someone takes it off there.
    private func forget(_ gone: Saved) {
        guard let pin = gone.pin else { return }
        let key = PairedKeys.key(for: pin)
        PairedKeys.remove(for: pin)
        guard let key, let lan = gone.lan, let url = URL(string: "https://\(lan)/pair/forget") else { return }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-Fleet")
        request.setValue(key, forHTTPHeaderField: "X-Fleet-Key")
        Task { _ = try? await pinnedSession(PinCheck(pin: pin)).data(for: request) }
    }

    /// Moves each computer paired over the home network to the address Bonjour now finds it at, when that has changed.
    func relocate(_ found: [Nearby]) async {
        for nearby in found {
            guard let index = saved.firstIndex(where: { $0.pin?.hasPrefix(nearby.id) == true }),
                  let now = await address(of: nearby.endpoint), let at = saved.firstIndex(where: { $0.pin == saved[index].pin }),
                  saved[at].lan != now else { continue }
            saved[at].lan = now
            await refresh(named: saved[at].name)
        }
    }

    /// The key the helpers' commands need, copied once from Fleet on a Mac. It is kept in this iPhone's Keychain
    /// alone: in no backup, on no other device. A new one asks every computer again: the home network's way to one
    /// added by Tailscale, and a Linux or Windows helper over Tailscale, answer only with it.
    var key: String? = Store.keychain(nil) {
        didSet {
            _ = Store.keychain(.some(key))
            if key != oldValue, key != nil { Task { await refresh() } }
        }
    }

    /// Whether this iPhone may send a Mac the commands that need the key: its helper takes them (0.3.4 on) and
    /// holds the same key, which the mark in its status shows without the key being sent.
    func commands(_ mac: Mac) -> Bool {
        mac.status?.takes(mac.machine.key ?? key) == true
    }

    /// This iPhone's token for notifications, which iOS gives afresh at each launch once notifications are allowed.
    @ObservationIgnored var deviceToken: String?
    @ObservationIgnored private var askedToNotify = false

    /// The always-on machine that watches the Macs and sends this iPhone notifications: the Raspberry Pi. Its
    /// fleet-watch answers on the same port as the helpers. It is the one added in the Macs sheet, by its address on a
    /// phone that cannot look up Tailscale names, else the name FleetWatcher gives in Info.plist.
    private var watcher: URL? {
        (Self.watcherName(saved) ?? Bundle.main.object(forInfoDictionaryKey: "FleetWatcher") as? String)
            .flatMap { URL(string: "http://\($0):4791/") }
    }

    /// Where the Pi's Terminal and Files reach it: the watcher's address.
    var piAddress: String? { watcher?.host(percentEncoded: false) }

    /// The address of the Pi on the list: the entry an answer showed to be the watcher.
    private static func watcherName(_ saved: [Saved]) -> String? {
        saved.first { $0.watcher == true }?.name
    }

    /// The Macs the watcher is to watch for this iPhone's notifications: those marked always on, as "name@address".
    private static func watchList(_ saved: [Saved]) -> [String] {
        saved.filter { $0.alwaysOn && $0.watcher != true && $0.sample == nil }.map { "\($0.machine.name)@\($0.name)" }.sorted()
    }

    /// The Time Machine drive on the Pi, as the watcher last told it. Kept while the Pi is out of reach: its time
    /// then shows it is old.
    private(set) var piDrive: Status.PiDrive?
    /// The Pi's own health, as it last told it, and whether it answered the last time it was asked.
    private(set) var pi: Status.Pi?
    private(set) var piAnswering = true
    /// When the Pi last answered since the app opened, which its card and page give while it does not.
    private(set) var piHeard: Date?
    /// Whether this iPhone has a Pi (one an earlier answer showed to be the watcher) that has not answered since the
    /// app opened: its card's place is held, as a Mac's is, so the first screen has a card for every machine.
    var piUnheard: Bool { pi == nil && saved.contains { $0.watcher == true } }
    /// What the watcher holds for this iPhone's notifications, as it last told it: the Macs it watches, and from a
    /// watcher of 2026-12-23 on whether its alerts can go out, which `alertProblems` turns into the Pi's warnings.
    private(set) var piPush: Status.Push?
    @ObservationIgnored private var piAsked = 0

    /// Forgets what the Pi last said, once it is off the list.
    private func forgetPi() {
        piAsked += 1        // an answer still on its way is from the Pi taken off
        pi = nil
        piDrive = nil
        piPush = nil
        piAnswering = true
        piHeard = nil
    }

    /// What the watcher holds for notifications, or nil when it is out of reach or has no push key. What it says of the
    /// Pi is taken from the latest ask alone, and an ask cut short as the app leaves the front says nothing of the Pi:
    /// until 2026-12-23 either could have a Pi that was fine read Not answering, an older ask's late answer over a newer
    /// one's. An answer that is not fleet-watch's, from whatever else answers at the default name, is none.
    @discardableResult private func watching() async -> Status.Push? {
        struct Answer: Decodable { var watcher: String?; var push: Status.Push?; var drive: Status.PiDrive?; var pi: Status.Pi? }
        guard let url = watcher.flatMap({ URL(string: "status", relativeTo: $0) }) else { return nil }
        piAsked += 1
        let ask = piAsked
        let data = try? await helperSession(for: url).data(for: URLRequest(url: url, timeoutInterval: 4)).0
        if Task.isCancelled { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let answer = data.flatMap { try? decoder.decode(Answer.self, from: $0) }.flatMap { $0.watcher == "fleet-watch" ? $0 : nil }
        guard ask == piAsked else { return answer?.push }      // asked again since: that answer is the one to show
        piAnswering = answer != nil
        if let answer {
            piHeard = Date()
            if let drive = answer.drive { piDrive = drive }
            if let pi = answer.pi { self.pi = pi }
            piPush = answer.push
        }
        return answer?.push
    }

    /// Once the watcher can send notifications, asks iOS for leave to show them, which iOS puts to the person once,
    /// and for the token. With the token in hand, sees that the watcher has it.
    func alerts() async {
        guard let push = await watching() else { return }
        guard deviceToken == nil else { return await register(push) }
        guard !askedToNotify else { return }
        askedToNotify = true
        if (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    @ObservationIgnored private var signingUp: Task<Void, Never>?

    /// Gives the watcher this iPhone's token and the Macs marked always on, unless it has both already. One sign-up at
    /// a time, each after the one before, so the list the Pi keeps is the latest; one that waited asks the Pi afresh.
    func register(_ known: Status.Push? = nil) async {
        let before = signingUp
        let this = Task { await before?.value; await signUp(before == nil ? known : nil) }
        signingUp = this
        await this.value
    }

    private func signUp(_ known: Status.Push?) async {
        guard let deviceToken, let topic = Bundle.main.bundleIdentifier,
              let team = Bundle.main.object(forInfoDictionaryKey: "FleetTeam") as? String else { return }
        var push = known
        if push == nil { push = await watching() }
        let watch = Self.watchList(saved)
        guard let push, let watcher, push.device != keyMark(deviceToken) || push.watching != watch,
              let request = signUpRequest(to: watcher, token: deviceToken, topic: topic, team: team, watch: watch, key: key) else { return }
        _ = try? await helperSession(for: request.url).data(for: request)
    }

    /// Reads the key from the Keychain (nil), or saves one there, or removes it (.some(nil)).
    private static func keychain(_ change: String??) -> String? {
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.chetangoel.fleet.key"]
        guard let change else {
            var found: CFTypeRef?
            SecItemCopyMatching(item.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &found)
            return (found as? Data).map { String(decoding: $0, as: UTF8.self) }
        }
        SecItemDelete(item as CFDictionary)
        if let change {
            SecItemAdd(item.merging([kSecValueData as String: Data(change.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        }
        return change
    }

    var macs: [Mac] {
        let cutOff = self.cutOff
        return saved.filter { $0.watcher != true }.map {
            Mac(saved: $0, fetched: answers[$0.name] ?? .waiting, pending: pending.contains($0.name), heard: heard[$0.name], cutOff: cutOff)
        }
    }

    /// Whether nothing answers this iPhone at all, the Pi included, where there is more than one machine to ask. The
    /// trouble is then most likely on this side, Tailscale off on the iPhone or no network, which iOS does not let an app
    /// read: until 2026-12-23 every card said Not answering, the always-on Macs' in red, as if all had gone down at once.
    var cutOff: Bool {
        let macs = saved.filter { $0.watcher != true }
        let hasPi = saved.contains { $0.watcher == true }
        guard !macs.isEmpty, macs.count + (hasPi ? 1 : 0) > 1 else { return false }
        let failed = macs.allSatisfy { if case .failed = answers[$0.name] ?? .waiting { true } else { false } }
        return failed && (!hasPi || !piAnswering)
    }

    /// Every Mac's warnings, then each always-on Mac that did not answer, unless nothing answers at all.
    var alerts: [Problem] {
        macs.flatMap(\.found) + macs.filter { $0.failure != nil && $0.saved.alwaysOn && !$0.cutOff }.map {
            Problem(subject: $0.machine.name, detail: "not answering", level: .bad)
        }
    }

    /// Asks every Mac at once, or only the one `named`, and returns when all have answered. Each answer
    /// is shown as it lands, and until then a Mac keeps its last readings, dimmed.
    func refresh(unlessWithin seconds: Double = 0, named: String? = nil) async {
        guard Date().timeIntervalSince(askedAt) >= seconds else { return }
        if named == nil { askedAt = Date() }
        let asks = saved.filter { named == nil || $0.name == named }.map { mac in
            let name = mac.name
            asked[name, default: 0] += 1
            let ask = asked[name]
            pending.insert(name)
            return Task {
                let sent = Date()
                let (answer, way) = await self.ask(mac)
                guard asked[name] == ask else { return }      // asked again since: that answer is the one to show
                answers[name] = answer
                pending.remove(name)
                if case .status(let status) = answer {
                    answeredAt = Date()
                    heard[name] = Heard(status: status, at: Date())
                    if let index = saved.firstIndex(where: { $0.name == name }) {
                        // One change for all of it: each change to the list saves it and tells the Pi.
                        var updated = saved[index]
                        updated.title = status.host
                        updated.seen = status.time ?? Date()
                        updated.model = status.hardware?.model
                        updated.system = status.system
                        if let subnet = status.network?.subnet { updated.subnet = subnet }
                        _ = updated.learn(status, over: way)
                        if let way { updated.via = way.host }
                        saved[index] = updated
                    }
                } else if case .watcher = answer, let index = saved.firstIndex(where: { $0.name == name }) {
                    saved[index].watcher = true
                    saved[index].title = "Raspberry Pi"
                }
                settle(name, answer, sent: sent)
            }
        }
        for ask in asks { await ask.value }
        // After the answers, which tell which entry is the Pi, and in a task of its own, as each Mac's ask is. A pull to
        // refresh's own task is cancelled by then, and an ask made in it never went out: until 2026-12-24 a pull asked every
        // Mac and never the Pi, so a Pi that had stopped answering went on looking as it last did (seen in the simulator).
        await Task { _ = await watching() }.value
    }

    /// Asks a computer at every way it has at once (`Saved.ways`), and says what came back and which way. The first answer
    /// with readings is taken, but one over Tailscale waits a moment for the home network's, which is quicker for what
    /// follows and up while Tailscale is not: a home way still asking gets `homeGrace` more. With no answer anywhere, the
    /// failure is the way it last answered's, which says the most (a helper that has taken this iPhone off, say). A home
    /// way to a computer added by Tailscale needs the key for the helpers' commands, and is left out without it.
    func ask(_ mac: Saved) async -> (Fetched, Saved.Way?) {
        let key = self.key
        guard mac.sample == nil else { return (await fetch(mac.machine, key: key), nil) }
        let ways = mac.ways.filter { !$0.needsKey || key != nil }
        guard ways.count > 1 else {
            let way = ways.first ?? mac.way
            return (await fetch(mac.machine(way), key: key), way)
        }
        let last = ways.firstIndex { $0.host == mac.via } ?? 0
        return await withTaskGroup(of: (Int, Fetched).self) { group in
            for (index, way) in ways.enumerated() {
                let machine = mac.machine(way)
                group.addTask { (index, await fetch(machine, key: key)) }
            }
            var failures: [Int: Fetched] = [:]
            var taken: (Int, Fetched)?
            var waiting = false
            asking: while let (index, answer) = await group.next() {
                if index < 0 {                              // the home way's moment is up
                    if taken != nil { break asking }
                    continue
                }
                switch answer {
                case .status, .watcher:
                    if ways[index].home { group.cancelAll(); return (answer, ways[index]) }
                    if taken == nil { taken = (index, answer) }
                    let homeAsking = ways.indices.contains { ways[$0].home && failures[$0] == nil && $0 != index }
                    if !homeAsking { group.cancelAll(); return (answer, ways[index]) }
                    if !waiting {
                        waiting = true
                        group.addTask { try? await Task.sleep(for: Self.homeGrace); return (-1, .waiting) }
                    }
                default:
                    failures[index] = answer
                    if taken != nil, !ways.indices.contains(where: { ways[$0].home && failures[$0] == nil }) { break asking }
                }
            }
            group.cancelAll()
            if let (index, answer) = taken { return (answer, ways[index]) }
            // A helper's own refusal says more than a way that is not there from here.
            let said = failures.values.first { if case .failed(let why) = $0 { why == notPaired || why == keyNeeded } else { false } }
            return (said ?? failures[last] ?? failures.values.first ?? .failed("no answer"), nil)
        }
    }

    /// How long an answer over Tailscale waits for the home network's.
    static let homeGrace = Duration.milliseconds(400)

    /// Keeps a Mac awake or lets it sleep, then asks that Mac again so the page shows the hold.
    /// Only that one: a Mac that is off would hold the button up until it timed out.
    func hold(_ mac: Mac, minutes: Int?) async -> Bool {
        let worked = await keepAwake(mac.machine, minutes: minutes)
        if worked { await refresh(named: mac.id) }
        return worked
    }

    /// Puts a Mac to sleep or restarts it, then asks it again once it has had time to, so its card says it no longer answers.
    func power(_ mac: Mac, restart: Bool) async -> Bool {
        let worked = await command(mac.machine, restart ? "power/restart" : "power/sleep", key: key, timeout: restart ? 25 : 6)
        if worked, let index = saved.firstIndex(where: { $0.name == mac.id }) {
            saved[index].change = Change(restart: restart, since: Date())
            if restart {
                Task { await follow() }
            } else {
                Task {
                    try? await Task.sleep(for: .seconds(Self.goneToSleep))
                    await refresh(named: mac.id)
                }
            }
        }
        return worked
    }

    /// How long after a sleep is sent its Mac is asked whether it went: the helper sleeps it a second after answering,
    /// and an ask sent sooner can be answered while it is still awake.
    private static let goneToSleep: TimeInterval = 10

    /// Ends a Mac's change once an answer shows how it went. A restart is over when the Mac has started up since it
    /// was sent; one the helper says an app stopped, or one still on its old start-up after two and a half minutes,
    /// was stopped on the Mac, as by an app that asks about unsaved work, which is shown for ten minutes. A sleep is over when
    /// the Mac answers an ask `sent` once it has had time to go: until 2026-12-23 the ask straight after the command could be
    /// answered before the Mac had gone, which ended the sleep at once, and its card never said Asleep.
    /// A restart that leaves the Mac not answering for a quarter of an hour is shown as not answering.
    private func settle(_ name: String, _ answer: Fetched, sent: Date) {
        guard let index = saved.firstIndex(where: { $0.name == name }), let change = saved[index].change else { return }
        let elapsed = Date().timeIntervalSince(change.since)
        if case .status(let status) = answer {
            if !change.restart {
                if sent.timeIntervalSince(change.since) >= Self.goneToSleep { saved[index].change = nil }
            } else if (status.uptimeS ?? .infinity) < elapsed + 30 || elapsed > 10 * 60 {
                saved[index].change = nil
            } else if elapsed > 150 || status.restartStoppedBy != nil {
                saved[index].change?.stopped = true
            }
        } else if change.restart && elapsed > 15 * 60 {
            saved[index].change = nil
        }
    }

    @ObservationIgnored private var following = false

    /// While Macs are restarting, or have a restart sent minutes ago that they have not yet started up from, asks each
    /// of them every 5 seconds, so their cards follow them down and back. Stops when none is, or when the app leaves the
    /// front. All at once: until 2026-12-23 only the first was asked, and a second waited until the first was back.
    func follow() async {
        guard !following else { return }
        following = true
        defer { following = false }
        while true {
            let restarting = saved.filter { $0.change?.restart == true && $0.change?.stopped == false }.map(\.name)
            guard !restarting.isEmpty else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            let asks = restarting.map { name in Task { await refresh(named: name) } }
            for ask in asks { await ask.value }
        }
    }

    /// Has a Linux machine's or Windows PC's helper update itself to `version` (helper/update.go), then asks it again until
    /// it answers as that version. Nil once it does; else why not, in the helper's words where it gave them. The helper
    /// fetches and checks the release before it answers, so the ask may take a minute on a slow line.
    func updateHelper(_ mac: Mac, to version: String) async -> String? {
        if let refused = await commandRefusal(mac.machine, "update/\(version)", key: key, timeout: 150) { return refused }
        // It starts again a second after answering: in the same process on Linux, from its task on Windows.
        for _ in 0..<15 {
            try? await Task.sleep(for: .seconds(2))
            await refresh(named: mac.id)
            if macs.first(where: { $0.id == mac.id })?.status?.build == version { return nil }
        }
        return "\(mac.machine.name)'s helper took the update but has not answered as \(version) in half a minute."
    }

    /// Locks a Mac's screen and sleeps its display, then asks it again.
    func lock(_ mac: Mac) async -> Bool {
        let worked = await command(mac.machine, "power/lock", key: key, timeout: 12)
        await refresh(named: mac.id)
        return worked
    }

    /// Starts a Time Machine backup on a Mac, then asks it again.
    func backUp(_ mac: Mac) async -> Bool {
        let worked = await command(mac.machine, "backup/start", key: key, timeout: 20)
        await refresh(named: mac.id)
        return worked
    }

    /// The Mac that can wake another: one that answers, takes this iPhone's key, and is on the network the other
    /// was last on. Only from there does the wake packet arrive. A Mac lists those its own Fleet app last saw on its
    /// network, and that app looks only when it is opened: on 2026-12-10 m1-server, whose Fleet had last seen
    /// m5-macbook on m1-server's network, still listed it while m5-macbook was on mini's, so its packets went where
    /// m5-macbook was not. Where this iPhone has had an answer from the other since, the network in that
    /// answer has the last word.
    func waker(of mac: Mac) -> Mac? {
        macs.first { waker in
            waker.status?.wakes?.contains(mac.machine.name) == true && commands(waker)
                && (mac.saved.subnet == nil || waker.status?.network?.subnet == mac.saved.subnet)
        }
    }

    /// Has another Mac send a sleeping one its wake packet, then asks the sleeper until it answers, for a minute:
    /// nothing else says the packet arrived. Says whether it answered. The minute is kept by the clock: an ask that goes
    /// unanswered waits out its own 6 seconds, and twelve rounds of 5 seconds took about two minutes (until 2026-12-23).
    func wake(_ mac: Mac) async -> Bool {
        guard let waker = waker(of: mac), await command(waker.machine, "wake/\(mac.machine.name)", key: key) else { return false }
        let until = Date().addingTimeInterval(60)
        while Date() < until {
            do { try await Task.sleep(for: .seconds(5)) } catch { return false }
            await refresh(named: mac.id)
            if answers[mac.id].map({ if case .status = $0 { true } else { false } }) == true { return true }
        }
        return false
    }

    /// Starts or restarts a container on a Mac, then asks that Mac again, whatever the helper said: a restart
    /// it gave up waiting for may still have happened.
    func container(_ name: String, on mac: Mac, restart: Bool) async -> Bool {
        let worked = await command(mac.machine, "containers/\(name)/\(restart ? "restart" : "start")", key: key, timeout: 25)
        await refresh(named: mac.id)
        return worked
    }

    /// Switches a Mac's fans to Automatic or to one of Cooler's profiles, by name, then asks that Mac again.
    func fans(_ profile: String, on mac: Mac) async -> Bool {
        let worked = await command(mac.machine, "fans/\(fanPath(profile))", key: key, timeout: 25)
        await refresh(named: mac.id)
        return worked
    }
}


/// The model code's entry in the system's own list of Apple devices, which knows its kind and its name.
private func device(_ model: String?) -> UTType? {
    model.flatMap { UTType(tag: $0, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil) }
}

/// The SF Symbol for a Mac, from its model code.
func symbol(_ model: String?) -> String {
    guard let type = device(model) else { return "desktopcomputer" }
    let kinds = Set(type.supertypes.map(\.identifier) + [type.identifier])
    if kinds.contains("com.apple.mac.laptop") { return "macbook" }
    if kinds.contains("com.apple.macmini") { return "macmini" }
    if kinds.contains("com.apple.macstudio") { return "macstudio" }
    if kinds.contains("com.apple.macpro") { return "macpro.gen3" }
    return "desktopcomputer"
}

/// What the Mac is, as Apple names it: "MacBook Pro (14-inch, 2024)".
func modelName(_ model: String?) -> String? {
    guard let type = device(model), let name = type.localizedDescription, name != model else { return nil }
    return name
}
