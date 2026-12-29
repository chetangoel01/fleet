// Sample computers: four made-up ones (two Macs, a Linux server and a Windows PC) that someone new to Fleet can look
// around with before setting up their own, and that App Review can use without any computer of Fleet's. Their answers
// are the files in iOS/Samples, brought up to now, and what is sent to them is acted out here and goes nowhere.

import Foundation

/// The sample computers, and what has been done to each since the app opened.
final class Samples {
    static let shared = Samples()

    /// The scheme of a sample computer's address: `fleet-sample://studio/status`. Nothing on the network has one.
    static let scheme = "fleet-sample"
    /// The key a sample computer takes, so that every command is offered. It opens nothing else.
    static let key = "fleet-sample-computers-take-this-key-and-no-other"
    /// By the names they answer with, as the site shows them (den, a Mac mini, added for its shots); the PC alone sleeps.
    static let computers: [(name: String, system: String?, alwaysOn: Bool)] = [
        ("studio", nil, true), ("den", nil, true), ("nas", "linux", true), ("gaming-pc", "windows", false),
    ]

    private var restarted: [String: Date] = [:]
    private var slept: [String: Date] = [:]
    private var locked: [String: Date] = [:]
    private var backedUp: [String: Date] = [:]
    private var held: [String: Date?] = [:]         // kept awake, until a time or (nil) until told otherwise
    private var started: [String: [String: Date]] = [:]

    /// How long a sample takes to come back from a restart, and how long one sent to sleep stays asleep, as if someone woke it.
    private static let restarting: TimeInterval = 12
    private static let asleep: TimeInterval = 30

    static func isSample(_ url: URL?) -> Bool { url?.scheme == scheme }

    /// A sample's answer to its status, with its times brought up to now and what was sent to it since the app opened.
    func answer(_ url: URL) async -> Fetched {
        try? await Task.sleep(for: .milliseconds(Int.random(in: 250...600)))       // the time a computer at home takes
        guard let name = url.host(), let file = Bundle.main.url(forResource: "sample-\(name)", withExtension: "json"),
              let data = try? Data(contentsOf: file),
              var status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failed("no sample by that name") }
        let now = Date()
        if let at = restarted[name], now.timeIntervalSince(at) < Self.restarting { return .failed("restarting (a sample computer)") }
        if let at = slept[name], now.timeIntervalSince(at) > 1.5, now.timeIntervalSince(at) < Self.asleep { return .failed("asleep (a sample computer)") }

        let then = (status["time"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? now
        status = Self.moved(status, by: now.timeIntervalSince(then)) as? [String: Any] ?? status
        status["phones"] = [keyMark(Self.key)]
        if let at = restarted[name] { status["uptime_s"] = now.timeIntervalSince(at) - Self.restarting + 3 }
        if let at = locked[name], now.timeIntervalSince(at) < 120 { status["locked"] = true }
        if var awake = status["awake"] as? [String: Any], awake["fleet"] != nil {
            if let until = held[name], until.map({ $0 > now }) ?? true {
                var kept: [String: Any] = ["on": true]
                if let until { kept["until"] = until.formatted(.iso8601) }
                awake["fleet"] = kept
            } else {
                awake["fleet"] = ["on": false]
            }
            status["awake"] = awake
        }
        if let at = backedUp[name], var machine = status["time_machine"] as? [String: Any] {
            let running = now.timeIntervalSince(at) < 20
            machine["running"] = running
            if !running { machine["latest"] = at.addingTimeInterval(20).formatted(.iso8601) }
            status["time_machine"] = machine
        }
        if let started = started[name], var containers = status["containers"] as? [String: Any], let items = containers["items"] as? [[String: Any]] {
            containers["items"] = items.map { item in
                guard let name = item["name"] as? String, let at = started[name] else { return item }
                var item = item
                item["state"] = "running"
                item["status"] = "Up \(max(1, Int(now.timeIntervalSince(at)))) seconds"
                return item
            }
            status["containers"] = containers
        }
        guard let moved = try? JSONSerialization.data(withJSONObject: status) else { return .failed("no sample by that name") }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        do { return .status(try decoder.decode(Status.self, from: moved)) } catch { return .failed("unexpected answer: \(error)") }
    }

    /// Acts out a command sent to a sample, which takes every one a computer of its kind does.
    func command(_ url: URL) async -> Bool {
        try? await Task.sleep(for: .milliseconds(Int.random(in: 300...700)))
        guard let name = url.host() else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        let now = Date()
        switch parts.first {
        case "power" where parts.last == "restart": restarted[name] = now; slept[name] = nil
        case "power" where parts.last == "sleep": slept[name] = now
        case "power" where parts.last == "lock": locked[name] = now
        case "backup": backedUp[name] = now
        case "awake" where parts.last == "off": held[name] = nil
        case "awake":
            let minutes = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems?.first { $0.name == "minutes" }?.value.flatMap(Int.init)
            held[name] = .some(minutes.map { now.addingTimeInterval(Double($0) * 60) })
        case "containers" where parts.count == 3: started[name, default: [:]][parts[1]] = now
        default: break      // fans, downloads, a wake packet: taken, and nothing on a sample shows them
        }
        return true
    }

    /// The same answer with every time in it moved on: the ISO dates, and the history's points, which start with theirs.
    private static func moved(_ value: Any, by offset: TimeInterval, key: String? = nil) -> Any {
        switch value {
        case let object as [String: Any]:
            return object.reduce(into: [String: Any]()) { $0[$1.key] = moved($1.value, by: offset, key: $1.key) }
        case let list as [Any] where key == "points":
            return list.map { point -> Any in
                guard var point = point as? [Double], !point.isEmpty else { return point }
                point[0] += offset.rounded()
                return point
            }
        case let list as [Any]:
            return list.map { moved($0, by: offset) }
        case let text as String:
            guard text.count == 20, let date = try? Date(text, strategy: .iso8601) else { return text }
            return date.addingTimeInterval(offset).formatted(.iso8601)
        default:
            return value
        }
    }
}
