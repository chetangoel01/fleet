// Fleet's own Tailscale connection. Signed in once, the iPhone app is a device of its own on the tailnet ("fleet-iphone")
// and reaches the Macs through it, whether or not the Tailscale app's VPN is on. Tailscale runs inside the app
// (TailscaleKit, built from Tailscale's source by build-tailscalekit.sh), in user space and only while Fleet is open: the
// rest of the phone does not go through it, and iOS asks for no VPN permission.
//
// What goes through it, once it is on the tailnet:
// - the helpers' and the Pi's http (status, commands, pictures): URLSession through the SOCKS5 proxy the kit serves on
//   the phone's loopback, behind a password of its own (helperSession(for:) in Shared/FleetStatus.swift);
// - Terminal and Files (SSH), Screen (VNC) and the knock that tells whether a Mac answers: a TCP connection the kit dials
//   itself and hands over as a socket (dial). SwiftNIO adopts it for SSH; TailnetStream reads and writes it for the
//   screen. Network's own SOCKS client is kept out of those: it can hold back what a server says first, and an SSH or
//   VNC server speaks first.
// Until the first sign-in, and while Tailscale has signed Fleet out, everything goes the phone's own way, as before.
//
// The sign-in (design A, picked 2026-12-28): a card on the overview while nothing answers and Fleet is not signed in,
// or a row in the Macs sheet, opens Tailscale's own page in iOS's sign-in sheet, which closes by itself once Fleet is
// on the tailnet. A green line on the overview says so for a few seconds; the Macs sheet then says how Fleet shows up
// in Tailscale and how each Mac is reached, and signs it out.

import AuthenticationServices
import Foundation
import Network
import OSLog
import TailscaleKit
import UIKit

@MainActor @Observable
final class Tailnet {
    static let shared = Tailnet()

    enum State: Equatable {
        case off                                    // not signed in
        case starting                               // signed in before, not yet back on the tailnet
        case signingIn(URL?)                        // the first sign-in: at that page, once Tailscale gives it
        case signedOut(URL?)                        // was on the tailnet until Tailscale signed it out (key expiry)
        case running(name: String, tailnet: String)
        case failed(String)
    }

    private(set) var state: State = .off
    var isRunning: Bool { if case .running = state { true } else { false } }
    /// Whether Fleet means to use its own connection: from the first tap on Sign In until Sign Out.
    var isOn: Bool { state != .off && Self.marked("on") }
    /// While a sign-in's sheet is out, or just closed and Fleet is asking Tailscale whether it went through.
    private(set) var signing = false
    /// When the last sign-in went through, for the overview's green line; cleared once that has gone.
    var joinedAt: Date?
    /// How each Mac is reached across the tailnet, by its address as saved, once asked (reach).
    private(set) var paths: [String: TailnetPath] = [:]
    /// The overview's card stays away until then after Not Now, or after a Sign Out: the start of the next day.
    private(set) var askAfter: Date

    nonisolated static let link = TailnetLink()
    private static let log = Logger(subsystem: "com.chetangoel.fleet.ios", category: "tailnet")
    private var watching: Task<Void, Never>?
    private var page: SignInPage?
    /// When the wait for a sign-in was last renewed (see renewSignInWait).
    private var renewed = Date.distantPast

