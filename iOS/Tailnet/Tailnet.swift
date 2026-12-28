// Fleet's own Tailscale connection. Signed in once, the iPhone app is a device of its own on the tailnet and reaches the
// Macs through it, whether or not the Tailscale app's VPN is on. Tailscale runs inside the app (TailscaleKit, built from
// Tailscale's source by build-tailscalekit.sh), in user space: the rest of the phone does not go through it, and iOS asks
// for no VPN permission.
//
// What goes through it, while it is on:
// - the helpers' and the Pi's http (status, commands, pictures): URLSession through the SOCKS5 proxy the kit serves on
//   the phone's loopback, behind a password of its own (helperSession() in Shared/FleetStatus.swift);
// - Terminal and Files (SSH), Screen (VNC) and the knock that tells whether a Mac answers: a TCP connection the kit dials
//   itself and hands over as a socket (dial). SwiftNIO adopts it for SSH; TailnetStream reads and writes it for the
//   screen. Network's own SOCKS client is kept out of those: it can hold back what a server says first, and an SSH or
//   VNC server speaks first.
//
// TEST VERSION (Dec 28): turned on and off from the Macs sheet; every step is written down with its time in
// Documents/tailnet-readings.txt, for how long it takes to connect and what happens after the app has been away.

import Foundation
import Network
import TailscaleKit

@MainActor @Observable
final class Tailnet {
    static let shared = Tailnet()

    enum State: Equatable {
        case off
        case starting                       // up, not yet on the tailnet
        case needsLogin(URL?)               // waiting for the person to sign in, at that page once Tailscale gives it
        case running(name: String, address: String, tailnet: String)
        case failed(String)
    }

    private(set) var state: State = .off
    var isRunning: Bool { switch state { case .running: true; default: false } }
    /// What the test has seen, newest last: each line its time and what happened.
    private(set) var readings: [String] = []
    /// The peers as the kit sees them, by Tailscale address: whether it reaches each directly or through a relay.
    private(set) var paths: [String: String] = [:]

    /// On once signed in from this phone, until signed out. A UI test passes `-tailnetOn YES`.
    var on: Bool { UserDefaults.standard.bool(forKey: "tailnetOn") }

    /// The device name on the tailnet. A UI test passes `-tailnetHost` so a simulator is not taken for the phone.
    private var hostName: String { UserDefaults.standard.string(forKey: "tailnetHost") ?? "fleet-iphone" }

    nonisolated static let link = TailnetLink()
    private var started: Date?
    private var watching: Task<Void, Never>?
    /// When the wait for a sign-in was last renewed, and how many times (see renewSignInWait).
    private var renewed = Date.distantPast
    private var renewals = 0

    private init() {}

