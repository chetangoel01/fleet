// Fleet for iPhone: the menu bar item's answers, asked of each Mac's helper over the tailnet.
//
// Like the Mac app it keeps no timers. It asks every Mac when it opens, when it comes back to the
// front (unless it asked in the last 5 seconds, since the helper would send the same snapshot) and
// on a pull to refresh. The Macs are the ones added on the phone, by their names on the tailnet.

import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

@main
struct FleetPhone: App {
    @State private var store = Store()
    @UIApplicationDelegateAdaptor(Notifications.self) private var notifications
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Overview()
                .environment(store)
                .task(id: phase) {
                    notifications.store = store
                    if phase == .active {
                        await store.refresh(unlessWithin: 5)
                        await store.alerts()
                        await store.follow()
                    }
                }
        }
    }
}

/// Takes this iPhone's token for notifications, which iOS hands to an app delegate alone, and lets a notification
/// show while Fleet is open, which iOS otherwise drops.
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
    var id: String { name }

    /// Asked where Tailscale forwards port 4791 to the helper, which answers only to its own name (bare or under
    /// ts.net) or its Tailscale address. An iPhone whose DNS does not go through Tailscale finds no Mac by name,
    /// so there the address (100.x, as the Tailscale app shows it) is the one that works. Shown by its name.
    var machine: Machine {
        let shown = title ?? (Self.isAddress(name) ? name : String(name.prefix { $0 != "." }))
        return Machine(name: shown, url: URL(string: "http://\(name):4791/status")!, sleeps: !alwaysOn, server: alwaysOn)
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

/// One Mac as shown: its last answer, and whether it has been asked again since.
struct Mac: Identifiable {
    var saved: Saved
    var fetched: Fetched
    var pending: Bool

    var id: String { saved.name }
    var machine: Machine { saved.machine }
    var status: Status? { if case .status(let status) = fetched { status } else { nil } }
    var failure: String? { if case .failed(let reason) = fetched { reason } else { nil } }
    /// Where its helper sends its picture from (0.3.3 on): the one macOS draws for that model and case colour.
    var picture: URL? { URL(string: "picture", relativeTo: machine.url) }
    /// The model code, from this answer or the last one.
    var model: String? { status?.hardware?.model ?? saved.model }
    var found: [Problem] { status.map { problems($0, on: machine, now: Date()) } ?? [] }
    /// A battery down to 20% without its adapter is worth a look on any Mac, not only one that is always on.
    var level: Level {
        if let status {
            let own = ownLevel(found, on: machine)
            return own == .ok && lowBattery(status) ? .warn : own
        }
        return failure != nil && saved.alwaysOn && saved.change == nil ? .bad : .off
    }
    /// Restarting or Asleep while a change sent from this iPhone runs its course, else nil.
    var changing: String? {
        guard let change = saved.change, !change.stopped else { return nil }
        return change.restart ? "Restarting…" : status == nil ? "Asleep" : nil
    }
    /// Why there is nothing to show, and when it last answered: "Not answering · seen 2 hours ago".
    var absence: String {
        if failure != nil, let changing { return changing }
        let why = failure == nil ? "Asking…" : "Not answering"
        guard failure != nil, let seen = saved.seen else { return why }
        return "\(why) · seen \(seen.formatted(.relative(presentation: .named)))"
    }
}

@Observable
final class Store {
    var saved: [Saved] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "macs") }
    }
    private(set) var answers: [String: Fetched] = [:]
    private(set) var pending: Set<String> = []          // asked and not yet heard from
    private(set) var answeredAt: Date?                  // when a Mac last answered; a failure is not an answer
    @ObservationIgnored private var askedAt = Date.distantPast
    @ObservationIgnored private var asked: [String: Int] = [:]

    init() {
        saved = UserDefaults.standard.data(forKey: "macs").flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
    }

    /// The key the helpers' commands need, copied once from Fleet on a Mac. It is kept in this iPhone's Keychain
    /// alone: in no backup, on no other device.
    var key: String? = Store.keychain(nil) {
        didSet { _ = Store.keychain(.some(key)) }
    }

    /// Whether this iPhone may send a Mac the commands that need the key: its helper takes them (0.3.4 on) and
    /// holds the same key, which the mark in its status shows without the key being sent.
    func commands(_ mac: Mac) -> Bool {
        guard let key, let status = mac.status, status.helper(atLeast: "0.3.4"), let theirs = status.key else { return false }
        return theirs == SHA256.hash(data: Data(key.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// This iPhone's token for notifications, which iOS gives afresh at each launch once notifications are allowed.
    @ObservationIgnored var deviceToken: String?
    @ObservationIgnored private var askedToNotify = false

    /// The always-on machine that watches the Macs and sends this iPhone notifications: the Raspberry Pi. Its
    /// fleet-watch answers on the same port as the helpers. It is the one added in the Macs sheet, by its address on a
    /// phone that cannot look up Tailscale names, else the name FleetWatcher gives in Info.plist.
    private var watcher: URL? {
        (saved.first { $0.watcher == true }?.name ?? Bundle.main.object(forInfoDictionaryKey: "FleetWatcher") as? String)
            .flatMap { URL(string: "http://\($0):4791/") }
    }

    /// The Time Machine drive on the Pi, as the watcher last told it. Kept while the Pi is out of reach: its time
    /// then shows it is old.
    private(set) var piDrive: Status.PiDrive?
    /// The Pi's own health, as it last told it, and whether it answered the last time it was asked.
    private(set) var pi: Status.Pi?
    private(set) var piAnswering = true
    /// Whether this iPhone has a Pi (one an earlier answer showed to be the watcher) that has not answered since the
    /// app opened: its card's place is held, as a Mac's is, so the first screen has a card for every machine.
    var piUnheard: Bool { pi == nil && saved.contains { $0.watcher == true } }
    /// What the watcher holds for this iPhone's notifications, as it last told it: the Macs it watches, and from a
    /// watcher of 2026-12-23 on whether its alerts can go out.
    private(set) var piPush: Status.Push?

    /// What the watcher holds for notifications, or nil when it is out of reach or has no push key.
    @discardableResult private func watching() async -> Status.Push? {
        struct Answer: Decodable { var push: Status.Push?; var drive: Status.PiDrive?; var pi: Status.Pi? }
        guard let url = watcher.flatMap({ URL(string: "status", relativeTo: $0) }) else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 4)) else {
            piAnswering = false
            return nil
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let answer = try? decoder.decode(Answer.self, from: data)
        piAnswering = answer != nil
        if let drive = answer?.drive { piDrive = drive }
        if let pi = answer?.pi { self.pi = pi }
        if answer != nil { piPush = answer?.push }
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

    /// Gives the watcher this iPhone's token and the Macs marked always on, unless it has both already.
    func register(_ known: Status.Push? = nil) async {
        guard let deviceToken, let watcher, let topic = Bundle.main.bundleIdentifier,
              let team = Bundle.main.object(forInfoDictionaryKey: "FleetTeam") as? String else { return }
        var push = known
        if push == nil { push = await watching() }
        guard let push else { return }
        let mark = SHA256.hash(data: Data(deviceToken.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let watch = saved.filter { $0.alwaysOn && $0.watcher != true }.map { "\($0.machine.name)@\($0.name)" }.sorted()
        guard push.device != mark || push.watching != watch else { return }
        var parts = URLComponents()
        parts.path = "push/register"
        parts.queryItems = [URLQueryItem(name: "token", value: deviceToken), URLQueryItem(name: "topic", value: topic),
                            URLQueryItem(name: "team", value: team)] + watch.map { URLQueryItem(name: "watch", value: $0) }
        guard let url = parts.string.flatMap({ URL(string: $0, relativeTo: watcher) }) else { return }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "POST"
        _ = try? await URLSession.shared.data(for: request)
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
        saved.filter { $0.watcher != true }.map { Mac(saved: $0, fetched: answers[$0.name] ?? .waiting, pending: pending.contains($0.name)) }
    }

    /// Every Mac's warnings, then each always-on Mac that did not answer.
    var alerts: [Problem] {
        macs.flatMap(\.found) + macs.filter { $0.failure != nil && $0.saved.alwaysOn }.map {
            Problem(subject: $0.machine.name, detail: "not answering", level: .bad)
        }
    }

    /// Asks every Mac at once, or only the one `named`, and returns when all have answered. Each answer
    /// is shown as it lands, and until then a Mac keeps its last readings, dimmed.
    func refresh(unlessWithin seconds: Double = 0, named: String? = nil) async {
        guard Date().timeIntervalSince(askedAt) >= seconds else { return }
        if named == nil { askedAt = Date() }
        let asks = saved.filter { named == nil || $0.name == named }.map { mac in
            let name = mac.name, machine = mac.machine
            asked[name, default: 0] += 1
            let ask = asked[name]
            pending.insert(name)
            return Task {
                let answer = await fetch(machine)
                guard asked[name] == ask else { return }      // asked again since: that answer is the one to show
                answers[name] = answer
                pending.remove(name)
                if case .status(let status) = answer {
                    answeredAt = Date()
                    if let index = saved.firstIndex(where: { $0.name == name }) {
                        saved[index].title = status.host
                        saved[index].seen = status.time ?? Date()
                        saved[index].model = status.hardware?.model
                        if let subnet = status.network?.subnet { saved[index].subnet = subnet }
                    }
                } else if case .watcher = answer, let index = saved.firstIndex(where: { $0.name == name }) {
                    saved[index].watcher = true
                    saved[index].title = "Raspberry Pi"
                }
                settle(name, answer)
            }
        }
        for ask in asks { await ask.value }
        await watching()        // after the answers, which tell which entry is the Pi
    }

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
            Task { await follow() }
        }
        return worked
    }

    /// Ends a Mac's change once an answer shows how it went. A restart is over when the Mac has started up since it
    /// was sent; one the helper says an app stopped, or one still on its old start-up after two and a half minutes,
    /// was stopped on the Mac, as by an app that asks about unsaved work, which is shown for ten minutes. A sleep is over when the Mac answers.
    /// A restart that leaves the Mac not answering for a quarter of an hour is shown as not answering.
    private func settle(_ name: String, _ answer: Fetched) {
        guard let index = saved.firstIndex(where: { $0.name == name }), let change = saved[index].change else { return }
        let elapsed = Date().timeIntervalSince(change.since)
        if case .status(let status) = answer {
            if !change.restart || (status.uptimeS ?? .infinity) < elapsed + 30 || elapsed > 10 * 60 {
                saved[index].change = nil
            } else if elapsed > 150 || status.restartStoppedBy != nil {
                saved[index].change?.stopped = true
            }
        } else if change.restart && elapsed > 15 * 60 {
            saved[index].change = nil
        }
    }

    @ObservationIgnored private var following = false

    /// While a Mac is restarting, or has a restart sent minutes ago that it has not yet started up from, asks it
    /// every 5 seconds, so its card follows it down and back. Stops when none is, or when the app leaves the front.
    func follow() async {
        guard !following else { return }
        following = true
        defer { following = false }
        while let name = saved.first(where: { $0.change?.restart == true && $0.change?.stopped == false })?.name {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await refresh(named: name)
        }
        for name in saved.filter({ $0.change?.restart == false }).map(\.name) { await refresh(named: name) }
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
    /// nothing else says the packet arrived. Says whether it answered.
    func wake(_ mac: Mac) async -> Bool {
        guard let waker = waker(of: mac), await command(waker.machine, "wake/\(mac.machine.name)", key: key) else { return false }
        for _ in 0..<12 {
            try? await Task.sleep(for: .seconds(5))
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

    /// Pauses or resumes a Mac's unfinished downloads ("pause", "resume") or sets qBittorrent's download limit
    /// ("cap/5", in MB a second; "cap/0" for none), then asks that Mac again.
    func downloads(_ what: String, on mac: Mac) async -> Bool {
        let worked = await command(mac.machine, "downloads/\(what)", key: key, timeout: 20)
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