    private init() {
        askAfter = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "tailnetAskAfter"))
        // UI tests: the green line as after a sign-in (-tailnetJustJoined YES), and a device Tailscale signed out, in
        // a folder of its own (-tailnetPretendSignedOut YES with -tailnetFolder).
        if UserDefaults.standard.bool(forKey: "tailnetJustJoined") { joinedAt = Date() }
        if UserDefaults.standard.bool(forKey: "tailnetPretendSignedOut"), UserDefaults.standard.string(forKey: "tailnetFolder") != nil {
            Self.prepareFolder()
            Self.mark("on")
            Self.mark("joined")
        }
    }

    // MARK: Where it keeps its state

    /// Where the kit keeps this device's keys and its state between launches, with Fleet's two marks: "on" from the first
    /// tap on Sign In, "joined" once it has been on the tailnet. Kept out of backups, so a restored phone does not come up
    /// as this one. A UI test passes `-tailnetFolder` to keep its own.
    nonisolated static var folder: URL {
        URL.applicationSupportDirectory.appending(path: UserDefaults.standard.string(forKey: "tailnetFolder") ?? "tailnet",
                                                  directoryHint: .isDirectory)
    }

    /// The device name on the tailnet. A UI test passes `-tailnetHost` so a simulator is not taken for the phone.
    private var hostName: String { UserDefaults.standard.string(forKey: "tailnetHost") ?? "fleet-iphone" }

    nonisolated private static func marked(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: name).path)
    }

    nonisolated private static func mark(_ name: String) {
        try? Data().write(to: folder.appending(path: name))
    }

    nonisolated private static func prepareFolder() {
        var url = Self.folder
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: Turning it on and off

    /// Starts the connection if it is on and not running: at launch, and on coming back to the front.
    func start(_ why: String) {
        guard watching == nil, Self.marked("on") else { return }
        let joined = Self.marked("joined")
        // A first sign-in that the app was closed in the middle of: nothing of it is kept, and the card asks again.
        if !joined && !signing {
            Self.log.notice("dropping an unfinished sign-in (\(why, privacy: .public))")
            try? FileManager.default.removeItem(at: Self.folder)
            return
        }
        Self.log.notice("start (\(why, privacy: .public))")
        set(joined ? .starting : .signingIn(nil))
        let folder = Self.folder, host = hostName, started = Date()
        watching = Task {
            let opened = await Task.detached { () -> Result<Int32, TailnetError> in
                let sd = tailscale_new()
                guard sd >= 0 else { return .failure(.message("Tailscale did not start.")) }
                tailscale_set_dir(sd, folder.path)
                tailscale_set_hostname(sd, host)
                // Tailscale's own log goes to a file beside its state, the last launch's only.
                let fd = open(folder.appending(path: "tailscale.log").path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
                if fd >= 0 { tailscale_set_logfd(sd, fd) }
                guard tailscale_start(sd) == 0 else { return .failure(.message(Self.lastError(sd))) }
                return .success(sd)
            }.value
            switch opened {
            case .failure(let error):
                set(.failed(error.localizedDescription))
                watching = nil
                return
            case .success(let sd):
                Self.link.set(handle: sd)
                Self.log.notice("kit started in \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) s")
            }
            await watch(since: started)
        }
    }

    /// Opened from the overview's card or the Macs sheet: starts the connection if it is off, then shows Tailscale's own
    /// page in iOS's sign-in sheet, which closes by itself once Fleet is on the tailnet. A first sign-in given up on
    /// leaves nothing behind.
    func signIn() async {
        guard !signing else { return }
        signing = true
        defer { signing = false }
        if !Self.marked("on") {
            Self.prepareFolder()
            Self.mark("on")
        }
        start("sign in")
        // The page, once Tailscale gives it: a second or two.
        let until = Date().addingTimeInterval(20)
        var url: URL?
        while url == nil, Date() < until, !isRunning {
            switch state {
            case .signingIn(let page?), .signedOut(let page?): url = page
            case .failed: break
            default: try? await Task.sleep(for: .milliseconds(100))
            }
            if case .failed = state { break }
        }
        if isRunning { return }
        guard let url else {
            var reason = "Tailscale did not answer. Is this iPhone online?"
            if case .failed(let said) = state { reason = said }
            // A first sign-in leaves nothing behind; a device Tailscale signed out keeps trying in the background.
            if !Self.marked("joined") {
                await close(keeping: false)
                set(.failed(reason))
            }
            return
        }
        let page = SignInPage()
        self.page = page
        await page.show(url)
        self.page = nil
        if isRunning { return }
        // Closed by hand: Tailscale may already have the sign-in, so Fleet asks again at once and gives it a moment.
        await renewSignInWait("the sign-in page closed")
        let given = Date().addingTimeInterval(8)
        while !isRunning, Date() < given { try? await Task.sleep(for: .milliseconds(250)) }
        if !isRunning, !Self.marked("joined") { await close(keeping: false) }
    }

    /// The overview's card: away until tomorrow.
    func notNow() {
        askAfter = Calendar.current.startOfDay(for: Date().addingTimeInterval(86_400))
        UserDefaults.standard.set(askAfter.timeIntervalSince1970, forKey: "tailnetAskAfter")
    }

    /// Whether the overview's card asks now: not signed in, or signed out by Tailscale, and not put off.
    var asks: Bool {
        guard Date() >= askAfter else { return false }
        switch state {
        case .off, .failed, .signedOut: return true
        default: return false
        }
    }

    /// Signs Fleet out of the tailnet and forgets this device's keys: the next sign-in is a new device. The card stays
    /// away for the day, as after Not Now.
    func signOut() async {
        await close(keeping: false, logOut: true)
        notNow()
    }

    /// Stops the kit; unless `keeping`, also forgets everything it kept, the marks included.
    private func close(keeping: Bool, logOut: Bool = false) async {
        page?.close()
        watching?.cancel()
        watching = nil
        let link = Self.link
        await Task.detached {
            if let sd = link.handle {
                if logOut, let proxy = link.proxy ?? Tailnet.loopback(sd) { _ = await Tailnet.localAPI(proxy, "POST", "logout") }
                tailscale_close(sd)
            }
            link.clear()
            if !keeping { try? FileManager.default.removeItem(at: Tailnet.folder) }
        }.value
        paths = [:]
        if !keeping { set(.off) }
        Self.log.notice("closed\(keeping ? "" : ", forgetting its keys", privacy: .public)")
    }

    /// On coming back to the front: the kit's proxy may have been taken away while the app was suspended (iOS reclaims
    /// a suspended app's listening sockets), which leaves every request failing. Then it starts afresh, in about two
    /// seconds. With the sign-in page out, the wait for it is renewed instead.
    func resume() async {
        guard Self.marked("on") else { return }
        switch state {
        case .signingIn(.some), .signedOut(.some): return await renewSignInWait("came to the front")
        default: break
        }
        guard let proxy = Self.link.proxy else { return start("came to the front") }
        let answers = await Task.detached { Self.answers(port: proxy.port) }.value
        Self.log.notice("came to the front: proxy \(answers ? "answers" : "gone", privacy: .public)")
        if !answers {
            await close(keeping: true)
            start("proxy gone after the background")
        }
    }

    /// Tailscale waits for the sign-in on one long request to its servers, and on iOS that connection has no keep-alives
    /// (Tailscale turns them off on phones). When the network drops it quietly while the page is out, a router forgetting
    /// an idle connection or the Wi-Fi coming back, the sign-in lands on Tailscale's side and the app never hears of it:
    /// three times in the test of 2026-12-28. Pausing the kit's link to Tailscale's servers and resuming it drops that
    /// request and makes a fresh one with the same keys, so the same page still works. Done every minute while the page
    /// is out, on coming back to the front, and when the sheet closes.
    private func renewSignInWait(_ why: String) async {
        guard let sd = Self.link.handle else { return }
        renewed = Date()
        let done = await Self.pauseAndResume(sd)
        Self.log.notice("renewed the wait for the sign-in (\(why, privacy: .public))\(done ? "" : ": the kit did not take it", privacy: .public)")
    }

    private func set(_ new: State) {
        guard new != state else { return }
        state = new
        switch new {
        case .running: Self.link.route = .tailnet
        case .starting: Self.link.route = .wait
        case .off, .signingIn, .signedOut, .failed: Self.link.route = .direct
        }
    }

    /// Reads the kit's status until it is on the tailnet, then every few seconds while the app is open.
    private func watch(since started: Date) async {
        var last = ""
        while !Task.isCancelled, let sd = Self.link.handle {
            if let status = await Task.detached(operation: { Self.status(sd) }).value {
                if status.backendState != last {
                    Self.log.notice("state \(status.backendState, privacy: .public) at \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) s")
                    last = status.backendState
                }
                switch status.backendState {
                case "NeedsLogin", "NeedsMachineAuth":
                    let url = status.authURL.flatMap(URL.init(string:))
                    let next: State = Self.marked("joined") ? .signedOut(url) : .signingIn(url)
                    if state != next {
                        set(next)
                        renewed = Date()
                    } else if url != nil, Date().timeIntervalSince(renewed) >= 60 {
                        await renewSignInWait("a minute without the sign-in")
                    }
                case "Running":
                    if Self.link.proxy == nil {
                        guard let proxy = await Task.detached(operation: { Self.loopback(sd) }).value else {
                            set(.failed("Tailscale's connection did not open."))
                            break
                        }
                        Self.link.set(proxy: proxy)
                        Self.log.notice("on the tailnet in \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) s")
                    }
                    let signedIn: Bool
                    switch state { case .signingIn, .signedOut: signedIn = true; default: signedIn = false }
                    if !Self.marked("joined") { Self.mark("joined") }
                    set(.running(name: status.name, tailnet: status.tailnet))
                    peers = status.peers
                    if signedIn {
                        joinedAt = Date()
                        page?.close()
                    }
                default:
                    if case .failed = state { set(Self.marked("joined") ? .starting : .signingIn(nil)) }
                }
            }
            try? await Task.sleep(for: .seconds(isRunning ? 5 : 0.25))
        }
    }

    // MARK: How each Mac is reached

    /// The tailnet's other devices, as of the last status.
    private var peers: [TailnetPeer] = []

    /// Finds each address (a Tailscale address or a name) among the tailnet's devices and pings it across, for the Macs
    /// sheet: direct or through a relay, and how long a ping took.
    func reach(_ addresses: [String]) async {
        guard isRunning, let sd = Self.link.handle, let proxy = Self.link.proxy else { return }
        if let status = await Task.detached(operation: { Self.status(sd) }).value { peers = status.peers }
        let peers = self.peers
        await withTaskGroup(of: (String, TailnetPath).self) { group in
            for address in addresses {
                group.addTask {
                    guard let peer = peers.first(where: { $0.matches(address) }) else { return (address, .notFound) }
                    guard peer.online else { return (address, .offline) }
                    return (address, await Self.ping(proxy, peer.address) ?? peer.path)
                }
            }
            for await (address, path) in group { paths[address] = path }
        }
    }
}

/// How the iPhone reaches one Mac across the tailnet.
nonisolated enum TailnetPath: Equatable, Sendable {
    case direct(Double?)                // seconds a ping took, when one came back
    case relay(Double?)
    case offline
    case notFound

    var words: String {
        func ms(_ seconds: Double?) -> String { seconds.map { " · \(Int(($0 * 1000).rounded())) ms" } ?? "" }
        switch self {
        case .direct(let seconds): return "direct" + ms(seconds)
        case .relay(let seconds): return "through a relay" + ms(seconds)
        case .offline: return "offline"
        case .notFound: return "not in this tailnet"
        }
    }

    var level: Level {
        switch self {
        case .direct: .ok
        case .relay: .warn
        case .offline, .notFound: .off
        }
    }
}

/// iOS's own sign-in sheet (ASWebAuthenticationSession) on Tailscale's page, with Safari's cookies, so a browser already
/// signed in to Tailscale needs one tap on Connect. Tailscale's page sends nothing back to the app: Fleet closes the sheet
/// itself once its status says it is on the tailnet.
@MainActor
private final class SignInPage: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func show(_ url: URL) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once(done)
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme("fleet-tailscale")) { _, _ in once.resume() }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() { once.resume() }
        }
        session = nil
    }

    func close() { session?.cancel() }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            return windows.first { $0.isKeyWindow && $0.windowLevel == .normal } ?? windows.first { $0.windowLevel == .normal } ?? ASPresentationAnchor()
        }
    }
}