    /// Where the kit keeps this device's keys and its state between launches.
    nonisolated static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "tailnet", directoryHint: .isDirectory)
    }

    // MARK: Turning it on and off

    /// Starts the connection if it is on and not running: at launch, and on coming back to the front.
    func start(_ why: String) {
        guard on, watching == nil else { return }
        note("start (\(why))")
        state = .starting
        started = Date()
        let folder = Self.folder, host = hostName
        watching = Task {
            let opened = await Task.detached { () -> Result<Int32, TailnetError> in
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let sd = tailscale_new()
                guard sd >= 0 else { return .failure(.message("Tailscale did not start")) }
                tailscale_set_dir(sd, folder.path)
                tailscale_set_hostname(sd, host)
                let log = folder.appending(path: "tailscale.log").path
                let fd = open(log, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
                if fd >= 0 { tailscale_set_logfd(sd, fd) }
                guard tailscale_start(sd) == 0 else { return .failure(.message(Self.lastError(sd))) }
                return .success(sd)
            }.value
            switch opened {
            case .failure(let error):
                state = .failed(error.localizedDescription)
                note("failed to start: \(error.localizedDescription)")
                watching = nil
                return
            case .success(let sd):
                Self.link.set(handle: sd)
                note("kit started in \(since(started))")
            }
            await watch()
        }
    }

    /// Signs this phone in: turns the connection on, after which Tailscale gives the page to sign in at.
    func turnOn() {
        UserDefaults.standard.set(true, forKey: "tailnetOn")
        start("turned on")
    }

    /// Signs out and forgets this device's keys, so the next sign-in is a new device.
    func signOut() async {
        UserDefaults.standard.set(false, forKey: "tailnetOn")
        watching?.cancel()
        watching = nil
        let link = Self.link
        await Task.detached {
            if let sd = link.handle {
                Tailnet.logOut(link)
                tailscale_close(sd)
            }
            link.clear()
            try? FileManager.default.removeItem(at: Tailnet.folder)
        }.value
        state = .off
        paths = [:]
        note("signed out")
    }

    /// Stops and starts the kit, keeping the sign-in: for a proxy iOS took away while the app was in the background.
    private func restart(_ why: String) async {
        watching?.cancel()
        watching = nil
        let link = Self.link
        await Task.detached {
            if let sd = link.handle { tailscale_close(sd) }
            link.clear()
        }.value
        start(why)
    }

    /// On coming back to the front: the kit's proxy may have been taken away while the app was suspended (iOS reclaims
    /// a suspended app's listening sockets), which leaves every request failing. Then it starts afresh.
    func resume() async {
        guard on else { return }
        if case .needsLogin(.some) = state { return await renewSignInWait("came to the front") }
        guard let proxy = Self.link.proxy else { return start("came to the front") }
        let answers = await Task.detached { Self.answers(port: proxy.port) }.value
        note("came to the front: proxy \(answers ? "answers" : "gone")")
        if !answers { await restart("proxy gone after the background") }
    }

    /// Tailscale waits for the sign-in on one long request to its servers, and on iOS that connection has no keep-alives
    /// (Tailscale turns them off on phones). When the network drops it quietly while the sign-in page is out, a router
    /// forgetting an idle connection or the Wi-Fi coming back, the sign-in lands on Tailscale's side and the app never
    /// hears of it: twice in this test, each time with the sign-in made most of an hour after the page. Pausing the
    /// kit's link to Tailscale's servers and resuming it drops that request and makes a fresh one with the same keys,
    /// so the same page still works. Done every minute while the page is out, and on coming back to the front.
    private func renewSignInWait(_ why: String) async {
        guard let sd = Self.link.handle else { return }
        renewed = Date()
        renewals += 1
        let done = await Task.detached { Self.pauseAndResume(sd) }.value
        if !done || renewals == 1 || renewals % 10 == 0 || why != "a minute without the sign-in" {
            note("renewed the wait for the sign-in (\(why), \(renewals)×)\(done ? "" : ": the kit did not take it")")
        }
    }

    /// Reads the kit's status until it is on the tailnet, then now and then while the app is open.
    private func watch() async {
        var lastState = ""
        while !Task.isCancelled, let sd = Self.link.handle {
            let status = await Task.detached { Self.status(sd) }.value
            if let status {
                if status.backendState != lastState {
                    note("state \(status.backendState) at \(since(started))")
                    lastState = status.backendState
                }
                switch status.backendState {
                case "NeedsLogin", "NeedsMachineAuth":
                    let url = status.authURL.flatMap(URL.init(string:))
                    if state != .needsLogin(url) {
                        state = .needsLogin(url)
                        renewed = Date()
                        if let url { note("sign in at \(url.absoluteString)"); Self.write(url.absoluteString, to: "tailnet-auth-url.txt") }
                    } else if url != nil, Date().timeIntervalSince(renewed) >= 60 {
                        await renewSignInWait("a minute without the sign-in")
                    }
                case "Running":
                    if Self.link.proxy == nil {
                        let proxy = await Task.detached { Self.loopback(sd) }.value
                        guard let proxy else { state = .failed("Tailscale's proxy did not open"); break }
                        Self.link.set(proxy: proxy)
                        note("on the tailnet in \(since(started)), proxy on port \(proxy.port)")
                        if let target = UserDefaults.standard.string(forKey: "tailnetSpeed") { Task { await Self.speed(target) } }
                    }
                    state = .running(name: status.name, address: status.address, tailnet: status.tailnet)
                    paths = status.paths
                default:
                    if !isRunning { state = .starting }
                }
            }
            try? await Task.sleep(for: .seconds(isRunning ? 5 : 0.25))
        }
    }

    // MARK: What the test writes down

    func note(_ line: String) {
        let stamped = "\(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date())) \(line)"
        readings.append(stamped)
        if readings.count > 200 { readings.removeFirst(readings.count - 200) }
        Self.append(stamped)
        NSLog("tailnet: %@", line)
    }

    nonisolated static func record(_ line: String) {
        Task { @MainActor in Tailnet.shared.note(line) }
    }

    private func since(_ date: Date?) -> String {
        guard let date else { return "?" }
        return String(format: "%.2f s", Date().timeIntervalSince(date))
    }

    nonisolated private static func append(_ line: String) {
        let file = URL.documentsDirectory.appending(path: "tailnet-readings.txt")
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            try? Data((line + "\n").utf8).write(to: file)
        }
    }

    nonisolated private static func write(_ text: String, to name: String) {
        try? Data(text.utf8).write(to: URL.documentsDirectory.appending(path: name))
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
    var address: String
    var tailnet: String
    var paths: [String: String]
}