/// A continuation resumed once, whoever comes first.
private nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?

    init(_ waiting: CheckedContinuation<Void, Never>) { self.waiting = waiting }

    func resume() {
        lock.lock()
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        waiting?.resume()
    }
}

// MARK: - The kit's C interface

nonisolated enum TailnetError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { text } else { nil } }
}

/// The parts of the kit's status the app uses.
nonisolated struct TailnetStatus {
    var backendState: String
    var authURL: String?
    var name: String
    var tailnet: String
    var peers: [TailnetPeer]
}

/// Another device on the tailnet, as the kit's status gives it.
nonisolated struct TailnetPeer: Sendable {
    var address: String                 // its Tailscale IPv4 address
    var addresses: [String]
    var host: String
    var dnsName: String                 // "mini.tail1234.ts.net"
    var online: Bool
    var direct: Bool
    var relay: Bool

    /// Whether a Mac saved as `saved`, an address or a name, is this device.
    func matches(_ saved: String) -> Bool {
        let saved = saved.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return addresses.contains(saved) || host.lowercased() == saved || dnsName == saved
            || dnsName.split(separator: ".").first.map(String.init) == saved
    }

    /// The way the status says, without a ping's time.
    var path: TailnetPath { direct ? .direct(nil) : relay ? .relay(nil) : .offline }
}