nonisolated struct TailnetProxy: Sendable {
    var port: UInt16
    var password: String
    var localAPIPassword: String
}

/// The kit's handle and proxy, read from any thread.
nonisolated final class TailnetLink: @unchecked Sendable {
    private let lock = NSLock()
    private var _handle: Int32?
    private var _proxy: TailnetProxy?
    private var _session: URLSession?

    var handle: Int32? { lock.withLock { _handle } }
    var proxy: TailnetProxy? { lock.withLock { _proxy } }
    var session: URLSession? { lock.withLock { _session } }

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
        }
    }

    func clear() {
        lock.withLock {
            _session?.invalidateAndCancel()
            _handle = nil
            _proxy = nil
            _session = nil
        }
    }
}

extension Tailnet {
    nonisolated static func lastError(_ sd: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 512)
        guard tailscale_errmsg(sd, &buffer, buffer.count) == 0 else { return "Tailscale gave no reason" }
        return String(cString: buffer)
    }

    nonisolated static func status(_ sd: Int32) -> TailnetStatus? {
        var out: UnsafeMutablePointer<CChar>?
        guard tailscale_status_json(sd, &out) == 0, let out else { return nil }
        defer { free(out) }
        let data = Data(bytes: out, count: strlen(out))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let me = json["Self"] as? [String: Any]
        let addresses = (json["TailscaleIPs"] as? [String]) ?? (me?["TailscaleIPs"] as? [String]) ?? []
        var paths: [String: String] = [:]
        for case let peer as [String: Any] in (json["Peer"] as? [String: Any])?.values.map({ $0 }) ?? [] {
            guard let address = (peer["TailscaleIPs"] as? [String])?.first(where: { $0.contains(".") }) else { continue }
            let host = peer["HostName"] as? String ?? address
            let direct = (peer["CurAddr"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let relay = (peer["Relay"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let online = peer["Online"] as? Bool ?? false
            paths[address] = "\(host): \(online ? "online" : "offline"), \(direct.map { _ in "direct" } ?? relay.map { "relay \($0)" } ?? "no path yet")"
        }
        return TailnetStatus(backendState: json["BackendState"] as? String ?? "?",
                             authURL: (json["AuthURL"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                             name: (me?["HostName"] as? String) ?? "",
                             address: addresses.first { $0.contains(".") } ?? "",
                             tailnet: ((json["CurrentTailnet"] as? [String: Any])?["Name"] as? String) ?? "",
                             paths: paths)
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
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// Logs this device out of the tailnet through the kit's LocalAPI, so its keys stop working at once.
    nonisolated static func logOut(_ link: TailnetLink) {
        guard let proxy = link.proxy else { return }
        _ = localAPI(proxy, "POST", "logout")
    }

    /// Pauses and resumes the kit's link to Tailscale's servers ("Sync" off, then on), keeping its keys and state.
    nonisolated static func pauseAndResume(_ sd: Int32) -> Bool {
        guard let local = loopback(sd) else { return false }
        return localAPI(local, "PATCH", "prefs", body: #"{"Sync":false,"SyncSet":true}"#)
            && localAPI(local, "PATCH", "prefs", body: #"{"Sync":true,"SyncSet":true}"#)
    }

    /// One call to the kit's LocalAPI on the phone's loopback; whether it answered 200 within 5 s.
    nonisolated static func localAPI(_ proxy: TailnetProxy, _ method: String, _ path: String, body: String? = nil) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(proxy.port)/localapi/v0/\(path)") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = method
        request.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")
        request.setValue("Basic " + Data(":\(proxy.localAPIPassword)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let answer = LocalAnswer()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        URLSession(configuration: configuration).dataTask(with: request) { _, response, _ in
            answer.finish((response as? HTTPURLResponse)?.statusCode == 200)
        }.resume()
        return answer.wait(seconds: 5)
    }
}

/// What a LocalAPI call answered, handed from URLSession's queue to the thread waiting on it.
private nonisolated final class LocalAnswer: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var ok = false

    func finish(_ ok: Bool) {
        self.ok = ok
        done.signal()
    }

    func wait(seconds: Double) -> Bool {
        done.wait(timeout: .now() + seconds) == .success && ok
    }
}

// MARK: - What goes through it

extension Tailnet {
    /// Whether the app's connections go through Fleet's own Tailscale: on from the Macs sheet, until signed out.
    nonisolated static var carries: Bool { UserDefaults.standard.bool(forKey: "tailnetOn") }

    /// Waits up to `seconds` for the kit to be on the tailnet, and gives its handle.
    nonisolated static func ready(within seconds: Double) async -> Int32? {
        let until = Date().addingTimeInterval(seconds)
        while true {
            if let sd = link.handle, link.proxy != nil { return sd }
            if Date() > until || Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The session for the helpers' http while the connection is on, once it is on the tailnet; nil while it is off.
    nonisolated static func session() async -> URLSession? {
        guard carries else { return nil }
        let asked = Date()
        guard await ready(within: 15) != nil, let session = link.session else {
            record("an http request waited 15 s and the connection was not up")
            return nil
        }
        let waited = Date().timeIntervalSince(asked)
        if waited > 0.2 { record(String(format: "an http request waited %.2f s for the connection", waited)) }
        return session
    }

    /// A TCP connection to `host`'s `port` across the tailnet, as a socket the caller owns. Throws RemoteError's
    /// refused when nothing listens there and unreachable when nothing answers in `seconds`.
    nonisolated static func dial(_ host: String, _ port: Int, within seconds: Double = 10) async throws -> Int32 {
        let asked = Date()
        guard let sd = await ready(within: 15) else { throw RemoteError.other("Fleet's Tailscale connection is not up.") }
        let address = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        let answer = DialAnswer()
        let socket: Int32 = try await withCheckedThrowingContinuation { waiting in
            answer.waiting = waiting
            Thread.detachNewThread {
                var fd: Int32 = -1
                if tailscale_dial(sd, "tcp", address, &fd) == 0 {
                    if !answer.give(.success(fd)) { close(fd) }       // too late: the caller has given up on it
                } else {
                    let reason = Tailnet.lastError(sd)
                    let refused = reason.localizedCaseInsensitiveContains("refused")
                    answer.give(.failure(refused ? RemoteError.refused(host, port) : RemoteError.other("Tailscale: \(reason)")))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { answer.give(.failure(RemoteError.unreachable(host))) }
        }
        record(String(format: "dialed %@ in %.2f s", address, Date().timeIntervalSince(asked)))
        return socket
    }
}

extension Tailnet {
    /// TEST: reads everything a TCP server at `target` ("host:port") sends, across the tailnet, and notes how fast it came.
    /// A UI test or a launch passes it as `-tailnetSpeed`.
    nonisolated static func speed(_ target: String) async {
        let parts = target.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]) else { return }
        do {
            let started = Date()
            let socket = try await dial(String(parts[0]), port)
            let total: Int = await withCheckedContinuation { done in
                Thread.detachNewThread {
                    var bytes = [UInt8](repeating: 0, count: 1 << 16), total = 0
                    while true {
                        let count = Darwin.read(socket, &bytes, bytes.count)
                        if count <= 0 { break }
                        total += count
                    }
                    Darwin.close(socket)
                    done.resume(returning: total)
                }
            }
            let seconds = Date().timeIntervalSince(started)
            record(String(format: "speed: %.1f MB in %.2f s, %.1f MB/s (%.0f Mbit/s)", Double(total) / 1e6, seconds,
                          Double(total) / 1e6 / seconds, Double(total) * 8 / 1e6 / seconds))
        } catch {
            record("speed: \(error.localizedDescription)")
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