nonisolated struct TailnetProxy: Sendable {
    var port: UInt16
    var password: String
    var localAPIPassword: String
}

/// Which way the app's connections go: the phone's own (direct), across Fleet's Tailscale once it is up (wait), or across
/// it now (tailnet).
nonisolated enum TailnetRoute: Sendable { case direct, wait, tailnet }

/// The kit's handle and proxy, and the route, read from any thread.
nonisolated final class TailnetLink: @unchecked Sendable {
    private let lock = NSLock()
    private var _handle: Int32?
    private var _proxy: TailnetProxy?
    private var _session: URLSession?
    private var _socks: ProxyConfiguration?
    private var _pinned: [String: URLSession] = [:]     // by fingerprint, through the proxy (pinnedSession)
    private var _route = TailnetRoute.direct

    var handle: Int32? { lock.withLock { _handle } }
    var proxy: TailnetProxy? { lock.withLock { _proxy } }
    var session: URLSession? { lock.withLock { _session } }
    var route: TailnetRoute {
        get { lock.withLock { _route } }
        set { lock.withLock { _route = newValue } }
    }

    func set(handle: Int32) { lock.withLock { _handle = handle } }

    func set(proxy: TailnetProxy) {
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!)
        var socks = ProxyConfiguration(socksv5Proxy: endpoint)
        socks.applyCredential(username: "tsnet", password: proxy.password)
        socks.allowFailover = false             // never straight to the Mac behind the proxy's back
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.proxyConfigurations = [socks]
        let session = URLSession(configuration: configuration)
        lock.withLock {
            _proxy = proxy
            _session = session
            _socks = socks
            _pinned.values.forEach { $0.invalidateAndCancel() }
            _pinned = [:]
        }
    }

    /// A session through the proxy that talks only to the helper whose certificate has `pin`, one for each, kept until the
    /// proxy changes; nil while there is no proxy.
    func pinnedSession(_ pin: String) -> URLSession? {
        lock.withLock {
            if let session = _pinned[pin] { return session }
            guard let socks = _socks else { return nil }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.proxyConfigurations = [socks]
            let session = URLSession(configuration: configuration, delegate: PinCheck(pin: pin), delegateQueue: nil)
            _pinned[pin] = session
            return session
        }
    }

    func clear() {
        lock.withLock {
            _session?.invalidateAndCancel()
            _pinned.values.forEach { $0.invalidateAndCancel() }
            _handle = nil
            _proxy = nil
            _session = nil
            _socks = nil
            _pinned = [:]
        }
    }
}

extension Tailnet {
    nonisolated static func lastError(_ sd: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 512)
        guard tailscale_errmsg(sd, &buffer, buffer.count) == 0 else { return "Tailscale gave no reason." }
        return String(cString: buffer)
    }

    nonisolated static func status(_ sd: Int32) -> TailnetStatus? {
        var out: UnsafeMutablePointer<CChar>?
        guard tailscale_status_json(sd, &out) == 0, let out else { return nil }
        defer { free(out) }
        let data = Data(bytes: out, count: strlen(out))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let me = json["Self"] as? [String: Any]
        var peers: [TailnetPeer] = []
        for case let peer as [String: Any] in (json["Peer"] as? [String: Any])?.values.map({ $0 }) ?? [] {
            let addresses = peer["TailscaleIPs"] as? [String] ?? []
            guard let address = addresses.first(where: { $0.contains(".") }) else { continue }
            let nonEmpty = { (key: String) in ((peer[key] as? String) ?? "").isEmpty == false }
            peers.append(TailnetPeer(address: address, addresses: addresses, host: peer["HostName"] as? String ?? "",
                                     dnsName: ((peer["DNSName"] as? String) ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                                     online: peer["Online"] as? Bool ?? false, direct: nonEmpty("CurAddr"), relay: nonEmpty("Relay")))
        }
        return TailnetStatus(backendState: json["BackendState"] as? String ?? "?",
                             authURL: (json["AuthURL"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                             name: shownName(me),
                             tailnet: ((json["CurrentTailnet"] as? [String: Any])?["Name"] as? String) ?? "",
                             peers: peers)
    }

    /// The name Tailscale's admin page and the tailnet's other devices show: the first part of its MagicDNS name, which
    /// can differ from the name Fleet asked for (renamed there, or taken by another device), else that name.
    nonisolated private static func shownName(_ me: [String: Any]?) -> String {
        let dns = ((me?["DNSName"] as? String) ?? "").split(separator: ".").first.map(String.init) ?? ""
        return dns.isEmpty ? (me?["HostName"] as? String) ?? "" : dns
    }

    nonisolated static func loopback(_ sd: Int32) -> TailnetProxy? {
        var address = [CChar](repeating: 0, count: 64)
        var password = [CChar](repeating: 0, count: 33)
        var api = [CChar](repeating: 0, count: 33)
        guard tailscale_loopback(sd, &address, address.count, &password, &api) == 0 else { return nil }
        guard let port = String(cString: address).split(separator: ":").last.flatMap({ UInt16($0) }) else { return nil }
        return TailnetProxy(port: port, password: String(cString: password), localAPIPassword: String(cString: api))
    }

    /// Whether anything takes a connection on the phone's loopback at `port`.
    nonisolated static func answers(port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// Pauses and resumes the kit's link to Tailscale's servers ("Sync" off, then on), keeping its keys and state.
    nonisolated static func pauseAndResume(_ sd: Int32) async -> Bool {
        guard let local = loopback(sd), await localAPI(local, "PATCH", "prefs", body: #"{"Sync":false,"SyncSet":true}"#) != nil
        else { return false }
        return await localAPI(local, "PATCH", "prefs", body: #"{"Sync":true,"SyncSet":true}"#) != nil
    }

    /// A ping across the tailnet to `address`, as `tailscale ping` sends: the way it went and how long it took.
    nonisolated static func ping(_ proxy: TailnetProxy, _ address: String) async -> TailnetPath? {
        guard let data = await localAPI(proxy, "POST", "ping?ip=\(address)&type=disco", seconds: 5),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ((json["Err"] as? String) ?? "").isEmpty else { return nil }
        let seconds = json["LatencySeconds"] as? Double
        if !((json["Endpoint"] as? String) ?? "").isEmpty { return .direct(seconds) }
        if !((json["DERPRegionCode"] as? String) ?? "").isEmpty || !((json["PeerRelay"] as? String) ?? "").isEmpty { return .relay(seconds) }
        return nil
    }

    /// One call to the kit's LocalAPI on the phone's loopback: what it answered, when that was a 200 within `seconds`.
    nonisolated static func localAPI(_ proxy: TailnetProxy, _ method: String, _ path: String, body: String? = nil,
                                     seconds: Double = 5) async -> Data? {
        guard let url = URL(string: "http://127.0.0.1:\(proxy.port)/localapi/v0/\(path)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: seconds)
        request.httpMethod = method
        request.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")
        request.setValue("Basic " + Data(":\(proxy.localAPIPassword)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]       // the kit's own loopback, never through a proxy
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}

// MARK: - What goes through it

extension Tailnet {
    /// Whether the app's connections go across Fleet's own Tailscale: once it is on the tailnet, or while it is coming
    /// back to it. Not before the first sign-in, nor while Tailscale has signed it out.
    nonisolated static var carries: Bool { link.route != .direct }

    /// Waits up to `seconds` for the kit to be on the tailnet, and gives its handle; nil at once if it will not be.
    nonisolated static func ready(within seconds: Double) async -> Int32? {
        let until = Date().addingTimeInterval(seconds)
        while true {
            if let sd = link.handle, link.proxy != nil, link.route == .tailnet { return sd }
            if link.route == .direct || Date() > until || Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Whether a connection to `host` goes across Fleet's own Tailscale: a Tailscale address (100.64.0.0/10,
    /// fd7a:115c:a1e0::/48) or a name, which the tailnet looks up, while it carries the app's connections. Never this
    /// phone's loopback, a home network's address or a .local name, which only the phone's own network reaches.
    nonisolated static func carries(_ host: String) -> Bool {
        guard carries else { return false }
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if let v4 = IPv4Address(host) {
            let bytes = [UInt8](v4.rawValue)
            return bytes[0] == 100 && bytes[1] & 0xC0 == 64
        }
        if let v6 = IPv6Address(host) { return [UInt8](v6.rawValue).prefix(6) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] }
        return host != "localhost" && !host.hasSuffix(".local")
    }

    /// The session for `url` across Fleet's own Tailscale, once it is on the tailnet; nil to go the phone's own way.
    nonisolated static func session(for url: URL) async -> URLSession? {
        guard let host = url.host(), carries(host), await ready(within: 15) != nil else { return nil }
        return link.session
    }

    /// The session for a helper's home network port at a Tailscale address (`pinnedRoute`), across Fleet's own Tailscale,
    /// checking the helper's certificate against `pin`; nil to go the phone's own way.
    nonisolated static func pinnedSession(for url: URL, pin: String) async -> URLSession? {
        guard let host = url.host(), carries(host), await ready(within: 15) != nil else { return nil }
        return link.pinnedSession(pin)
    }

    /// A TCP connection to `host`'s `port` across the tailnet, as a socket the caller owns. Throws RemoteError's
    /// refused when nothing listens there and unreachable when nothing answers in `seconds`.
    nonisolated static func dial(_ host: String, _ port: Int, within seconds: Double = 10) async throws -> Int32 {
        guard let sd = await ready(within: 15) else { throw RemoteError.other("Fleet's Tailscale connection is not up.") }
        let address = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        let answer = DialAnswer()
        return try await withCheckedThrowingContinuation { waiting in
            answer.waiting = waiting
            Thread.detachNewThread {
                var fd: Int32 = -1
                if tailscale_dial(sd, "tcp", address, &fd) == 0 {
                    if !answer.give(.success(fd)) { Darwin.close(fd) }       // too late: the caller has given up on it
                } else {
                    let reason = Tailnet.lastError(sd)
                    let refused = reason.localizedCaseInsensitiveContains("refused")
                    answer.give(.failure(refused ? RemoteError.refused(host, port) : RemoteError.other("Tailscale: \(reason)")))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { answer.give(.failure(RemoteError.unreachable(host))) }
        }
    }
}

/// A dial's answer, taken once: the socket, or why not, whichever comes first of it and the time limit.
private nonisolated final class DialAnswer: @unchecked Sendable {
    var waiting: CheckedContinuation<Int32, Error>?
    private let lock = NSLock()

    @discardableResult func give(_ result: Result<Int32, Error>) -> Bool {
        lock.lock()
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        guard let waiting else { return false }
        waiting.resume(with: result)
        return true
    }
}
