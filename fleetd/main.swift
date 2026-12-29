// fleetd: answers "how is this Mac doing" as JSON on 127.0.0.1.
// It reads nothing until asked, apart from one timer that counts processor and network use for
// the last three hours' graphs. See README.md.

import AppKit
import CryptoKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import Network
import SystemConfiguration

// MARK: Settings

var port: UInt16 = 4790
var dockerSocketOverride: String?
/// Where the key a command must carry is kept. Fleet on a Mac writes it; `--key-file` points a scratch helper at another.
var keyFile = NSHomeDirectory() + "/Library/Application Support/Fleet/key"
// Tailscale's tool: the app's, or Homebrew's where Tailscale runs as Homebrew's daemon (m1-server since 2026-12-02).
// --tailscale names a stand-in, for the check.
var tailscaleTool = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale"]
    .first(where: FileManager.default.isExecutableFile(atPath:)) ?? "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
/// How long after the Mac starts up the helper will start a stopped Tailscale. `--reconnect-window` sets it, for the check.
var reconnectWindow = 900
var sleepTool = ["/usr/bin/pmset", "sleepnow"]     // --sleep-tool names a stand-in, for the check
var restartTool = ["/usr/bin/osascript", "-e", "tell application \"System Events\" to restart"]   // --restart-tool names a stand-in, for the check
var applyProfile = ["/usr/bin/sudo", "-n", "/Library/Application Support/Cooler/apply-profile"]   // --apply-profile names a stand-in, for the check
var lockTool: [String]?                             // --lock-tool names a stand-in, for the check
var backupTool = "/usr/bin/tmutil"                  // --backup-tool names a stand-in, for the check
/// Where Fleet on this Mac keeps what waking each other Mac takes (FleetMenu.swift's `links`). `--links-file` names another, for the check.
var linksFile = NSHomeDirectory() + "/Library/Preferences/com.chetangoel.fleet.plist"
var wakePort: UInt16 = 9                            // "discard", where wake packets are sent by custom; --wake-port names another, for the check
/// What loginwindow tells every app when a logout or restart is stopped by an app that would not quit (the app's
/// bundle ID is the notice's object), and when that logout is cancelled. `--logout-notices` puts a prefix of the
/// check's own in place of `com.apple`, so the check never sends Apple's own notices.
var logoutNotices = "com.apple"
/// The list of keys sshd lets into this account: an iPhone's key goes there once the person at this Mac allows it.
/// `--authorized-keys` names another file, for the check.
var authorizedKeysFile = NSHomeDirectory() + "/.ssh/authorized_keys"
/// Where sshd keeps this Mac's SSH identity, whose public halves the status gives. `--host-keys` names another folder, for the check.
var hostKeyFolder = "/etc/ssh"
/// The answer to "Allow this iPhone?" that `--allow-answer yes` or `no` gives in place of the person at this Mac, for
/// the check. Nil, as launchd starts the helper, asks on this Mac's screen.
var allowAnswer: Bool?
/// How long `--allow-answer` takes to answer a pairing, so a UI test sees the six digits first: `--pair-delay` seconds.
var pairDelay = 0.0
/// The port the helper also answers on over the networks this Mac is on, its home Wi‑Fi first: 4792, encrypted with
/// this helper's own certificate, and found by Bonjour as `_fleet._tcp`. There an iPhone pairs with this Mac (below) and
/// then asks it everything with its own key; nothing is answered without one but the pairing itself and this Mac's
/// picture. `--lan-port` names another port, 0 turns it off; `--lan-address` keeps it to one address, and `--no-bonjour`
/// leaves it unadvertised, for the check.
var lanPort: UInt16 = 4792
var lanAddress: String?
var bonjour = true

var once = false
var waking: String?
var picturing = false
/// The release this helper came from, which Xcode writes into the binary from project.yml.
let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"

var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--port": port = UInt16(arguments.next() ?? "") ?? port
    case "--docker-socket": dockerSocketOverride = arguments.next()
    case "--key-file": keyFile = arguments.next() ?? keyFile
    case "--apply-profile": applyProfile = [arguments.next() ?? ""]
    case "--tailscale": tailscaleTool = arguments.next() ?? tailscaleTool
    case "--reconnect-window": reconnectWindow = Int(arguments.next() ?? "") ?? reconnectWindow
    case "--sleep-tool": sleepTool = [arguments.next() ?? ""]
    case "--restart-tool": restartTool = [arguments.next() ?? ""]
    case "--lock-tool": lockTool = [arguments.next() ?? ""]
    case "--backup-tool": backupTool = arguments.next() ?? backupTool
    case "--links-file": linksFile = arguments.next() ?? linksFile
    case "--wake-port": wakePort = UInt16(arguments.next() ?? "") ?? wakePort
    case "--logout-notices": logoutNotices = arguments.next() ?? logoutNotices
    case "--authorized-keys": authorizedKeysFile = arguments.next() ?? authorizedKeysFile
    case "--host-keys": hostKeyFolder = arguments.next() ?? hostKeyFolder
    case "--allow-answer": allowAnswer = arguments.next() == "yes"
    case "--pair-delay": pairDelay = Double(arguments.next() ?? "") ?? 0
    case "--lan-port": lanPort = UInt16(arguments.next() ?? "") ?? lanPort
    case "--lan-address": lanAddress = arguments.next()
    case "--no-bonjour": bonjour = false
    case "--once": once = true
    case "--wake": waking = arguments.next() ?? ""
    case "--picture": picturing = true
    default:
        FileHandle.standardError.write(Data("fleetd: unknown argument \(argument)\n".utf8))
        exit(2)
    }
}

// Started by launchd there is nowhere for a complaint to go, so it goes to a log of the helper's own.
let underLaunchd = getppid() == 1
if underLaunchd { freopen(NSHomeDirectory() + "/Library/Logs/fleetd.log", "a", stderr) }

// MARK: Helpers

struct Failure: Error { let message: String }

final class Box<T> { var value: T?; init() {} }

/// One queue owns the helper's state: the connections, the history, the keep-awake hold, the snapshot. The readings
/// that need none of it are taken side by side off this queue (see `status`), so what they share has a lock of its own.
let work = DispatchQueue(label: "fleetd.work")
let counters = NSLock()
var spawned = 0
var requests = 0

/// A reading that could not be taken. Never reported as zero or "down".
func unknown(_ message: String) -> [String: Any] { ["state": "unknown", "error": message] }

func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

func oneDecimal(_ value: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.1f", value)) }

func sysctlValue<T>(_ name: String, _ initial: T) -> T? {
    var value = initial
    var size = MemoryLayout<T>.size
    let read = withUnsafeMutablePointer(to: &value) { sysctlbyname(name, $0, &size, nil, 0) == 0 }
    return read ? value : nil
}

/// Runs `body` on another thread and gives up after `seconds`.
func within<T>(_ seconds: Double, _ body: @escaping () -> T) -> T? {
    let box = Box<T>()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async { box.value = body(); done.signal() }
    return done.wait(timeout: .now() + seconds) == .success ? box.value : nil
}

/// A pipe, or a failure when the helper has no file left to make one with, which `Pipe` cannot report. With the
/// readings taken side by side, a helper allowed few open files (the soak's fd-limit case allows 20) can run out.
/// No other tool started meanwhile inherits either end: only the tool a pipe is made for gets a copy of its end.
func makePipe() throws -> (reading: FileHandle, writing: FileHandle) {
    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { throw Failure(message: "pipe: \(String(cString: strerror(errno)))") }
    for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    return (FileHandle(fileDescriptor: ends[0], closeOnDealloc: true), FileHandle(fileDescriptor: ends[1], closeOnDealloc: true))
}

/// Runs a tool and returns what it printed. The tool is stopped at the deadline, unless `stopAtDeadline` is false:
/// then the deadline only ends the wait, and the tool is left to finish.
func run(_ tool: String, _ toolArguments: [String], environment: [String: String] = [:], includeErrors: Bool = false,
         input: Data? = nil, mustSucceed: Bool = false, stopAtDeadline: Bool = true, timeout: Double) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = toolArguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    let output = try makePipe()
    let entry = try input.map { _ in try makePipe() }
    process.standardInput = entry?.reading ?? FileHandle.nullDevice
    process.standardOutput = output.writing
    process.standardError = includeErrors ? output.writing : FileHandle.nullDevice
    try process.run()
    // The tool has its own copies now. Ours of the ends it uses are closed, or reading its output would never end.
    try? output.writing.close()
    try? entry?.reading.close()
    if let entry, let input {    // a few hundred bytes at most, which the pipe holds whether or not the tool reads them
        try? entry.writing.write(contentsOf: input)
        try? entry.writing.close()
    }
    counters.lock(); spawned += 1; counters.unlock()

    // The reader owns the pipe: it reads until the tool lets go of its end, then closes ours.
    // Closing it from this thread while that read was still going crashed the helper on 2026-11-18,
    // the first time a tool ran past its deadline.
    let reading = output.reading
    let box = Box<Data>()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        box.value = (try? reading.readToEnd()) ?? Data()
        try? reading.close()
        done.signal()
        withExtendedLifetime(process) {}    // a tool left to finish keeps its Process until then
    }
    guard done.wait(timeout: .now() + timeout) == .success else {
        let name = URL(fileURLWithPath: tool).lastPathComponent
        guard stopAtDeadline else { throw Failure(message: "\(name) still running after \(Int(timeout)) s, left to finish") }
        process.terminate()
        let pid = process.processIdentifier   // a tool that ignores the polite request is killed
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { if process.isRunning { kill(pid, SIGKILL) } }
        throw Failure(message: "\(name) timed out after \(Int(timeout)) s")
    }
    if mustSucceed {
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(message: "\(URL(fileURLWithPath: tool).lastPathComponent) ended with status \(process.terminationStatus)") }
    }
    return String(decoding: box.value ?? Data(), as: UTF8.self)
}

// MARK: Readings taken in-process

let host = mach_host_self()

/// Memory in use, as Activity Monitor's "Memory Used": what is installed less the free pages and
/// the files the system keeps cached. Within 0.1 GB of Activity Monitor on a 48 GB Mac (2026-11-18).
func memoryUsedPct() -> Int? {
    var counts = vm_statistics64()
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let read = withUnsafeMutablePointer(to: &counts) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics64(host, HOST_VM_INFO64, $0, &size) }
    }
    guard read == KERN_SUCCESS, let installed = sysctlValue("hw.memsize", UInt64(0)), installed > 0,
          let page = sysctlValue("hw.pagesize", Int64(0)) else { return nil }
    // The free count includes the speculative pages, which are also among the cached files.
    let spare = Double(counts.free_count) - Double(counts.speculative_count) + Double(counts.external_page_count)
    return Int(((1 - spare * Double(page) / Double(installed)) * 100).rounded())
}

func memory() -> [String: Any] {
    guard let used = memoryUsedPct(), let level = sysctlValue("kern.memorystatus_level", Int32(0)),
          let swap = sysctlValue("vm.swapusage", xsw_usage()) else { return unknown("sysctl failed") }
    // free_pct is the kernel's own measure of how close the Mac is to running short, which is what
    // a warning should follow; it is not the rest of used_pct.
    return ["state": "ok", "used_pct": used, "free_pct": Int(level),
            "swap_used_mb": Int(swap.xsu_used / 1_048_576), "swap_total_mb": Int(swap.xsu_total / 1_048_576)]
}

/// Open files across the whole Mac against the kernel's limit, and how many vnodes (the
/// kernel's entries for files in use) are still free. Every open file pins a vnode, and
/// the vnode limit is the lower one: on 2026-11-18 m1-server ran out of vnodes with open
/// files at half their limit, and every program on it failed with "too many open files in system".
func openFiles() -> [String: Any] {
    guard let open = sysctlValue("kern.num_files", Int32(0)),
          let limit = sysctlValue("kern.maxfiles", Int32(0)),
          let freeVnodes = sysctlValue("kern.free_vnodes", Int32(0)),
          let vnodeLimit = sysctlValue("kern.maxvnodes", Int32(0)) else { return unknown("sysctl failed") }
    // The kernel makes vnodes as files are opened, up to its limit, and only then takes free ones back: what is left
    // is the free ones and those not made yet. Read as 64 bits, which also takes a 32-bit count; where the count made
    // cannot be read, the free ones alone, as before.
    let made = sysctlValue("kern.num_vnodes", Int64(0)).map { Int($0) } ?? Int(vnodeLimit)
    return ["state": "ok", "open": Int(open), "limit": Int(limit),
            "vnodes_free": Int(freeVnodes) + max(0, Int(vnodeLimit) - made), "vnodes_limit": Int(vnodeLimit)]
}

func uptimeSeconds() -> Any {
    guard let boot = sysctlValue("kern.boottime", timeval()) else { return NSNull() }
    return Int(Date().timeIntervalSince1970) - boot.tv_sec
}

func power() -> [String: Any] {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != 0 else { return ["state": "none"] }
    defer { IOObjectRelease(service) }
    var unmanaged: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let properties = unmanaged?.takeRetainedValue() as? [String: Any] else { return unknown("battery registry unreadable") }
    var result: [String: Any] = ["state": "ok"]
    if properties["BatteryInstalled"] as? Bool == true {
        result["battery_pct"] = properties["CurrentCapacity"] as? Int ?? NSNull()
        result["charging"] = properties["IsCharging"] as? Bool ?? false
    }
    result["on_adapter"] = properties["ExternalConnected"] as? Bool ?? false
    if let telemetry = properties["PowerTelemetryData"] as? [String: Any] {
        // Adapter input in milliwatts: on a charging laptop this includes charging.
        if let input = telemetry["SystemPowerIn"] as? Int { result["watts_in"] = oneDecimal(Double(input) / 1000) }
        if let load = telemetry["SystemLoad"] as? Int { result["watts_load"] = oneDecimal(Double(load) / 1000) }
    }
    return result
}

func disks() -> [String: Any] {
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey,
                                  .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]
    let found: [[String: Any]]? = within(3) {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                           options: [.skipHiddenVolumes]) ?? []
        return volumes.compactMap { url -> [String: Any]? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsLocal == true,
                  let total = values.volumeTotalCapacity, total > 0 else { return nil }
            // A read-only volume, such as a mounted disk image, is as full as it was made and never fills: shown, it read
            // as a drive with no room left. The startup disk is read-only too, a sealed system volume that shares its
            // space with the data volume, and is the one kept.
            if values.volumeIsReadOnly == true, url.path != "/" { return nil }
            return ["name": values.volumeName ?? url.lastPathComponent, "path": url.path,
                    "free_gb": oneDecimal(Double(values.volumeAvailableCapacity ?? 0) / 1e9),
                    "total_gb": oneDecimal(Double(total) / 1e9),
                    "internal": values.volumeIsInternal ?? false]
        }
    }
    guard let found else { return unknown("volume list timed out after 3 s") }
    return ["state": "ok", "items": found]
}

// MARK: Containers, read from the socket Docker Desktop or OrbStack answers on

func dockerSocketPath() -> String? {
    if let dockerSocketOverride { return dockerSocketOverride }
    for path in [NSHomeDirectory() + "/.docker/run/docker.sock", "/var/run/docker.sock"] {
        var info = stat()
        if stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK { return path }
    }
    return nil
}

/// Whose engine answers on a socket. OrbStack links Docker's usual path to a socket of its own.
func engineName(_ socketPath: String) -> String {
    URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().path.contains("/.orbstack/") ? "OrbStack" : "Docker"
}

func waitFor(_ descriptor: Int32, _ events: Int32, until deadline: Date) -> Bool {
    var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
    return poll(&entry, 1, Int32(max(0, deadline.timeIntervalSinceNow * 1000))) > 0
}

/// One HTTP request over a Unix socket: a GET, or a POST when there is a JSON body. Every
/// step shares one deadline, because a hung Docker engine accepts the connection and then never answers.
/// The reply ends when the engine closes the connection, which OrbStack does only when asked to.
func unixRequest(socketPath: String, path: String, body: Data? = nil, timeout: Double) throws -> Data {
    let deadline = Date().addingTimeInterval(timeout)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw Failure(message: "socket: \(String(cString: strerror(errno)))") }
    defer { close(descriptor) }
    _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure(message: "socket path too long") }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if connected != 0 {
        guard errno == EINPROGRESS else { throw Failure(message: "connect: \(String(cString: strerror(errno)))") }
        guard waitFor(descriptor, POLLOUT, until: deadline) else { throw Failure(message: "no answer within \(Int(timeout)) s") }
    }

    var request = Array("\(body == nil ? "GET" : "POST") \(path) HTTP/1.0\r\nHost: docker\r\nConnection: close\r\n".utf8)
    if let body { request += Array("Content-Type: application/json\r\nContent-Length: \(body.count)\r\n".utf8) }
    request += Array("\r\n".utf8) + Array(body ?? Data())
    guard send(descriptor, request, request.count, 0) == request.count else {
        throw Failure(message: "send: \(String(cString: strerror(errno)))")
    }

    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        guard waitFor(descriptor, POLLIN, until: deadline) else { throw Failure(message: "no answer within \(Int(timeout)) s") }
        let count = recv(descriptor, &buffer, buffer.count, 0)
        if count == 0 { break }
        if count < 0 {
            if errno == EAGAIN || errno == EINTR { continue }
            throw Failure(message: "recv: \(String(cString: strerror(errno)))")
        }
        reply.append(buffer, count: count)
    }

    guard let split = reply.range(of: Data("\r\n\r\n".utf8)) else { throw Failure(message: "reply was not HTTP") }
    let head = String(decoding: reply[..<split.lowerBound], as: UTF8.self)
    let statusParts = head.prefix { $0 != "\r" }.split(separator: " ")
    // 204 and 304 are how the engine answers a container told to start or restart: done, or already so.
    guard statusParts.count > 1, ["200", "201", "204", "304"].contains(statusParts[1]) else {
        throw Failure(message: "engine answered HTTP \(statusParts.count > 1 ? String(statusParts[1]) : "?")")
    }
    let body = Data(reply[split.upperBound...])
    return head.lowercased().contains("transfer-encoding: chunked") ? try dechunk(body) : body
}

func dechunk(_ data: Data) throws -> Data {
    var result = Data()
    var rest = data[...]
    while let lineEnd = rest.range(of: Data("\r\n".utf8)) {
        let sizeText = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self).prefix { $0 != ";" }
        guard let size = Int(sizeText, radix: 16) else { throw Failure(message: "bad chunk size") }
        if size == 0 { return result }
        let start = lineEnd.upperBound
        guard rest.endIndex - start >= size else { throw Failure(message: "reply cut short") }
        result.append(rest[start..<(start + size)])
        rest = rest[min(start + size + 2, rest.endIndex)...]
    }
    return result
}

func containers() -> [String: Any] {
    guard let socketPath = dockerSocketPath() else { return ["state": "none"] }
    let engine = engineName(socketPath)
    do {
        let body = try unixRequest(socketPath: socketPath, path: "/containers/json?all=1", timeout: 3)
        guard let list = try JSONSerialization.jsonObject(with: body) as? [[String: Any]] else {
            throw Failure(message: "engine reply was not a container list")
        }
        let items = list.map { container -> [String: Any] in
            let name = ((container["Names"] as? [String])?.first ?? "?").drop { $0 == "/" }
            let ports = Set(((container["Ports"] as? [[String: Any]]) ?? []).compactMap { $0["PublicPort"] as? Int }).sorted()
            return ["name": String(name), "state": container["State"] as? String ?? "?",
                    "status": container["Status"] as? String ?? "", "ports": ports]
        }
        return ["state": "ok", "engine": engine, "items": items.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }]
    } catch let failure as Failure {
        return unknown(failure.message).merging(["engine": engine]) { $1 }
    } catch {
        return unknown(error.localizedDescription).merging(["engine": engine]) { $1 }
    }
}

/// Runs one fixed command inside a running container, through the engine, and returns what it printed and how it
/// ended (nil when the engine did not say). The container is named by the helper, never by a request. Creating and
/// inspecting the command get 2 s each; running it gets `timeout`.
func inContainer(_ container: String, _ command: [String], timeout: Double) throws -> (output: Data, exit: Int?) {
    guard let socketPath = dockerSocketPath() else { throw Failure(message: "no container engine") }
    let create = try JSONSerialization.data(withJSONObject: ["AttachStdout": true, "Tty": true, "Cmd": command])
    let created = try unixRequest(socketPath: socketPath, path: "/containers/\(container)/exec", body: create, timeout: 2)
    guard let id = (try JSONSerialization.jsonObject(with: created) as? [String: Any])?["Id"] as? String,
          !id.isEmpty, id.allSatisfy(\.isHexDigit) else {
        throw Failure(message: "engine did not start the command")
    }
    let start = try JSONSerialization.data(withJSONObject: ["Detach": false, "Tty": true])
    let output = try unixRequest(socketPath: socketPath, path: "/exec/\(id)/start", body: start, timeout: timeout)
    let inspected = (try? unixRequest(socketPath: socketPath, path: "/exec/\(id)/json", timeout: 2))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    return (output, inspected?["ExitCode"] as? Int)
}

/// qBittorrent's web interface as seen from inside its container, where it answers without a password.
let qbittorrentAPI = "http://127.0.0.1:8080/api/v2"

/// What qBittorrent says of its unfinished downloads and of its transfers: one command in its container that prints
/// both as one document. `wget -T` gives each question its own limit, so a hung qBittorrent cannot leave one running
/// per status. "downloading" is qBittorrent's word for every unfinished download, paused, stalled and queued ones too.
func askQBittorrent() throws -> (torrents: [[String: Any]], transfer: [String: Any]?) {
    let script = """
        printf '{"torrents":'; wget -T 2 -qO- '\(qbittorrentAPI)/torrents/info?filter=downloading' || printf null
        printf ',"transfer":'; wget -T 2 -qO- '\(qbittorrentAPI)/transfer/info' || printf null; printf '}'
        """
    let (output, _) = try inContainer("qbittorrent", ["sh", "-c", script], timeout: 3)
    guard let answer = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
          let torrents = answer["torrents"] as? [[String: Any]] else {
        throw Failure(message: "qBittorrent did not answer with a list")
    }
    // The media selector on m1-server adds probe downloads under `selector-probe` and removes them itself; its
    // SwiftBar menu leaves them out, and so do the status and Pause All.
    return (torrents.filter { $0["category"] as? String != "selector-probe" }, answer["transfer"] as? [String: Any])
}

/// qBittorrent's state for an unfinished download, in fewer words. qBittorrent 5 says stopped where 4 said paused.
func downloadState(_ state: String?) -> String {
    switch state ?? "" {
    case "stalledDL": "stalled"         // no one to fetch from
    case "pausedDL", "stoppedDL": "paused"
    case "queuedDL": "queued"
    case "checkingDL", "checkingResumeData", "allocating", "moving": "checking"
    case "error", "missingFiles": "error"
    default: "downloading"              // downloading, metaDL, forcedDL, forcedMetaDL
    }
}

/// Downloads in progress. qBittorrent's web interface answers without a password only from inside its own
/// container, so the question is put there, through Docker. Each download's category is qBittorrent's own (the one
/// Radarr, Sonarr or whoever added it gave it), which the apps sort into movies, TV and books. With them come the
/// speed of all of them, the download limit in force (0 for none) and what Radarr and Sonarr have yet to import.
func downloads(_ containers: [String: Any]) -> [String: Any] {
    // With the containers unread, whether qBittorrent runs is not known either, which is not the same as no downloads.
    if containers["state"] as? String == "unknown" { return unknown("the containers could not be read") }
    let running = (containers["items"] as? [[String: Any]])?.contains {
        $0["name"] as? String == "qbittorrent" && $0["state"] as? String == "running"
    }
    guard running == true, dockerSocketPath() != nil else { return ["state": "none"] }
    do {
        let (torrents, transfer) = try askQBittorrent()
        let items = torrents.map { torrent -> [String: Any] in
            var item: [String: Any] = [
                "name": torrent["name"] as? String ?? "?",
                "pct": Int(((torrent["progress"] as? Double ?? 0) * 100).rounded(.down)),
                "bytes_per_s": torrent["dlspeed"] as? Int ?? 0,
                "state": downloadState(torrent["state"] as? String),
                "category": torrent["category"] as? String ?? "",
            ]
            if let size = torrent["size"] as? Int, size > 0 { item["size_bytes"] = size }
            // qBittorrent reports 100 days when it cannot estimate.
            if let eta = torrent["eta"] as? Int, eta < 8_640_000 { item["eta_s"] = eta }
            return item
        }
        var result: [String: Any] = [
            "state": "ok", "items": items.sorted { ($0["pct"] as? Int ?? 0) > ($1["pct"] as? Int ?? 0) },
            // Paused when every unfinished download is, which is what Pause All leaves.
            "paused": !items.isEmpty && items.allSatisfy { $0["state"] as? String == "paused" },
            "imports": slowImports.current(),
        ]
        // A helper that reports the limit takes the commands below; without qBittorrent's transfers it reports neither.
        if let transfer {
            result["bytes_per_s"] = transfer["dl_info_speed"] as? Int ?? 0
            result["cap_bytes_per_s"] = transfer["dl_rate_limit"] as? Int ?? 0
        }
        return result
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown(error.localizedDescription)
    }
}

/// The apps whose queues say what is waiting to be imported: each container's name, the port it listens on by
/// default and its interface's version. The app's own settings, read inside its container, give the port, the URL
/// base and the API key, which never leaves the container.
let importers = [("radarr", 7878, "v3"), ("sonarr", 8989, "v3")]

/// What Radarr and Sonarr have downloaded and not yet imported: waiting, importing, blocked (it needs a
/// person, such as a release that matched nothing) or failed, with the app's first reason. A path in a reason is
/// left out, as the Syncthing reading leaves out paths. Read at most every 30 s (`slowImports`): a queue changes
/// slowly, and each app is one more command run in a container.
func imports() -> [String: Any] {
    let list = containers()
    if list["state"] as? String == "unknown" { return unknown("the containers could not be read") }
    let running = Set(((list["items"] as? [[String: Any]]) ?? []).filter { $0["state"] as? String == "running" }
        .compactMap { $0["name"] as? String })
    let present = importers.filter { running.contains($0.0) }
    guard !present.isEmpty else { return ["state": "none"] }
    let words = ["importPending": "waiting", "importing": "importing", "importBlocked": "blocked", "failedPending": "failed"]
    let path = try! NSRegularExpression(pattern: #"(^|\s)/\S+"#)
    var items: [[String: Any]] = [], failed: [String] = []
    for (name, port, version) in present {
        let script = """
            c=/config/config.xml; v() { sed -n "s:.*<$1>\\(.*\\)</$1>.*:\\1:p" "$c" | head -n 1; }
            p=$(v Port); u="http://127.0.0.1:${p:-\(port)}$(v UrlBase)/api/\(version)/queue?pageSize=100&apikey=$(v ApiKey)"
            wget -T 2 -qO- "$u" 2>/dev/null || curl -fsS -m 2 "$u"
            """
        guard let output = try? inContainer(name, ["sh", "-c", script], timeout: 3).output,
              let page = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
              let records = page["records"] as? [[String: Any]] else {
            failed.append(name)
            continue
        }
        for record in records {
            guard let state = (record["trackedDownloadState"] as? String).flatMap({ words[$0] }) else { continue }
            var item: [String: Any] = ["app": name, "title": record["title"] as? String ?? "?", "state": state]
            let reasons = ((record["statusMessages"] as? [[String: Any]]) ?? []).flatMap { $0["messages"] as? [String] ?? [] }
            if let reason = reasons.first ?? record["errorMessage"] as? String, !reason.isEmpty {
                let range = NSRange(reason.startIndex..., in: reason)
                item["reason"] = path.stringByReplacingMatches(in: reason, range: range, withTemplate: "$1…")
            }
            items.append(item)
        }
    }
    if failed.count == present.count { return unknown("\(failed.joined(separator: ", ")) did not answer with a queue") }
    var result: [String: Any] = ["state": "ok", "items": Array(items.prefix(20))]
    if !failed.isEmpty { result["error"] = "\(failed.joined(separator: ", ")) did not answer with a queue" }
    return result
}

let slowImports = Slow(maxAge: 30, read: imports)

/// The download limits Fleet for iPhone offers, in MB a second (a million bytes, as the apps show speeds); 0 is none.
let downloadCaps = [0, 1, 2, 5, 10, 25]

/// POSTs one form to qBittorrent's interface from inside its container, trying each of `paths` in turn until one is
/// taken. The form is the helper's own: a number from `downloadCaps`, or ids qBittorrent gave.
func qbittorrentPost(_ paths: [String], _ form: String) -> Bool {
    paths.contains { path in
        (try? inContainer("qbittorrent", ["wget", "-T", "4", "-qO-", "--post-data", form, "\(qbittorrentAPI)/\(path)"], timeout: 6))?.exit == 0
    }
}

/// "/downloads/pause", "/downloads/resume" or "/downloads/cap/<MB a second>" as the work to do, or nil when the command
/// is none of them. Pause and resume touch only unfinished downloads, by the ids qBittorrent gave them, so a finished
/// one that qBittorrent stopped once it had seeded enough stays stopped. The cap is qBittorrent's download limit for
/// all of them, the one in force (the alternative limit while that is switched on), from a fixed list. Only the
/// command's name and one of those numbers come from the request.
func downloadCommand(_ target: String) -> (() -> Bool)? {
    let capPrefix = "/downloads/cap/"
    if target.hasPrefix(capPrefix) {
        let given = String(target.dropFirst(capPrefix.count))
        guard let cap = Int(given), String(cap) == given, downloadCaps.contains(cap) else { return nil }
        return { qbittorrentPost(["transfer/setDownloadLimit"], "limit=\(cap * 1_000_000)") }
    }
    guard target == "/downloads/pause" || target == "/downloads/resume" else { return nil }
    let pause = target == "/downloads/pause"
    return {
        guard let torrents = try? askQBittorrent().torrents else { return false }
        let ids = torrents.compactMap { $0["hash"] as? String }.filter { [40, 64].contains($0.count) && $0.allSatisfy(\.isHexDigit) }
        guard !ids.isEmpty else { return true }     // nothing unfinished, so nothing to do
        // qBittorrent 5 calls them stop and start, 4 only pause and resume: the first that is taken counts.
        guard qbittorrentPost(pause ? ["torrents/stop", "torrents/pause"] : ["torrents/start", "torrents/resume"],
                              "hashes=" + ids.joined(separator: "|")) else { return false }
        // qBittorrent lists a stop or a start only at its next refresh, about a second later (1.25 s on m1-server,
        // 2026-12-10), and the apps ask for the status as soon as this answers: answered at once, that status still
        // said running after Pause All, and the 5-second snapshot kept saying it, so the button turned back. So the
        // answer waits until qBittorrent lists the change, for up to 4 seconds; one that never shows (an error that a
        // stop does not clear) only makes it slower.
        let sent = Set(ids)
        for _ in 0..<16 {
            usleep(250_000)
            guard let now = try? askQBittorrent().torrents else { break }
            let ours = now.filter { sent.contains($0["hash"] as? String ?? "") }
            if ours.allSatisfy({ (downloadState($0["state"] as? String) == "paused") == pause }) { break }
        }
        return true
    }
}

// MARK: Syncthing, asked through its own interface on this Mac

/// Trusts one certificate only: the one Syncthing made for itself and keeps beside its settings.
final class OnlyTrusts: NSObject, URLSessionDelegate {
    let certificate: Data?

    init(pem: String?) {
        let lines = (pem ?? "").split(separator: "\n").drop { !$0.hasPrefix("-----BEGIN") }.dropFirst().prefix { !$0.hasPrefix("-----END") }
        certificate = Data(base64Encoded: lines.joined(), options: .ignoreUnknownCharacters)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let trust = challenge.protectionSpace.serverTrust, let certificate,
           let sent = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first, SecCertificateCopyData(sent) as Data == certificate {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// Each shared folder's state on this Mac, and which of the other devices are connected. The key that
/// Syncthing wants is read from its settings for each status and only ever sent to 127.0.0.1. Device IDs,
/// paths and Syncthing's own error texts, which hold paths, stay out of the status.
func syncthing() -> [String: Any] {
    let home = NSHomeDirectory() + "/Library/Application Support/Syncthing/"
    guard FileManager.default.fileExists(atPath: home + "config.xml") else { return ["state": "none"] }
    let deadline = Date().addingTimeInterval(3)
    let settings = URLSessionConfiguration.ephemeral
    settings.connectionProxyDictionary = [:]    // never through a proxy
    let session = URLSession(configuration: settings, delegate: OnlyTrusts(pem: try? String(contentsOfFile: home + "https-cert.pem", encoding: .utf8)), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
        let config = try XMLDocument(contentsOf: URL(fileURLWithPath: home + "config.xml"))
        func elements(_ name: String) throws -> [XMLElement] { try config.nodes(forXPath: "/configuration/" + name).compactMap { $0 as? XMLElement } }
        guard let gui = try elements("gui").first,
              let port = gui.elements(forName: "address").first?.stringValue?.split(separator: ":").last.flatMap({ UInt16($0) }),
              let key = gui.elements(forName: "apikey").first?.stringValue else { throw Failure(message: "settings unreadable") }
        let base = "\(gui.attribute(forName: "tls")?.stringValue == "true" ? "https" : "http")://127.0.0.1:\(port)/rest/"

        func ask(_ path: String) throws -> [String: Any] {
            guard let url = URL(string: base + path) else { throw Failure(message: "settings unreadable") }
            var request = URLRequest(url: url)
            request.setValue(key, forHTTPHeaderField: "X-API-Key")
            let box = Box<Result<Data, Failure>>()
            let done = DispatchSemaphore(value: 0)
            session.dataTask(with: request) { data, response, error in
                let code = (response as? HTTPURLResponse)?.statusCode
                if let data, code == 200 {
                    box.value = .success(data)
                } else if (error as? URLError)?.code == .cannotConnectToHost {
                    box.value = .failure(Failure(message: "not running"))
                } else {
                    box.value = .failure(Failure(message: code.map { "answered HTTP \($0)" } ?? error?.localizedDescription ?? "no answer"))
                }
                done.signal()
            }.resume()
            guard done.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow)) == .success, let result = box.value else {
                throw Failure(message: "no answer within 3 s")
            }
            guard let reply = try JSONSerialization.jsonObject(with: result.get()) as? [String: Any] else { throw Failure(message: "reply unreadable") }
            return reply
        }

        // This Mac is among the devices in the settings but not among the connections.
        let connections = try ask("system/connections")["connections"] as? [String: [String: Any]] ?? [:]
        let devices = try elements("device").compactMap { device -> [String: Any]? in
            guard let id = device.attribute(forName: "id")?.stringValue, let connection = connections[id] else { return nil }
            return ["name": device.attribute(forName: "name")?.stringValue ?? "?", "connected": connection["connected"] as? Bool ?? false]
        }
        let folders = try elements("folder").compactMap { folder -> [String: Any]? in
            guard let id = folder.attribute(forName: "id")?.stringValue,
                  let query = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
            let label = folder.attribute(forName: "label")?.stringValue ?? ""
            let name = label.isEmpty ? id : label
            if folder.elements(forName: "paused").first?.stringValue == "true" { return ["name": name, "state": "paused"] }
            let status = try ask("db/status?folder=" + query)
            return ["name": name, "state": status["state"] as? String ?? "?", "need_items": status["needTotalItems"] as? Int ?? 0,
                    "need_bytes": status["needBytes"] as? Int ?? 0, "errors": status["errors"] as? Int ?? 0]
        }
        return ["state": "ok", "folders": folders, "devices": devices]
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown("settings or reply unreadable")
    }
}

// MARK: Scheduled assistant jobs, read from the apps' own files

/// Jobs the Claude and Codex apps run on a schedule on this Mac, switched on ones only.
/// Both apps' files are undocumented, so anything unreadable is skipped, not reported.
/// Prompts, folders and session ids stay out of the status.
func schedules() -> [String: Any] {
    let files = FileManager.default
    var items: [[String: Any]] = []

    // Claude keeps one scheduled-tasks.json per account and organisation.
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let sessions = NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions"
    for account in (try? files.contentsOfDirectory(atPath: sessions)) ?? [] {
        for organisation in (try? files.contentsOfDirectory(atPath: "\(sessions)/\(account)")) ?? [] {
            guard let data = files.contents(atPath: "\(sessions)/\(account)/\(organisation)/scheduled-tasks.json"),
                  let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tasks = document["scheduledTasks"] as? [[String: Any]] else { continue }
            for task in tasks where task["enabled"] as? Bool == true {
                guard let name = task["displayName"] as? String ?? task["id"] as? String else { continue }
                var item: [String: Any] = ["app": "Claude", "name": name]
                if let cron = task["cronExpression"] as? String { item["schedule"] = cron }
                if let once = task["fireAt"] as? Double { item["next_run"] = iso(Date(timeIntervalSince1970: once / 1000)) }
                if let last = (task["lastRunAt"] as? String).flatMap(fractional.date) { item["last_run"] = iso(last) }
                items.append(item)
            }
        }
    }

    // Codex keeps one automation.toml per automation.
    let automations = NSHomeDirectory() + "/.codex/automations"
    for id in (try? files.contentsOfDirectory(atPath: automations)) ?? [] {
        guard let text = try? String(contentsOfFile: "\(automations)/\(id)/automation.toml", encoding: .utf8) else { continue }
        func value(_ key: String) -> String? {
            text.split(separator: "\n").first { $0.hasPrefix("\(key) = ") }
                .map { $0.dropFirst(key.count + 3).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        guard value("status") == "ACTIVE" else { continue }
        var item: [String: Any] = ["app": "Codex", "name": value("name") ?? id]
        if let rule = value("rrule") { item["schedule"] = rule }
        items.append(item)
    }
    return ["state": "ok", "items": items.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }]
}

// MARK: Readings that need a system tool

/// The app a background job is part of, where its program is inside one: "AltTab" for com.lwouis.alt-tab-macos, whose
/// program is /Applications/AltTab.app/Contents/MacOS/AltTab. The Mac app lists such a job apart and does not count it as
/// a failure, since it is that app's business: AltTab's agent, exit 78, was a failure of its own on every Mac it ran on
/// (2026-12-23). Asked only of the jobs that failed, which are few. `launchctl list LABEL` prints the job as an old-style
/// property list, its program among the quoted paths ("Program" = "/Applications/AltTab.app/…";).
func appOf(_ label: String) -> String? {
    guard let text = try? run("/bin/launchctl", ["list", label], timeout: 2),
          let bundle = text.firstMatch(of: /"(\/[^"]*?\.app)\//)?.1.split(separator: "/").last else { return nil }
    let name = String(bundle.dropLast(4))
    return name.isEmpty ? nil : name
}

func jobs() -> [String: Any] {
    do {
        let text = try run("/bin/launchctl", ["list"], mustSucceed: true, timeout: 3)
        var count = 0
        var failed: [[String: Any]] = []
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t")
            guard fields.count == 3, !fields[2].hasPrefix("com.apple."), !fields[2].hasPrefix("application.") else { continue }
            count += 1
            // The helper's own job is left out: it leaves with 1 after every upgrade so that launchd starts the new copy.
            if let status = Int(fields[1]), status != 0, fields[2] != "com.chetangoel.fleetd" {
                var job: [String: Any] = ["label": String(fields[2]), "last_exit": status, "running": fields[0] != "-"]
                if let app = appOf(String(fields[2])) { job["app"] = app }
                failed.append(job)
            }
        }
        return ["state": "ok", "count": count, "failed": failed]
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown(error.localizedDescription)
    }
}

// MARK: Keeping this Mac awake

/// The one thing the helper does when told to. The choice is kept in a file, because the helper
/// restarts with every upgrade and the Mac should stay awake through that.
let awakeFile = NSHomeDirectory() + "/Library/Application Support/Fleet/awake-until"
/// When to stop keeping this Mac awake, as unix time. 0 is "until told to stop"; nil is "not keeping it awake".
var awakeUntil = (try? String(contentsOfFile: awakeFile, encoding: .utf8)).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
var awakeAssertion = IOPMAssertionID(0)

func keepAwake(until: Double?) {
    awakeUntil = until
    if let until {
        try? FileManager.default.createDirectory(atPath: (awakeFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? String(until).write(toFile: awakeFile, atomically: true, encoding: .utf8)
    } else {
        try? FileManager.default.removeItem(atPath: awakeFile)
    }
    holdOrRelease()
    lastSnapshot = nil  // the next status shows the change
}

/// Makes what macOS is told match the choice, and ends a timed one. Run at start and on the sampler's 20 s tick.
func holdOrRelease() {
    if let until = awakeUntil, until != 0, until <= Date().timeIntervalSince1970 { return keepAwake(until: nil) }
    if awakeUntil != nil, awakeAssertion == 0 {
        // The same request `caffeinate -i` makes: no sleep while idle. The display may still sleep.
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "Kept awake from Fleet" as CFString, &awakeAssertion)
    } else if awakeUntil == nil, awakeAssertion != 0 {
        IOPMAssertionRelease(awakeAssertion)
        awakeAssertion = 0
    }
}

/// Sends the packet that wakes a sleeping Mac: six 0xFF bytes, then its hardware address sixteen
/// times, to everyone on each network this Mac is on, three times over since nothing confirms a
/// broadcast arrived. Only a Mac on the sleeper's own network can deliver it. Returns why it could not.
func wake(_ address: String) -> String? {
    let bytes = address.split(separator: ":", omittingEmptySubsequences: false).compactMap { $0.count == 2 ? UInt8($0, radix: 16) : nil }
    guard bytes.count == 6, address.count == 17 else { return "\"\(address)\" is not a hardware address" }
    let packet = [UInt8](repeating: 0xFF, count: 6) + [[UInt8]](repeating: bytes, count: 16).joined()
    let everyone = counts().broadcasts
    guard !everyone.isEmpty else { return "this Mac is on no network" }
    let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
    defer { close(socket) }
    var on: Int32 = 1
    setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
    var refused: String?
    for round in 0..<3 {
        if round > 0 { usleep(100_000) }
        for network in everyone {
            var to = sockaddr_in()
            to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            to.sin_family = sa_family_t(AF_INET)
            to.sin_port = wakePort.bigEndian
            inet_pton(AF_INET, network, &to.sin_addr)
            let sent = withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(socket, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if sent != packet.count { refused = "sending to \(network): \(String(cString: strerror(errno)))" }
        }
    }
    return refused
}

/// What a command asks for, such as "/awake/on", or nil for a request that is not a command: it must be a
/// POST with an X-Fleet header and no Origin. A web page cannot add the header without first asking the
/// helper's leave, which is never given, and a browser puts Origin on every request a page sends this way.
/// `lines` are the request line and the headers, and nothing after the blank line that ends them.
func commandTarget(_ lines: [String]) -> String? {
    let headers = lines.dropFirst().map { $0.lowercased() }
    let request = (lines.first ?? "").split(separator: " ")
    guard request.count == 3, request[0] == "POST", headers.contains(where: { $0.hasPrefix("x-fleet:") }),
          !headers.contains(where: { $0.hasPrefix("origin:") }) else { return nil }
    return String(request[1])
}

/// The key every command but keep-awake must carry, or nil when this Mac has none: 32 characters at least, so a
/// file that is empty or cut short is no key. Read at each use, so a key saved a moment ago counts at once.
func commandKey() -> String? {
    let key = (try? String(contentsOfFile: keyFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return key.utf8.count >= 32 ? key : nil
}

/// Whether a request carries this Mac's key in its X-Fleet-Key header, or the key of an iPhone let in by pairing.
func keyed(_ lines: [String]) -> Bool {
    guard let value = header(lines, "X-Fleet-Key") else { return false }
    if let key = commandKey(), sameSecret(value, key) { return true }
    return phoneKeyed(value)
}

/// Whether a key given is this one. Every byte is compared, so how long the answer takes does not say how much of a
/// guess was right.
func sameSecret(_ given: String, _ wanted: String) -> Bool {
    let given = Array(given.utf8), wanted = Array(wanted.utf8)
    return given.count == wanted.count && zip(given, wanted).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
}

/// What the status says of the key, so an iPhone can tell that its own is this Mac's without sending it: the
/// first eight characters of its SHA-256, from which the key cannot be worked out.
func keyMark() -> String? { commandKey().map(mark) }

/// The first eight characters of a secret's SHA-256: enough to tell whether two are the same, and nothing to work it out from.
func mark(_ secret: String) -> String {
    SHA256.hash(data: Data(secret.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
}

/// Carries out "/awake/on", "/awake/on?minutes=120" or "/awake/off", and says whether the command was one of them.
func awakeCommand(_ target: String) -> Bool {
    let timed = "/awake/on?minutes="
    if target == "/awake/off" {
        keepAwake(until: nil)
    } else if target == "/awake/on" {
        keepAwake(until: 0)
    } else if target.hasPrefix(timed), let minutes = Double(target.dropFirst(timed.count)), (1...10080).contains(minutes) {
        keepAwake(until: Date().timeIntervalSince1970 + minutes * 60)
    } else {
        return false
    }
    return true
}

/// "/containers/<name>/start" or "/containers/<name>/restart" as the work to do, or nil when the command is
/// neither. The work says whether the engine did it. The name is only compared with the engine's own list:
/// what is sent to the engine is the id it gave for that name, so nothing from the request reaches it.
func containerCommand(_ target: String) -> (() -> Bool)? {
    let parts = target.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 4, parts[0].isEmpty, parts[1] == "containers", ["start", "restart"].contains(parts[3]) else { return nil }
    let name = "/" + parts[2], action = parts[3]
    return {
        guard let socketPath = dockerSocketPath(),
              let body = try? unixRequest(socketPath: socketPath, path: "/containers/json?all=1", timeout: 3),
              let list = try? JSONSerialization.jsonObject(with: body) as? [[String: Any]],
              let id = list.first(where: { ($0["Names"] as? [String])?.first == name })?["Id"] as? String,
              !id.isEmpty, id.allSatisfy(\.isHexDigit) else { return false }
        // A restart waits for the container to stop: 10 seconds, unless it was made with another wait. With the
        // list before it, the answer is out before the 20 seconds a connection is given.
        return (try? unixRequest(socketPath: socketPath, path: "/containers/\(id)/\(action)", body: Data(), timeout: 15)) != nil
    }
}

/// "/fans/automatic" or "/fans/<a profile's name>" as the work to do, or nil when the command is neither. The
/// work says whether Cooler switched. Only a name comes from the request: the curve is the one this helper was
/// built with (Shared/FanProfiles.swift), handed to Cooler's own root script, which checks it again before it
/// touches the fans and which its sudo rule lets an admin run without a password.
func fanCommand(_ target: String) -> (() -> Bool)? {
    let prefix = "/fans/"
    guard target.hasPrefix(prefix) else { return nil }
    let name = target.dropFirst(prefix.count), profile = fanProfiles.first { fanPath($0.name) == name }
    guard name == "automatic" || profile != nil else { return nil }
    // A switch still going at 18 s is answered 502 and left to finish: stopped there, Cooler's script could be cut off
    // halfway, before its clean-up had put back the setup it found.
    return {
        (try? run(applyProfile[0], Array(applyProfile.dropFirst()) + [profile == nil ? "automatic" : "curve"],
                  input: Data((profile?.edit ?? "").utf8), mustSucceed: true, stopAtDeadline: false, timeout: 18)) != nil
    }
}

/// "/power/sleep", the Apple menu's Sleep, as the work to do, or nil when the command is not that. The work only says
/// whether the Mac will sleep; it sleeps a second after the answer is out (`afterAnswer`). A hold that keeps the Mac
/// awake does not stop it: that is against sleeping when idle, and comes back when the Mac wakes. A Mac set never to
/// sleep refuses, as macOS would: m1-server, on 2026-12-02, answered that it would sleep and stayed awake.
func sleepCommand(_ target: String) -> (() -> Bool)? {
    guard target == "/power/sleep" else { return nil }
    return { !sleepDisabled() }
}

/// What a command that was carried out leaves for a second after its answer is out, or nil. Sleep is put off until
/// then: put off from the end of the work instead, it could come first, while a status held up the answer.
func afterAnswer(_ target: String) -> (() -> Void)? {
    guard target == "/power/sleep" else { return nil }
    return { _ = try? run(sleepTool[0], Array(sleepTool.dropFirst()), timeout: 10) }
}

/// "/power/restart" as the work to do, or nil when the command is not that. System Events is asked for a restart, as
/// the Apple menu's Restart asks: apps are told to quit, and one with unsaved changes can stop it. macOS asks on this
/// Mac's screen, once, whether the helper may control System Events; until that is allowed the work fails.
func restartCommand(_ target: String) -> (() -> Bool)? {
    guard target == "/power/restart", !restartTurnedOff() else { return nil }
    return { (try? run(restartTool[0], Array(restartTool.dropFirst()), mustSucceed: true, timeout: 15)) != nil }
}

/// Whether Restart is turned off for the iPhones on this Mac, in the Fleet menu's iPhones: a file beside the key while it
/// is. Read on each command, so it takes effect at once, and a restart is then refused as any unknown command is.
func restartTurnedOff() -> Bool {
    FileManager.default.fileExists(atPath: ((keyFile as NSString).deletingLastPathComponent as NSString).appendingPathComponent("no-restart"))
}

/// Whether this Mac's screen is locked, as its login session says.
func screenLocked() -> Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
}

/// "/power/lock" as the work to do, or nil when the command is not that: the screen is locked as Control-Command-Q
/// locks it, and the display is then put to sleep. The work says the session reads locked, not that it was asked.
/// macOS has no public call for this: the one used is the login framework's own, which the menu bar's Lock Screen
/// uses. Should a later macOS drop it, the work fails.
func lockCommand(_ target: String) -> (() -> Bool)? {
    guard target == "/power/lock" else { return nil }
    return {
        if let lockTool { return (try? run(lockTool[0], Array(lockTool.dropFirst()), mustSucceed: true, timeout: 10)) != nil }
        guard let login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY),
              let lock = dlsym(login, "SACLockScreenImmediate") else { return false }
        _ = unsafeBitCast(lock, to: (@convention(c) () -> Int32).self)()
        for _ in 0..<10 {
            if screenLocked() {
                _ = try? run("/usr/bin/pmset", ["displaysleepnow"], timeout: 5)
                return true
            }
            usleep(300_000)
        }
        return false
    }
}

/// Whether Time Machine is backing up now.
func backingUp() -> Bool {
    (try? run(backupTool, ["status"], timeout: 3))?.contains("Running = 1;") == true
}

/// "/backup/start", Time Machine's Back Up Now, as the work to do, or nil when the command is not that. The work
/// says a backup is running, not that `tmutil` took the request: on a Mac with no backup disk it takes it, exit 0,
/// and starts nothing (m5-macbook, 2026-12-02). Asked while one runs, it leaves that one running.
func backupCommand(_ target: String) -> (() -> Bool)? {
    guard target == "/backup/start" else { return nil }
    return {
        guard (try? run(backupTool, ["startbackup"], mustSucceed: true, timeout: 10)) != nil else { return false }
        for _ in 0..<10 {
            if backingUp() { return true }
            usleep(500_000)
        }
        return false
    }
}

/// The Macs this one can wake, each name with its hardware address: those Fleet on this Mac remembers as last seen
/// on a network this Mac is on now, since the packet reaches no further.
func wakeable() -> [String: String] {
    let links = NSDictionary(contentsOfFile: linksFile)?["links"] as? [String: [String: String]] ?? [:]
    let here = Set(counts().subnets.values)
    return links.compactMapValues { link in link["subnet"].map(here.contains) == true ? link["mac"] : nil }
}

/// "/wake/<a Mac's name>" as the work to do, or nil when this Mac can wake no Mac of that name. Only a name comes
/// from the request: the hardware address is the one Fleet on this Mac remembered, which goes into the packet and
/// nowhere else. The work says the packet was sent; nothing says a broadcast arrived.
func wakeCommand(_ target: String) -> (() -> Bool)? {
    let prefix = "/wake/"
    guard target.hasPrefix(prefix), let address = wakeable()[String(target.dropFirst(prefix.count))] else { return nil }
    return { wake(address) == nil }
}

// MARK: Remote Login

/// The key types an iPhone's own SSH key can be: P-256, as the Secure Enclave makes it, or Ed25519 where there is none.
/// Each with the length of its public half: 51 and 104 bytes.
let phoneKeyTypes = ["ssh-ed25519": 51, "ecdsa-sha2-nistp256": 104]

/// The public key in a line of authorized_keys or a .pub file, as its type and its base64, without any options before it
/// or the comment after it; nil for a line that holds none.
func publicKey(in line: String) -> (type: String, blob: String)? {
    let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    guard let at = fields.firstIndex(where: { $0.hasPrefix("ssh-") || $0.hasPrefix("ecdsa-sha2-") || $0.hasPrefix("sk-") }),
          at + 1 < fields.count else { return nil }
    return (fields[at], fields[at + 1])
}

/// An iPhone's key as its request gives it: "type base64", a type Fleet on iPhone makes, and base64 that is a key of
/// that type and length. Nothing more: a line of authorized_keys can begin with options (a forced command, a tunnel, an
/// agent), and none may come from a request.
func phoneKey(_ given: String) -> (type: String, blob: String)? {
    let fields = given.split(separator: " ").map(String.init)
    guard fields.count == 2, let length = phoneKeyTypes[fields[0]],
          fields[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=".contains($0)) }),
          let blob = Data(base64Encoded: fields[1]), blob.count == length else { return nil }
    let named = blob.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    guard String(decoding: blob.dropFirst(4).prefix(named), as: UTF8.self) == fields[0] else { return nil }
    return (fields[0], fields[1])
}

/// The marks (see `mark`) of the keys the account lets in, so an iPhone can tell whether its own is one of them.
func allowedMarks() -> [String] {
    guard let text = try? String(contentsOfFile: authorizedKeysFile, encoding: .utf8) else { return [] }
    return text.split(whereSeparator: \.isNewline).compactMap { line in
        line.hasPrefix("#") ? nil : publicKey(in: String(line)).map { mark($0.blob) }
    }
}

/// This Mac's SSH identity, the public halves of sshd's host keys as "type base64": what it shows an iPhone that
/// connects, so the iPhone can check it without asking the person.
func hostKeys() -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: hostKeyFolder)) ?? []
    return names.filter { $0.hasPrefix("ssh_host_") && $0.hasSuffix("_key.pub") }.sorted().compactMap { name in
        (try? String(contentsOfFile: hostKeyFolder + "/" + name, encoding: .utf8)).flatMap { publicKey(in: $0) }.map { "\($0.type) \($0.blob)" }
    }
}

/// The mark of the iPhone key that "Allow this iPhone?" is on this Mac's screen for, or nil. On the work queue.
var askingFor: String?

/// What an iPhone setting up Terminal and Files needs: the account the helper runs as, which an allowed key signs in to;
/// this Mac's SSH identity; the marks of the keys the account lets in; and the key being asked about, if one is.
func remoteLogin() -> [String: Any] {
    var result: [String: Any] = ["user": NSUserName(), "allowed": allowedMarks()]
    let keys = hostKeys()
    if !keys.isEmpty { result["host_keys"] = keys }
    if let askingFor { result["asking"] = askingFor }
    return result
}

/// Asks the person at this Mac whether to let an iPhone's key in, in an alert of the system's own, as its permission
/// questions are, which goes unanswered after 2 minutes. Don't Allow is the default button, so Return alone lets nothing
/// in. Behind a locked screen the alert waits there, and the status says the screen is locked.
func askToAllow() -> Bool {
    if let allowAnswer { return allowAnswer }
    var response: CFOptionFlags = 0
    let message = "An iPhone with Fleet asks to sign in to the account \u{201C}\(NSUserName())\u{201D} on this Mac over SSH, for Terminal "
        + "and Files. Allow it only if you asked for this on your iPhone just now. Its key goes into ~/.ssh/authorized_keys; "
        + "take that line out to undo."
    let shown = CFUserNotificationDisplayAlert(120, kCFUserNotificationCautionAlertLevel, nil, nil, nil, "Allow this iPhone?" as CFString,
                                               message as CFString, "Don\u{2019}t Allow" as CFString, "Allow" as CFString, nil, &response)
    return shown == 0 && response & 0x3 == CFOptionFlags(kCFUserNotificationAlternateResponse)
}

/// Adds a key to the account's authorized_keys as a line of its own, after the lines there, which stay as they are. The
/// file and its folder are made when missing, readable by the account alone, as sshd wants them.
func allowKey(_ key: (type: String, blob: String)) -> Bool {
    let folder = (authorizedKeysFile as NSString).deletingLastPathComponent
    if !FileManager.default.fileExists(atPath: folder) {
        guard (try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])) != nil else { return false }
    }
    let before = FileManager.default.contents(atPath: authorizedKeysFile) ?? Data()
    let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
    var line = Data("\(key.type) \(key.blob) Fleet on iPhone, allowed \(day)\n".utf8)
    if let last = before.last, last != UInt8(ascii: "\n") { line.insert(UInt8(ascii: "\n"), at: 0) }
    let file = open(authorizedKeysFile, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard file >= 0 else { return false }
    defer { close(file) }
    return line.withUnsafeBytes { write(file, $0.baseAddress, $0.count) } == line.count
}

/// "/remote/allow", with an iPhone's key in its X-Fleet-SSH-Key header, as the work to do, or nil when the command is
/// not that or the key is not one an iPhone of Fleet's makes. The work asks "Allow this iPhone?" on this Mac's screen and
/// does not wait for the answer, which can take minutes: it says the question is up, or that the key is let in already.
/// The status says what came of it: the key's mark among `allowed`, or not, once `asking` has gone. One question at a
/// time: a second key while one is up is refused.
func allowCommand(_ target: String, _ lines: [String]) -> (() -> Bool)? {
    let name = "x-fleet-ssh-key:"
    guard target == "/remote/allow", let header = lines.dropFirst().first(where: { $0.lowercased().hasPrefix(name) }),
          let key = phoneKey(header.dropFirst(name.count).trimmingCharacters(in: .whitespaces)) else { return nil }
    return {
        let marked = mark(key.blob)
        if allowedMarks().contains(marked) { return true }
        var asking: String?
        work.sync {
            if askingFor == nil { askingFor = marked }
            asking = askingFor
        }
        guard asking == marked else { return false }
        Thread {
            let allowed = askToAllow() && allowKey(key)
            FileHandle.standardError.write(Data("fleetd: an iPhone's SSH key \(marked) \(allowed ? "allowed" : "not allowed")\n".utf8))
            work.async { askingFor = nil; lastSnapshot = nil }
        }.start()
        return true
    }
}

/// The installer of the fan controller Fleet.app carries, when running it would change something:
/// Cooler is not installed and could run this Mac's fans, or the installed copy is another version.
func carriedInstaller(beside folder: String) -> String? {
    guard let helpers = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else { return nil }
    let carried = helpers.deletingLastPathComponent().appendingPathComponent("Resources/Cooler")
    let installer = carried.appendingPathComponent("install.sh").path
    guard FileManager.default.isExecutableFile(atPath: installer),
          let version = try? String(contentsOf: carried.appendingPathComponent("version"), encoding: .utf8) else { return nil }
    if FileManager.default.isExecutableFile(atPath: folder + "/cooler") {
        return (try? String(contentsOfFile: folder + "/version", encoding: .utf8)) == version ? nil : installer
    }
    // The controller's own read-only check says whether it knows this Mac's sensors and fans. Asked once: hardware does not change.
    learned.lock(); var can = canCool; learned.unlock()
    if can == nil {
        let checked = try? run(helpers.appendingPathComponent("cooler").path, ["check", carried.appendingPathComponent("config.json").path], timeout: 3)
        can = checked?.contains("\"mode\":\"custom\"") == true
        learned.lock(); canCool = can; learned.unlock()
    }
    return can == true ? installer : nil
}
/// What the helper learns once and keeps: whether Cooler could run this Mac's fans, and what the fans can do
/// (`fanHardware`). The readings that learn them run side by side, so both are behind this lock.
let learned = NSLock()
var canCool: Bool?

/// Cooler, the fan controller, where it is installed: whether its controller is running and the
/// curve it is set to. The helper only reads; switching goes through Cooler's own root script.
func cooling() -> [String: Any] {
    let folder = "/Library/Application Support/Cooler"
    let installer = carriedInstaller(beside: folder)
    guard FileManager.default.isExecutableFile(atPath: folder + "/cooler") else {
        return installer.map { ["state": "none", "install": $0] } ?? ["state": "none"]
    }
    func object(_ file: String) -> [String: Any]? {
        FileManager.default.contents(atPath: folder + "/" + file).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    func points(_ value: Any?) -> [[Double]]? {
        (value as? [[String: Any]])?.compactMap { point in
            guard let temperature = point["temperature"] as? Double, let fraction = point["fraction"] as? Double else { return nil }
            return [temperature, fraction]
        }
    }
    guard let config = object("config.json"), let baseline = config["baselineRPM"] as? Double,
          let curve = points(config["curve"]), let palm = points(config["palmCurve"]) else { return unknown("config.json could not be read") }
    // launchd says whether the controller is running; Cooler's own status file can be hours old.
    // With the controller off, macOS runs the fans and the curve is only what was last set.
    let job = (try? run("/bin/launchctl", ["print", "system/com.chetangoel.cooler"], timeout: 2)) ?? ""
    let pid = job.firstMatch(of: /\bpid = (\d+)/).flatMap { Int($0.1) }
    var result: [String: Any] = ["state": "ok", "running": pid != nil, "baseline_rpm": Int(baseline), "curve": curve, "palm_curve": palm,
                                 "switchable": FileManager.default.isExecutableFile(atPath: folder + "/apply-profile")]
    if let pid, let status = object("status.json"), status["pid"] as? Int == pid { result["reason"] = status["reason"] }
    if let installer { result["install"] = installer }
    // The curve last applied from Fleet's editor, kept by this Mac's user so every Mac's Fleet offers the same one.
    let saved = NSHomeDirectory() + "/Library/Application Support/Cooler/custom.json"
    if let custom = FileManager.default.contents(atPath: saved).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
       let baseline = custom["baselineRPM"] as? Double, let curve = points(custom["curve"]), let palm = points(custom["palmCurve"]) {
        result["custom"] = ["baseline_rpm": Int(baseline), "curve": curve, "palm_curve": palm]
    }
    learned.lock(); var fans = fanHardware; learned.unlock()
    if fans == nil {
        fans = readFanHardware(folder + "/cooler")
        learned.lock(); fanHardware = fans; learned.unlock()
    }
    if let fans { result.merge(fans) { old, _ in old } }
    return result
}

/// What a Mac's fans can do, which never changes: each fan's slowest and fastest speed, and
/// whether the Mac has palm rest sensors for the second curve. Read once, from Cooler's probe.
var fanHardware: [String: Any]?

func readFanHardware(_ cooler: String) -> [String: Any]? {
    guard let text = try? run(cooler, ["probe"], timeout: 3),
          let sample = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let values = sample["values"] as? [String: Any], let hardware = sample["hardware"] as? [String: Any] else { return nil }
    let limits = (0..<(hardware["fans"] as? Int ?? 0)).compactMap { fan -> [Int]? in
        guard let slowest = values["F\(fan)Mn"] as? Double, let fastest = values["F\(fan)Mx"] as? Double else { return nil }
        return [Int(slowest), Int(fastest)]
    }
    return ["fan_limits": limits, "palm": (hardware["palm"] as? [String])?.isEmpty == false]
}

/// What is stopping this Mac from sleeping when idle, whether Fleet is one of those things, and
/// how long the Mac's own setting lets it sit idle before sleeping (0 is never).
func awake() -> [String: Any] {
    var unmanaged: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
          let byProcess = unmanaged?.takeRetainedValue() as NSDictionary? else { return unknown("sleep assertions unreadable") }
    let blocking: Set<String> = ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion"]
    var holders: [[String: String]] = []
    for (_, value) in byProcess {
        for assertion in (value as? [[String: Any]]) ?? [] {
            guard let type = assertion["AssertType"] as? String, blocking.contains(type),
                  (assertion["AssertLevel"] as? Int ?? 255) != 0 else { continue }
            holders.append(["process": assertion["Process Name"] as? String ?? "?",
                            "reason": String((assertion["AssertName"] as? String ?? "").prefix(80))])
        }
    }
    holders.sort { ($0["process"] ?? "", $0["reason"] ?? "") < ($1["process"] ?? "", $1["reason"] ?? "") }
    var fleet: [String: Any] = ["on": awakeUntil != nil]
    if let until = awakeUntil, until != 0 { fleet["until"] = iso(Date(timeIntervalSince1970: until)) }
    var result: [String: Any] = ["state": "ok", "held_by": Array(holders.prefix(8)), "fleet": fleet]
    if let settings = SCDynamicStoreCopyValue(nil, "State:/IOKit/PowerManagement/CurrentSettings" as CFString) as? [String: Any],
       let minutes = settings["System Sleep Timer"] as? Int { result["sleep_after_min"] = minutes }
    if sleepDisabled() { result["sleep_disabled"] = true }
    return result
}

/// Whether this Mac is set never to sleep (`pmset disablesleep 1`, which Amphetamine sets for a closed lid): then
/// macOS refuses Sleep from the Apple menu and from `pmset sleepnow` alike.
func sleepDisabled() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return false }
    defer { IOObjectRelease(root) }
    return IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
}

/// CPU temperature and fan speeds, from Cooler's read-only probe where Cooler is installed.
func thermal() -> [String: Any] {
    let folder = "/Library/Application Support/Cooler"
    guard FileManager.default.isExecutableFile(atPath: folder + "/cooler") else { return ["state": "none"] }
    // While Cooler's fan curve is running it rewrites this file every few seconds, so reading it is free. In automatic
    // mode it is rewritten too, with no fan speeds: macOS sets them, and only the probe reads them.
    if let data = FileManager.default.contents(atPath: folder + "/status.json"),
       let written = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       written["mode"] as? String == "custom",
       let time = (written["time"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }),
       Date().timeIntervalSince(time) < 60, let cpu = written["cpu"] as? Double {
        let targets = (written["targets"] as? [NSNumber] ?? []).map { $0.intValue }
        var result: [String: Any] = ["state": "ok", "cpu_c": oneDecimal(cpu), "fans_rpm": targets, "source": "cooler status file"]
        if let gpu = written["gpu"] as? Double { result["gpu_c"] = oneDecimal(gpu) }
        if let palm = written["palm"] as? Double { result["palm_c"] = oneDecimal(palm) }
        return result
    }
    do {
        let text = try run(folder + "/cooler", ["probe"], timeout: 3)
        guard let sample = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let values = sample["values"] as? [String: Any], let hardware = sample["hardware"] as? [String: Any],
              let hottest = ((hardware["cpu"] as? [String]) ?? []).compactMap({ values[$0] as? Double }).max() else {
            throw Failure(message: "unexpected probe output")
        }
        let fans = (0..<(hardware["fans"] as? Int ?? 0)).compactMap { values["F\($0)Ac"] as? Double }.map { Int($0) }
        var result: [String: Any] = ["state": "ok", "cpu_c": oneDecimal(hottest), "fans_rpm": fans, "source": "cooler probe"]
        // The hottest of each group, as Cooler's controller takes them.
        for (name, group) in [("gpu_c", "gpu"), ("palm_c", "palm")] {
            if let hottest = ((hardware[group] as? [String]) ?? []).compactMap({ values[$0] as? Double }).max() { result[name] = oneDecimal(hottest) }
        }
        return result
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown(error.localizedDescription)
    }
}

func busiest() -> [String: Any] {
    do {
        let text = try run("/bin/ps", ["-Aco", "pcpu=,rss=,comm="], mustSucceed: true, timeout: 3)
        var topCPU = (name: "", value: -1.0)
        var topMemory = (name: "", value: -1.0)
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let cpu = Double(fields[0]), let rss = Double(fields[1]) else { continue }
            if cpu > topCPU.value { topCPU = (String(fields[2]), cpu) }
            if rss > topMemory.value { topMemory = (String(fields[2]), rss) }
        }
        return ["state": "ok",
                "cpu": ["name": topCPU.name, "pct": oneDecimal(topCPU.value)],
                "memory": ["name": topMemory.name, "mb": Int(topMemory.value / 1024)]]
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown(error.localizedDescription)
    }
}

func timeMachine() -> [String: Any] {
    // Time Machine's own preferences list every completed backup. They are read through the preferences
    // system: a launchd job has no Full Disk Access, so it can neither run `tmutil latestbackup` nor open
    // the preferences file itself.
    let domain = "com.apple.TimeMachine" as CFString
    func setting(_ key: String) -> Any? {
        CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
    }
    CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)   // drop this process's cached copy
    let destinations = setting("Destinations") as? [[String: Any]] ?? []
    guard !destinations.isEmpty else { return ["state": "none"] }
    var result: [String: Any] = ["state": "ok", "automatic": setting("AutoBackup") as? Bool ?? false,
                                 "destinations": destinations.compactMap { $0["LastKnownVolumeName"] as? String }]
    if let latest = destinations.compactMap({ ($0["SnapshotDates"] as? [Date])?.max() }).max() { result["latest"] = iso(latest) }
    if backingUp() { result["running"] = true }
    return result
}

func brewOutdated() -> [String: Any] {
    let brew = "/opt/homebrew/bin/brew"
    guard FileManager.default.isExecutableFile(atPath: brew) else { return ["state": "none"] }
    do {
        // Uses brew's last fetched data: this never contacts the network. Asked of no package in particular it ends
        // with 0 whatever is outdated (`Homebrew.failed = args.named.present? && outdated.present?` in its
        // cmd/outdated.rb), so any other end is a failure, not a Mac with nothing to upgrade.
        let text = try run(brew, ["outdated", "--quiet"],
                           environment: ["HOMEBREW_NO_AUTO_UPDATE": "1", "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"],
                           mustSucceed: true, timeout: 60)
        let names = text.split(separator: "\n").map(String.init)
        return ["state": "ok", "outdated": names.count, "names": names]
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown(error.localizedDescription)
    }
}

/// A slow reading. A request never waits for it: it gets the last value, and a
/// refresh starts in the background when that value is older than `maxAge` (`retryAfter` for
/// a read that failed), or when `changed` reports something newer than the last read began.
/// In that second case the old value is known to be wrong, so requests get "pending" until
/// the new one is in. Asked from readings that run side by side, so behind a lock.
final class Slow {
    let maxAge: Double
    let retryAfter: Double
    let read: () -> [String: Any]
    let changed: () -> Date?
    private let lock = NSLock()
    private var value: [String: Any] = ["state": "pending"]
    private var checked: Date?
    private var began = Date.distantPast
    private var busy = false

    init(maxAge: Double, retryAfter: Double? = nil, changed: @escaping () -> Date? = { nil }, read: @escaping () -> [String: Any]) {
        self.maxAge = maxAge; self.retryAfter = retryAfter ?? maxAge; self.changed = changed; self.read = read
    }

    func current() -> [String: Any] {
        let newest = changed()
        lock.lock()
        defer { lock.unlock() }
        let stale = newest.map { $0 > began } ?? false
        let keep = value["state"] as? String == "unknown" ? retryAfter : maxAge
        if !busy, stale || (checked.map { Date().timeIntervalSince($0) > keep } ?? true) {
            busy = true
            began = Date()
            if stale { value = ["state": "pending"]; checked = nil }
            DispatchQueue.global(qos: .utility).async {
                let fresh = self.read()
                self.lock.lock(); self.value = fresh; self.checked = Date(); self.busy = false; self.lock.unlock()
            }
        }
        var result = value
        if let checked { result["checked"] = iso(checked) }
        return result
    }

    /// Reads now, on this thread, as a refresh that has just ended would have: for `--once`, which leaves before a
    /// refresh in the background could come in.
    func readNow() {
        lock.lock(); began = Date(); lock.unlock()
        let fresh = read()
        lock.lock(); value = fresh; checked = Date(); lock.unlock()
    }
}

/// When Homebrew last changed what is installed or what it knows to be newest: an upgrade
/// relinks under `opt` and rewrites a cask's folder, and `brew update` rewrites its fetched data.
func brewChanged() -> Date? {
    let files = FileManager.default
    let casks = "/opt/homebrew/Caskroom"
    let watched = ["/opt/homebrew/opt", NSHomeDirectory() + "/Library/Caches/Homebrew/api"]
        + ((try? files.contentsOfDirectory(atPath: casks)) ?? []).map { casks + "/" + $0 }
    return watched.compactMap { (try? files.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }.max()
}

/// Every 6 hours, or 10 minutes after a read that failed, so that one failure is not kept for 6 hours.
let slowBrew = Slow(maxAge: 6 * 60 * 60, retryAfter: 10 * 60, changed: brewChanged, read: brewOutdated)

// MARK: Load and network

/// Counts the system only ever adds to. A reading is the difference between two of these.
struct Counts {
    var at = Date()
    var cores: [(busy: UInt32, total: UInt32)] = []     // ticks, per core
    var traffic: [String: (received: UInt32, sent: UInt32)] = [:]   // bytes, per en interface that is up
    var addresses: [String: String] = [:]               // interface: its IPv4 address
    var subnets: [String: String] = [:]                 // interface: the network it is on, as "10.0.0.0/24"
    var broadcasts: [String] = []                       // the address that reaches everyone on each en interface's network
}

func numeric(_ address: UnsafePointer<sockaddr>) -> String? {
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    return getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
        ? String(cString: host) : nil
}

func counts() -> Counts {
    var found = Counts()
    var coreCount: natural_t = 0
    var info: processor_info_array_t?
    var infoCount: mach_msg_type_number_t = 0
    if host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &coreCount, &info, &infoCount) == KERN_SUCCESS, let info {
        let states = Int(CPU_STATE_MAX)
        found.cores = (0..<Int(coreCount)).map { core in
            let ticks = (0..<states).map { UInt32(bitPattern: info[core * states + $0]) }
            let total = ticks.reduce(0, &+)
            return (total &- ticks[Int(CPU_STATE_IDLE)], total)
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
    }
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return found }
    var entry = first
    while let current = entry {
        entry = current.pointee.ifa_next
        let name = String(cString: current.pointee.ifa_name)
        guard let address = current.pointee.ifa_addr, current.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
        if address.pointee.sa_family == UInt8(AF_LINK), name.hasPrefix("en"), let data = current.pointee.ifa_data {
            let bytes = data.assumingMemoryBound(to: if_data.self).pointee
            found.traffic[name] = (bytes.ifi_ibytes, bytes.ifi_obytes)
        } else if address.pointee.sa_family == UInt8(AF_INET) {
            found.addresses[name] = numeric(address)
            if let mask = current.pointee.ifa_netmask {
                let bits = UnsafeRawPointer(mask).load(as: sockaddr_in.self).sin_addr.s_addr
                var network = UnsafeRawPointer(address).load(as: sockaddr_in.self)
                network.sin_addr.s_addr &= bits
                let start = withUnsafePointer(to: &network) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { numeric($0) } }
                found.subnets[name] = start.map { "\($0)/\(bits.nonzeroBitCount)" }
            }
            if name.hasPrefix("en"), current.pointee.ifa_flags & UInt32(IFF_BROADCAST) != 0, let everyone = current.pointee.ifa_dstaddr {
                found.broadcasts += [numeric(everyone)].compactMap { $0 }
            }
        }
    }
    freeifaddrs(first)
    return found
}

/// The bytes received and sent between two counts, over the en interfaces up at both. One that came up or went down
/// in between would otherwise add, or take away, all it had ever counted, read as tens of MB a second for a minute.
/// Each counter is 32 bits and wraps, which the subtraction allows for.
func moved(_ before: Counts, _ now: Counts) -> (received: UInt64, sent: UInt64) {
    var received: UInt64 = 0, sent: UInt64 = 0
    for (name, new) in now.traffic {
        guard let old = before.traffic[name] else { continue }
        received += UInt64(new.received &- old.received)
        sent += UInt64(new.sent &- old.sent)
    }
    return (received, sent)
}

// MARK: History

/// The last three hours, a point a minute, for the window's graphs. This is the helper's one timer:
/// it reads the counters every 20 seconds, adds up what changed, and closes a point once a minute.
/// The history is kept in memory, so a restarted helper starts with none. Points go by age, not only by count:
/// after a night's sleep the points from before it are hours old, and drawn they squeezed the last three hours.
var history: [[Int]] = []       // unix time, CPU %, memory used %, bytes a second down, bytes a second up
let historySpan = 3 * 60 * 60   // seconds
var ticks: [Counts] = []        // the last two counts, older first
var minute = (since: Date(), busy: UInt64(0), total: UInt64(0), received: UInt64(0), sent: UInt64(0))
let sampler = DispatchSource.makeTimerSource(queue: work)

func sample() {
    let now = counts()
    defer { ticks = Array((ticks + [now]).suffix(2)) }
    let oldest = Int(now.at.timeIntervalSince1970) - historySpan
    history.removeAll { $0[0] < oldest }
    // A count more than 45 s old means the Mac slept, and nothing is known about the time between.
    guard let before = ticks.last, now.at.timeIntervalSince(before.at) < 45, before.cores.count == now.cores.count else {
        minute = (now.at, 0, 0, 0, 0)
        return
    }
    for (new, old) in zip(now.cores, before.cores) {
        minute.busy += UInt64(new.busy &- old.busy)
        minute.total += UInt64(new.total &- old.total)
    }
    let traffic = moved(before, now)
    minute.received += traffic.received
    minute.sent += traffic.sent
    let seconds = now.at.timeIntervalSince(minute.since)
    guard seconds >= 55 else { return }
    history.append([Int(now.at.timeIntervalSince1970),
                    minute.total == 0 ? 0 : Int((Double(minute.busy) / Double(minute.total) * 100).rounded()),
                    memoryUsedPct() ?? 0,
                    Int(Double(minute.received) / seconds), Int(Double(minute.sent) / seconds)])
    history.removeFirst(max(0, history.count - 180))
    minute = (now.at, 0, 0, 0, 0)
}

/// How busy each core was and how much went over the network, measured since the timer's count from
/// 8 to 32 seconds ago (the two it keeps are 20 to 22 seconds apart, so one always is). Just after a start or a sleep there is none, and a tenth of a second is taken
/// now instead (a status waits for it, so it is kept short). The counters are 32-bit and wrap, which
/// the subtraction allows for; 32 seconds is short enough that a gigabit link cannot wrap them twice.
func loadAndNetwork() -> (cpu: [String: Any], network: [String: Any]) {
    var now = counts()
    var earlier = ticks.first { (8...32).contains(now.at.timeIntervalSince($0.at)) && $0.cores.count == now.cores.count }
    if earlier == nil {
        earlier = now
        usleep(100_000)
        now = counts()
    }
    let before = earlier!
    let seconds = max(now.at.timeIntervalSince(before.at), 0.001)
    let cores = zip(now.cores, before.cores).map { new, old -> Int in
        let total = new.total &- old.total
        return total == 0 ? 0 : Int((Double(new.busy &- old.busy) / Double(total) * 100).rounded())
    }
    let over = (seconds * 10).rounded() / 10
    let cpu: [String: Any] = cores.isEmpty ? unknown("processor counters unreadable")
        : ["state": "ok", "usage_pct": cores.reduce(0, +) / cores.count, "cores_pct": cores, "over_s": over]

    let traffic = moved(before, now)
    var network: [String: Any] = ["state": "ok", "over_s": over,
                                  "down_bps": Int(Double(traffic.received) / seconds), "up_bps": Int(Double(traffic.sent) / seconds)]
    // The interface the default route uses, under the name System Settings gives it ("Wi-Fi", "Ethernet").
    let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
    if let primary = global?["PrimaryInterface"] as? String {
        network["interface"] = primary
        network["address"] = now.addresses[primary]
        network["subnet"] = now.subnets[primary]
        let known = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? []
        if let match = known.first(where: { SCNetworkInterfaceGetBSDName($0) as String? == primary }) {
            network["kind"] = SCNetworkInterfaceGetLocalizedDisplayName(match) as String?
        }
    }
    // Tailscale's own address: 100.64.0.0/10 on a tunnel interface.
    network["tailscale"] = now.addresses.first { name, address in
        let parts = address.split(separator: ".").compactMap { Int($0) }
        return name.hasPrefix("utun") && parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }?.value
    return (cpu, network)
}

/// What Tailscale's own tool says of itself, or nil when that is not a document.
func tailscaleStatus() throws -> [String: Any]? {
    // Started without a terminal, the app's binary takes itself for the app unless told otherwise.
    let text = try run(tailscaleTool, ["status", "--json"], environment: ["TAILSCALE_BE_CLI": "1"], timeout: 3)
    return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
}

/// When the helper started Tailscale after a start-up, if it did.
var tailscaleStarted: Date?

/// The one thing the helper does unasked that changes this Mac: in the first quarter hour after the Mac starts
/// up, while Tailscale reads Stopped, it runs `tailscale up`, every 20 seconds until Tailscale is running. After
/// the restart of 2026-12-02 m1-server's Tailscale opened and stayed stopped, which leaves a Mac out of reach of
/// the iPhone that restarted it. Signed out (NeedsLogin) is left alone, and so is a Tailscale stopped later: a
/// helper started long after the Mac, as after every upgrade, does nothing.
func startTailscaleAfterStartUp() {
    DispatchQueue.global(qos: .utility).async {
        while let up = uptimeSeconds() as? Int, up < reconnectWindow {
            let state = (try? tailscaleStatus())?["BackendState"] as? String
            if state == "Running" { return }
            if state == "Stopped", (try? run(tailscaleTool, ["up"], environment: ["TAILSCALE_BE_CLI": "1"], mustSucceed: true, timeout: 15)) != nil {
                NSLog("fleetd: started Tailscale, stopped %d seconds after start-up", up)
                work.async { tailscaleStarted = Date(); lastSnapshot = nil }
            }
            Thread.sleep(forTimeInterval: 20)
        }
    }
}

/// The other devices on the tailnet that are online, and whether this Mac reaches each directly or
/// through one of Tailscale's relays. A peer nothing has been sent to lately has no path to report. `started` is
/// when the helper started Tailscale after a start-up, read on the work queue, which owns it.
func tailnet(started: Date?) -> [String: Any] {
    guard FileManager.default.isExecutableFile(atPath: tailscaleTool) else { return ["state": "absent"] }
    do {
        guard let parsed = try tailscaleStatus() else { return unknown("status unreadable") }
        let peers = ((parsed["Peer"] as? [String: [String: Any]]) ?? [:]).values.compactMap { peer -> [String: Any]? in
            guard peer["Online"] as? Bool == true, let name = peer["HostName"] as? String, name != "localhost" else { return nil }
            let direct = !((peer["CurAddr"] as? String) ?? "").isEmpty
            return ["name": name, "direct": direct, "active": direct || peer["Active"] as? Bool == true, "relay": peer["Relay"] as? String ?? ""]
        }
        var result: [String: Any] = ["state": "ok", "running": parsed["BackendState"] as? String == "Running", "peers": peers.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }]
        if let started { result["started_by_fleet"] = iso(started) }
        result["devices"] = tailnetDevices(parsed)
        return result
    } catch let failure as Failure {
        return unknown(failure.message)
    } catch {
        return unknown(error.localizedDescription)
    }
}

/// The Macs and Linux machines on the tailnet, online or not, each with its Tailscale address (IPv4), its name on the
/// tailnet (MagicDNS) and whether it is online: what an iPhone offers to add, by the address, which it reaches whatever
/// DNS it uses. Phones and tablets are left out: neither runs a helper. Windows PCs are in, for helper/'s Windows build.
func tailnetDevices(_ parsed: [String: Any]) -> [[String: Any]] {
    let peers = (parsed["Peer"] as? [String: [String: Any]]) ?? [:]
    return peers.values.compactMap { peer -> [String: Any]? in
        guard let os = peer["OS"] as? String, os == "macOS" || os == "linux" || os == "windows",
              let name = peer["HostName"] as? String, !name.isEmpty, name != "localhost",
              let address = (peer["TailscaleIPs"] as? [String])?.first(where: { tailscaleAddress($0) }) else { return nil }
        var device: [String: Any] = ["name": name, "address": address, "os": os, "online": peer["Online"] as? Bool == true]
        if let dns = peer["DNSName"] as? String, !dns.isEmpty { device["dns"] = dns.hasSuffix(".") ? String(dns.dropLast()) : dns }
        return device
    }.sorted { ($0["name"] as? String ?? "").lowercased() < ($1["name"] as? String ?? "").lowercased() }
}

// MARK: Status

/// CPU seconds used so far by this process (RUSAGE_SELF) or by the tools it started (RUSAGE_CHILDREN).
func cpuSeconds(_ who: Int32) -> NSDecimalNumber {
    var usage = rusage()
    getrusage(who, &usage)
    let micro = Double(usage.ru_utime.tv_usec) + Double(usage.ru_stime.tv_usec)
    return NSDecimalNumber(string: String(format: "%.3f", Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + micro / 1_000_000))
}

/// What this Mac is, for choosing its picture: the model code, the case colour where the Mac
/// records one (a number macOS's own device pictures are keyed by), and the macOS version.
func hardware() -> [String: Any] {
    var result: [String: Any] = [:]
    var size = 0
    if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 {
        var buffer = [CChar](repeating: 0, count: size)
        if sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 { result["model"] = String(cString: buffer) }
    }
    let chosen = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen")
    if chosen != 0 {
        // 16 bytes; the colour is the last four, little-endian.
        if let colour = IORegistryEntryCreateCFProperty(chosen, "housing-color" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data,
           colour.count == 16 {
            result["color"] = colour.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        IOObjectRelease(chosen)
    }
    let version = ProcessInfo.processInfo.operatingSystemVersion
    result["os"] = version.patchVersion == 0 ? "\(version.majorVersion).\(version.minorVersion)"
                                             : "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    return result
}

func hostName() -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    gethostname(&buffer, buffer.count)
    return String(String(cString: buffer).prefix { $0 != "." })
}

/// The readings a status takes off the work queue, each kept as it comes in, with how long it took.
final class Taken {
    private let lock = NSLock()
    private var values: [String: [String: Any]] = [:]
    private var times: [String: Int] = [:]

    func put(_ name: String, _ value: [String: Any], since began: Date) {
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        lock.lock(); values[name] = value; times[name] = ms; lock.unlock()
    }

    func all() -> (values: [String: [String: Any]], times: [String: Int]) {
        lock.lock(); defer { lock.unlock() }
        return (values, times)
    }
}

/// How long a status waits for its readings, in seconds. The apps give up after 6, and each reading has its own limit
/// as well (3 s for most). One still going then is reported as not read, and named in `slow_ms`.
let statusWait = 4.0

/// The status. The readings that need nothing the work queue owns are taken side by side, off it: taken one after
/// another, each within its own limit, a bad moment added theirs up to about 30 seconds.
func status() -> [String: Any] {
    let start = Date()
    var slow: [String: Int] = [:]   // readings that took 100 ms or more, so a slow status names its cause
    let taken = Taken()
    let group = DispatchGroup()
    var aside: [String] = []
    func takeAside(_ names: [String], _ read: @escaping () -> Void) {
        aside += names
        group.enter()
        DispatchQueue.global(qos: .utility).async { read(); group.leave() }
    }
    // The downloads are read once the containers say whether qBittorrent runs.
    takeAside(["containers", "downloads"]) {
        let began = Date(), list = containers()
        taken.put("containers", list, since: began)
        let next = Date()
        taken.put("downloads", downloads(list), since: next)
    }
    let started = tailscaleStarted
    let readings: [(String, () -> [String: Any])] = [
        ("power", power), ("disks", disks), ("jobs", jobs), ("busiest", busiest), ("thermal", thermal),
        ("cooling", cooling), ("time_machine", timeMachine), ("schedules", schedules),
        ("tailnet", { tailnet(started: started) }), ("syncthing", syncthing),
    ]
    for (name, read) in readings {
        takeAside([name]) { let began = Date(); taken.put(name, read(), since: began) }
    }

    // Meanwhile, the readings that use what the work queue owns, or that are quick.
    func timed(_ name: String, _ read: () -> [String: Any]) -> [String: Any] {
        let began = Date()
        let value = read()
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        if ms >= 100 { slow[name] = ms }
        return value
    }
    let measuring = Date()
    let measured = loadAndNetwork()
    let measuredMs = Int(Date().timeIntervalSince(measuring) * 1000)
    if measuredMs >= 100 { slow["cpu_network"] = measuredMs }
    let since = Int(start.timeIntervalSince1970) - historySpan
    var result: [String: Any] = [
        "host": hostName(), "build": version, "time": iso(start), "uptime_s": uptimeSeconds(), "hardware": hardware(),
        "memory": memory(), "files": openFiles(), "awake": timed("awake", awake), "brew": slowBrew.current(),
        "cpu": measured.cpu, "network": measured.network,
        "history": ["every_s": 60, "points": history.filter { $0[0] >= since }],
    ]

    _ = group.wait(timeout: .now() + max(0, statusWait - Date().timeIntervalSince(start)))
    let (values, times) = taken.all()
    for name in aside {
        if let value = values[name] {
            result[name] = value
            if let ms = times[name], ms >= 100 { slow[name] = ms }
        } else {
            result[name] = unknown("not read within \(Int(statusWait)) s")
            slow[name] = Int(Date().timeIntervalSince(start) * 1000)
        }
    }
    result["slow_ms"] = slow
    if let mark = keyMark() { result["key"] = mark }
    // The marks of the iPhones let in, so one can tell it still is; and where this Mac answers on the home network.
    result["phones"] = phones().map(\.mark)
    if let lanFingerprint { result["lan"] = ["port": Int(lanPort), "fingerprint": lanFingerprint] }
    result["remote_login"] = remoteLogin()
    if screenLocked() { result["locked"] = true }
    if restartTurnedOff() { result["restart_off"] = true }
    if let app = stoppedBy.value { result["restart_stopped_by"] = app }
    let wakes = wakeable().keys.sorted()
    if !wakes.isEmpty { result["wakes"] = wakes }
    // Counted after the readings above, so the tools this status started are included.
    counters.lock(); let spawnedSoFar = spawned; counters.unlock()
    result["helper"] = ["requests": requests, "tools_run": spawnedSoFar,
                        "cpu_s": cpuSeconds(RUSAGE_SELF), "tools_cpu_s": cpuSeconds(RUSAGE_CHILDREN),
                        "open_files": (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd"))?.count ?? -1]
    result["took_ms"] = Int(Date().timeIntervalSince(start) * 1000)
    return result
}

var lastSnapshot: (at: Date, body: Data)?
/// The app that stopped the last restart or logout, until it is cancelled (see the logout notices below).
let stoppedBy = Box<String>()

/// This Mac's picture as macOS draws it, for its model and case colour: the one Finder shows, as a PNG.
/// An iPhone has no such pictures of Macs, so Fleet for iPhone asks for this one. Drawing it leaves about
/// 4 MB behind in the process that does, so a copy of the helper started for that alone draws it
/// ("fleetd --picture", below), on the first request, and this one keeps only the PNG.
var drawnPicture: Data?
func picture() -> Data? {
    // A copy that failed prints nothing, and nothing must not be sent as a picture to keep for a year.
    if drawnPicture == nil, let printed = try? run(executable, ["--picture"], timeout: 10),
       let png = Data(base64Encoded: printed), !png.isEmpty {
        drawnPicture = png
    }
    return drawnPicture
}

/// Requests closer than 5 s apart share one snapshot.
func snapshot() -> Data {
    if let lastSnapshot, Date().timeIntervalSince(lastSnapshot.at) < 5 { return lastSnapshot.body }
    let body = (try? JSONSerialization.data(withJSONObject: status(), options: [.sortedKeys])) ?? Data("{}".utf8)
    lastSnapshot = (Date(), body)
    return body
}

// MARK: The home network

/// Where the helper keeps what pairing makes, beside the key: its certificate (identity.p12) and the iPhones let in
/// (phones.json), readable by this account alone.
var stateFolder: String { (keyFile as NSString).deletingLastPathComponent }

/// The certificate's file is protected by its permissions, as the key's is; a PKCS#12 must have a passphrase all the same.
let identityPassphrase = "fleet"

func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }
func unhex(_ text: String) -> Data? {
    guard text.count % 2 == 0, text.allSatisfy(\.isHexDigit) else { return nil }
    var data = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        data.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return data
}

/// A header's value from the head of a request, or nil when it has none.
func header(_ lines: [String], _ name: String) -> String? {
    let prefix = name.lowercased() + ":"
    return lines.dropFirst().first { $0.lowercased().hasPrefix(prefix) }.map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
}

/// This helper's own certificate and its key, made once by macOS's openssl: an ECDSA P-256 key, a certificate good for
/// 20 years that names only "Fleet helper", in a PKCS#12 in the state folder. Nobody vouches for it: an iPhone learns its
/// fingerprint while pairing, the six digits prove it is this Mac's, and from then on the iPhone talks to nothing else
/// at this Mac's address. Read into memory only, so nothing goes into a keychain.
struct Identity { let identity: SecIdentity; let fingerprint: String }

func identity() -> Identity? {
    let file = stateFolder + "/identity.p12"
    if !FileManager.default.fileExists(atPath: file) { makeIdentity(file) }
    guard let data = FileManager.default.contents(atPath: file) else { return nil }
    var items: CFArray?
    let options = [kSecImportExportPassphrase: identityPassphrase, kSecImportToMemoryOnly: true] as CFDictionary
    guard SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
          let found = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else { return nil }
    let identity = found as! SecIdentity
    var certificate: SecCertificate?
    guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
    return Identity(identity: identity, fingerprint: hex(SHA256.hash(data: SecCertificateCopyData(certificate) as Data)))
}

/// Makes the certificate in a folder of its own, then moves it into place, so a half-made one is never read.
func makeIdentity(_ file: String) {
    let folder = (file as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard let scratch = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: URL(fileURLWithPath: folder), create: true) else { return }
    defer { try? FileManager.default.removeItem(at: scratch) }
    let key = scratch.appendingPathComponent("key.pem").path, cert = scratch.appendingPathComponent("cert.pem").path
    let made = scratch.appendingPathComponent("identity.p12").path
    let openssl = "/usr/bin/openssl"
    do {
        _ = try run(openssl, ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key], mustSucceed: true, timeout: 10)
        _ = try run(openssl, ["req", "-new", "-x509", "-sha256", "-days", "7300", "-key", key, "-out", cert, "-subj", "/CN=Fleet helper"],
                    mustSucceed: true, timeout: 10)
        _ = try run(openssl, ["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", made, "-passout", "pass:\(identityPassphrase)"],
                    mustSucceed: true, timeout: 10)
        chmod(made, 0o600)
        guard rename(made, file) == 0 else { throw Failure(message: String(cString: strerror(errno))) }
        FileHandle.standardError.write(Data("fleetd: made this helper's certificate for the home network\n".utf8))
    } catch {
        FileHandle.standardError.write(Data("fleetd: could not make a certificate for the home network: \(error)\n".utf8))
    }
}

/// Whether an address is one of a home's or a tailnet's: private IPv4 (10/8, 172.16/12, 192.168/16), link-local, Tailscale's
/// 100.64/10, loopback, or IPv6's unique local, link-local or loopback addresses.
func nearby(_ host: NWEndpoint.Host) -> Bool {
    switch host {
    case .ipv4(let address):
        let b = Array(address.rawValue)
        return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254) || (b[0] == 100 && (64...127).contains(b[1]))
    case .ipv6(let address):
        let b = Array(address.rawValue)
        if let mapped = address.asIPv4 { return nearby(.ipv4(mapped)) }
        return address == .loopback || (b[0] & 0xfe) == 0xfc || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80)
    default:
        return false
    }
}

/// The certificate's fingerprint while the helper answers on the home network, for the status.
var lanFingerprint: String?

// MARK: Pairing

/// An iPhone let in by pairing: the name it gave, the SHA-256 of the key it made for this Mac, and when. Never the key
/// itself, so the file gives nobody a way in. The same file as the helper for Linux and Windows keeps.
struct Phone: Codable {
    var name: String
    var keySHA256: String
    var added: String
    enum CodingKeys: String, CodingKey { case name, keySHA256 = "key_sha256", added }
    /// What the status shows of it, the same mark as of the Mac's own key (`mark`).
    var mark: String { String(keySHA256.prefix(8)) }
}

var phonesFile: String { stateFolder + "/phones.json" }

func phones() -> [Phone] {
    FileManager.default.contents(atPath: phonesFile).flatMap { try? JSONDecoder().decode([Phone].self, from: $0) } ?? []
}

/// Writes the list through a file of its own that then takes the list's place, readable by this account alone.
func savePhones(_ list: [Phone]) -> Bool {
    guard let data = try? JSONEncoder().encode(list) else { return false }
    try? FileManager.default.createDirectory(atPath: stateFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let scratch = phonesFile + ".new"
    guard FileManager.default.createFile(atPath: scratch, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
    return rename(scratch, phonesFile) == 0
}

/// Whether `given` is the key of an iPhone let in, every byte of every one compared.
func phoneKeyed(_ given: String) -> Bool {
    let wanted = Array(hex(SHA256.hash(data: Data(given.utf8))).utf8)
    return phones().reduce(false) { found, phone in
        let theirs = Array(phone.keySHA256.utf8)
        return (theirs.count == wanted.count && zip(theirs, wanted).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0) || found
    }
}

/// A pairing under way. One at a time: an iPhone begins with a commitment to a number it keeps to itself, gets the
/// helper's number, then sends its own with the key it made for this Mac. Both sides work the same six digits out of the
/// two numbers, the key and the helper's certificate as each sees it, and this Mac shows them while asking whether to
/// let that iPhone in. A device in between would have to show the iPhone another certificate, and could not choose
/// numbers that come out the same on both sides: it has one chance in a million.
struct Pairing {
    let session: String
    let name: String
    let commitment: Data
    let nonce: Data             // the helper's
    var key: String?            // the iPhone's, once sent
    var state = "begun"         // then asking, then allowed, denied or ended
    var changed = Date()
    var question: CFUserNotification?
}
/// On the work queue, like the rest.
var pairing: Pairing?
/// No pairing begins for a while after one ends with Don't Allow, so a device on the network cannot keep asking.
var quietUntil = Date.distantPast
/// When the pairings of the last 10 minutes began: at most one every 2 seconds, and 20 in those 10 minutes.
var pairingStarts: [Date] = []

/// The file Fleet on this Mac writes, beside the key, while it takes pairing: from "Pair an iPhone…" in its menu, and
/// the first time it opens. A pairing begins only in the 10 minutes after it was written, so a device on the home
/// network cannot ask the person at this Mac at any time; it goes once an iPhone is let in. `--allow-answer`, which
/// answers in place of a person for the check, takes pairing at any time.
var pairingOpenFile: String { (stateFolder as NSString).appendingPathComponent("pairing-open") }
func pairingOpen() -> Bool {
    if allowAnswer != nil { return true }
    guard let written = (try? FileManager.default.attributesOfItem(atPath: pairingOpenFile))?[.modificationDate] as? Date else { return false }
    let age = Date().timeIntervalSince(written)
    return age > -60 && age < 600
}

/// The six digits both sides show, as "482 913".
func pairingDigits(fingerprint: String, key: String, phoneNonce: Data, helperNonce: Data) -> String {
    var input = Data("fleet pairing 1".utf8)
    input += unhex(fingerprint) ?? Data()
    input += Data(SHA256.hash(data: Data(key.utf8)))
    input += phoneNonce + helperNonce
    let hash = Array(SHA256.hash(data: input))
    let number = (UInt32(hash[0]) << 24 | UInt32(hash[1]) << 16 | UInt32(hash[2]) << 8 | UInt32(hash[3])) % 1_000_000
    let digits = String(format: "%06u", number)
    return digits.prefix(3) + " " + digits.suffix(3)
}

/// A name an iPhone gives itself, as the question and the list show it: printable, 64 characters at most.
func cleanName(_ name: String?) -> String {
    let kept = String((name ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64))
        .trimmingCharacters(in: .whitespaces)
    return kept.isEmpty ? "iPhone" : kept
}

/// A key an iPhone made for this Mac: 32 to 128 characters of base64url, as Fleet makes 32 random bytes.
func pairingKey(_ given: String?) -> String? {
    guard let given, (32...128).contains(given.count),
          given.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
    return given
}

/// Asks the person at this Mac whether to let the iPhone in, in an alert of the system's own with Fleet's icon, which
/// goes unanswered after 2 minutes. Don't Allow is the default button, so Return alone lets nothing in. `--allow-answer`
/// answers in place of a person, for the check.
func askToPair(_ name: String, _ digits: String, session: String) {
    let answered: (Bool?) -> Void = { allowed in work.async { finishPairing(session, allowed: allowed) } }
    FileHandle.standardError.write(Data("fleetd: asking whether to let in \u{201C}\(name)\u{201D} (\(digits))\n".utf8))
    if let allowAnswer {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + pairDelay) { answered(allowAnswer) }
        return
    }
    var details: [CFString: Any] = [
        kCFUserNotificationAlertHeaderKey: "Allow \u{201C}\(name)\u{201D}?",
        kCFUserNotificationAlertMessageKey: "It asks to see how this Mac is doing and use Fleet\u{2019}s controls on it, like restart and sleep. "
            + "Allow it only if Fleet on that iPhone shows\n\n\(digits)",
        kCFUserNotificationDefaultButtonTitleKey: "Don\u{2019}t Allow",
        kCFUserNotificationAlternateButtonTitleKey: "Allow",
    ]
    if let icon = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/AppIcon.icns"), FileManager.default.fileExists(atPath: icon.path) {
        details[kCFUserNotificationIconURLKey] = icon
    }
    var error: Int32 = 0
    guard let question = CFUserNotificationCreate(nil, 120, kCFUserNotificationCautionAlertLevel, &error, details as CFDictionary) else {
        answered(false)
        return
    }
    work.async { if pairing?.session == session { pairing?.question = question } }
    Thread {
        var response: CFOptionFlags = 0
        let shown = CFUserNotificationReceiveResponse(question, 120, &response)
        // Nil when nobody answered: 2 minutes went by, or the iPhone gave up and the question was taken down.
        answered(shown == 0 && response & 0x3 != CFOptionFlags(kCFUserNotificationCancelResponse)
                 ? response & 0x3 == CFOptionFlags(kCFUserNotificationAlternateResponse) : nil)
    }.start()
}

/// Ends the question with its answer, and lets the iPhone in when it was Allow; nil is no answer. On the work queue.
func finishPairing(_ session: String, allowed: Bool?) {
    guard var current = pairing, current.session == session, current.state == "asking", let key = current.key else { return }
    current.question = nil
    if allowed == true {
        var list = phones().filter { $0.keySHA256 != hex(SHA256.hash(data: Data(key.utf8))) }
        list.append(Phone(name: current.name, keySHA256: hex(SHA256.hash(data: Data(key.utf8))), added: iso(Date())))
        current.state = savePhones(list) ? "allowed" : "ended"
        lastSnapshot = nil
        // One iPhone let in closes pairing; "Pair an iPhone…" opens it again for the next.
        if current.state == "allowed" { try? FileManager.default.removeItem(atPath: pairingOpenFile) }
    } else if allowed == false {
        current.state = "denied"
        quietUntil = Date().addingTimeInterval(15)
    } else {
        current.state = "ended"
    }
    current.changed = Date()
    pairing = current
    FileHandle.standardError.write(Data("fleetd: pairing with \u{201C}\(current.name)\u{201D}: \(current.state)\n".utf8))
}

/// Answers the pairing's requests, which need no key: "/pair/begin", "/pair/finish", "/pair/state" and "/pair/cancel", as
/// commands (POST, X-Fleet, no Origin). Nil for any other request. On the work queue.
func pairingAnswer(_ target: String, _ lines: [String]) -> (code: String, body: [String: Any])? {
    let refused = ("404 Not Found", [String: Any]())
    // A pairing that ended, or whose iPhone went quiet, is forgotten after 2 minutes; the question goes with it. One
    // whose iPhone began it and never sent its key is forgotten after 20 seconds.
    if let current = pairing, Date().timeIntervalSince(current.changed) > (current.state == "begun" ? 20 : 150) {
        if let question = current.question { CFUserNotificationCancel(question) }
        pairing = nil
    }
    switch target {
    case "/pair/begin":
        guard let fingerprint = lanFingerprint, let commitment = header(lines, "X-Fleet-Commit").flatMap(unhex), commitment.count == 32 else {
            return ("400 Bad Request", ["error": "a pairing begins with X-Fleet-Commit, 64 hexadecimal characters"])
        }
        // One under way is never taken over: a device on the network could otherwise end every iPhone's pairing.
        if pairing?.state == "begun" || pairing?.state == "asking" || Date() < quietUntil {
            return ("409 Conflict", ["error": "this Mac is answering another pairing"])
        }
        // Pairing is closed: the iPhone says where to open it, and tries again until it is. "run" is for iPhones
        // with Fleet from before 0.4.12, which show it as what to run.
        guard pairingOpen() else {
            return ("423 Locked", ["error": "this Mac is not taking pairing now", "open": "Pair an iPhone\u{2026}",
                                   "run": "Pair an iPhone\u{2026} in Fleet\u{2019}s menu", "host": hostName()])
        }
        let now = Date()
        pairingStarts.removeAll { now.timeIntervalSince($0) > 600 }
        if let last = pairingStarts.last, now.timeIntervalSince(last) < 2 {
            return ("429 Too Many Requests", ["error": "a pairing began a moment ago; try again in a few seconds"])
        }
        if pairingStarts.count >= 20 {
            return ("429 Too Many Requests", ["error": "too many pairings began in the last 10 minutes; try again later"])
        }
        pairingStarts.append(now)
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let session = hex((0..<16).map { _ in UInt8.random(in: 0...255) })
        pairing = Pairing(session: session, name: cleanName(header(lines, "X-Fleet-Name")), commitment: commitment, nonce: nonce)
        return ("200 OK", ["session": session, "nonce": hex(nonce), "host": hostName(), "fingerprint": fingerprint])
    case "/pair/finish":
        guard var current = pairing, header(lines, "X-Fleet-Session") == current.session, current.state == "begun" else { return refused }
        guard let key = pairingKey(header(lines, "X-Fleet-Key")), let phoneNonce = header(lines, "X-Fleet-Nonce").flatMap(unhex),
              phoneNonce.count == 16, Data(SHA256.hash(data: phoneNonce + Data(key.utf8))) == current.commitment,
              let fingerprint = lanFingerprint else {
            pairing = nil
            return ("400 Bad Request", ["error": "the key or the number does not match the pairing's beginning"])
        }
        current.key = key
        current.state = "asking"
        current.changed = Date()
        pairing = current
        let digits = pairingDigits(fingerprint: fingerprint, key: key, phoneNonce: phoneNonce, helperNonce: current.nonce)
        askToPair(current.name, digits, session: current.session)
        return ("200 OK", ["state": "asking"])
    case "/pair/state":
        guard let current = pairing, header(lines, "X-Fleet-Session") == current.session else { return refused }
        var body: [String: Any] = ["state": current.state]
        if current.state == "allowed", let key = current.key { body["phone"] = mark(key); body["host"] = hostName() }
        return ("200 OK", body)
    case "/pair/cancel":
        guard let current = pairing, header(lines, "X-Fleet-Session") == current.session else { return refused }
        if let question = current.question { CFUserNotificationCancel(question) }
        pairing = nil
        return ("200 OK", [:])
    default:
        return nil
    }
}

/// "/pair/forget", from an iPhone with its own key, which takes it off this Mac: Fleet on the iPhone sends it when the
/// Mac is deleted there. "/phones/forget?mark=…", with this Mac's key, takes off the iPhone of that mark, as Fleet on this
/// Mac does. The work to do, or nil when the command is neither.
func forgetCommand(_ target: String, _ lines: [String]) -> (() -> Bool)? {
    if target == "/pair/forget", let key = header(lines, "X-Fleet-Key"), phoneKeyed(key) {
        let hash = hex(SHA256.hash(data: Data(key.utf8)))
        return { savePhones(phones().filter { $0.keySHA256 != hash }) }
    }
    if target.hasPrefix("/phones/forget?mark="), let given = header(lines, "X-Fleet-Key"), let key = commandKey(), sameSecret(given, key) {
        let wanted = String(target.dropFirst("/phones/forget?mark=".count))
        guard wanted.count == 8, wanted.allSatisfy(\.isHexDigit) else { return nil }
        return {
            let list = phones()
            return list.contains { $0.mark == wanted } && savePhones(list.filter { $0.mark != wanted })
        }
    }
    return nil
}

/// Starts answering on the home network, once the certificate is ready; tried again a minute later when the port is
/// taken or the certificate cannot be made, as the status on 127.0.0.1 carries on either way.
var lanListener: NWListener?
func startLan() {
    guard lanPort != 0 else { return }
    let retry = { work.asyncAfter(deadline: .now() + 60) { lanListener = nil; startLan() } }
    guard let made = identity() else { retry(); return }
    lanFingerprint = made.fingerprint
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(made.identity)!)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    let parameters = NWParameters(tls: tls)
    parameters.allowLocalEndpointReuse = true
    let port = NWEndpoint.Port(rawValue: lanPort)!
    if let lanAddress { parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(lanAddress), port: port) }
    guard let listener = lanAddress == nil ? try? NWListener(using: parameters, on: port) : try? NWListener(using: parameters) else {
        retry()
        return
    }
    if bonjour {
        var record = NWTXTRecord()
        record["v"] = "1"
        record["kind"] = "mac"
        record["id"] = String(made.fingerprint.prefix(16))
        if let model = hardware()["model"] as? String { record["model"] = model }
        listener.service = NWListener.Service(name: hostName(), type: "_fleet._tcp", txtRecord: record)
    }
    listener.newConnectionHandler = { handle($0, lan: true) }
    listener.stateUpdateHandler = { state in
        if case .failed(let error) = state {
            FileHandle.standardError.write(Data("fleetd: cannot answer on the home network at port \(lanPort): \(error)\n".utf8))
            listener.cancel()
            retry()
        }
    }
    lanListener = listener
    listener.start(queue: work)
}

// MARK: Server

/// Whether `host` is an IPv4 address in Tailscale's range, 100.64.0.0/10.
func tailscaleAddress(_ host: String) -> Bool {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
    return parts.count == 4 && host.split(separator: ".").count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
}

/// Whether a request is addressed to this Mac, by its one Host header: the loopback address or `localhost`, on any
/// port, which is how Fleet on this Mac and the checks ask; a Tailscale address (100.64.0.0/10), on any port, which is
/// how an iPhone whose DNS does not go through Tailscale asks; or this Mac's own name, bare or under `.ts.net`, on
/// port 4791 only, which is how the other Macs ask, through Tailscale's forward. A web page that points some other
/// name at this helper gets nothing. One that points this Mac's own name at it, from a network whose DNS it controls,
/// reaches it on 4790, the helper's own port, and gets nothing either. An address cannot be pointed anywhere, so
/// allowing one does not open that door.
func addressedHere(_ headers: [String]) -> Bool {
    let hosts = headers.filter { $0.lowercased().hasPrefix("host:") }
    guard hosts.count == 1 else { return false }
    let value = hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces).lowercased()
    let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    let host = parts[0], port = parts.count > 1 ? parts[1] : nil
    if ["127.0.0.1", "localhost"].contains(host) || tailscaleAddress(host) { return true }
    let name = hostName().lowercased()
    return (host == name || (host.hasPrefix("\(name).") && host.hasSuffix(".ts.net"))) && port == "4791"
}

/// A connection that is open, and whether its request is still coming in.
struct OpenConnection {
    let connection: NWConnection
    var waiting = true
}
/// The connections open now, numbered in the order they came. Like the rest, on the work queue.
var openConnections: [Int: OpenConnection] = [:]
var connectionsSoFar = 0
/// At most this many at once. Each holds one of the helper's open files, of which launchd allows it 256: with no cap,
/// a few hundred connections that sent nothing held them all until each was dropped, 20 seconds later.
let mostConnections = 64

func handle(_ connection: NWConnection, lan: Bool = false) {
    // The home network's port answers only the networks a home or a tailnet has; a Mac with an address on the open
    // internet does not answer it there.
    if lan, case .hostPort(let host, _) = connection.endpoint, !nearby(host) {
        connection.cancel()
        return
    }
    connectionsSoFar += 1
    let number = connectionsSoFar
    if openConnections.count >= mostConnections {
        // Room is made by dropping the oldest connection whose request has not come in. When every one's has, the
        // helper is busy with them all, and this one is turned away.
        guard let oldest = openConnections.filter({ $0.value.waiting }).keys.min(),
              let dropped = openConnections.removeValue(forKey: oldest) else {
            connection.cancel()
            return
        }
        dropped.connection.cancel()
    }
    openConnections[number] = OpenConnection(connection: connection)
    connection.stateUpdateHandler = { [weak connection] state in
        switch state {
        case .failed: connection?.cancel()
        case .cancelled: openConnections[number] = nil
        default: break
        }
    }
    connection.start(queue: work)
    // A request has 5 s to come in, and no connection outlives 20 s.
    work.asyncAfter(deadline: .now() + 5) { if openConnections[number]?.waiting == true { connection.cancel() } }
    work.asyncAfter(deadline: .now() + 20) { connection.cancel() }
    readRequest(connection, number, Data(), lan: lan)
}

/// Reads a request's head, the request line and the headers up to the blank line after them, 8 KB at most, and
/// answers it. Nothing after the blank line is read, so nothing in a body can pass for a header.
func readRequest(_ connection: NWConnection, _ number: Int, _ head: Data, lan: Bool) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - head.count) { data, _, ended, error in
        guard error == nil else {
            connection.cancel()
            return
        }
        var received = head
        if let data { received.append(data) }
        if let end = received.range(of: Data("\r\n\r\n".utf8)) {
            openConnections[number]?.waiting = false
            respond(connection, String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"), lan: lan)
        } else if ended || received.count >= 8192 {
            openConnections[number]?.waiting = false
            respond(connection, [], lan: lan)     // cut short, or longer than any app's: a 404
        } else {
            readRequest(connection, number, received, lan: lan)
        }
    }
}

/// Answers a request, from the lines of its head: the request line, then the headers. `lan` is a request that came over
/// the home network (port 4792), where any name or address reaches this Mac and nothing is answered without a key but
/// the pairing and the picture.
func respond(_ connection: NWConnection, _ lines: [String], lan: Bool) {
    /// Sends the answer and closes the connection; `then` runs a second after the answer is out.
    func answer(_ code: String, _ body: Data = Data("{}".utf8), kind: String = "application/json", then: (() -> Void)? = nil) {
        let head = "HTTP/1.1 \(code)\r\nContent-Type: \(kind)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
            if let then { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: then) }
        })
    }
    let here = lan || addressedHere(Array(lines.dropFirst()))
    let command = here ? commandTarget(lines) : nil
    let letIn = !lan || keyed(lines)
    if lan, let command, let (code, body) = pairingAnswer(command, lines) {
        answer(code, (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8))
    } else if here, lines.first?.hasPrefix("GET /status ") == true {
        requests += 1
        // An iPhone that pairing let in and that has since been taken off learns so, where any other refusal is a 404.
        if letIn { answer("200 OK", snapshot()) } else { answer("403 Forbidden", Data(#"{"error":"not paired"}"#.utf8)) }
    } else if here, lines.first?.hasPrefix("GET /picture ") == true, let png = picture() {
        // The picture never changes, so whoever asks may keep it: a year, and a Mac that is off still has its picture.
        answer("200 OK", png, kind: "image/png\r\nCache-Control: max-age=31536000")
    } else if let command, letIn, awakeCommand(command) {
        answer("200 OK")
    } else if let command, keyed(lines), let job = containerCommand(command) ?? fanCommand(command) ?? restartCommand(command) ?? sleepCommand(command)
                ?? lockCommand(command) ?? backupCommand(command) ?? wakeCommand(command) ?? downloadCommand(command)
                ?? allowCommand(command, lines) ?? forgetCommand(command, lines) {
        // Off this queue, which the status is answered on: a restart takes as long as the container takes to stop.
        DispatchQueue.global(qos: .utility).async {
            let did = job()
            work.async {
                lastSnapshot = nil  // the next status shows the change, also one given up waiting for
                answer(did ? "200 OK" : "502 Bad Gateway", then: did ? afterAnswer(command) : nil)
            }
        }
    } else {
        answer("404 Not Found")
    }
}

// "fleetd --wake aa:bb:cc:dd:ee:ff" sends that Mac its wake packet and leaves. Fleet runs it, over
// ssh where need be, on a Mac that shares the sleeper's network.
if let waking {
    if let problem = wake(waking) {
        FileHandle.standardError.write(Data("fleetd: \(problem)\n".utf8))
        exit(1)
    }
    exit(0)
}

// "fleetd --picture" prints this Mac's picture, a PNG 1024 pixels square in base64, and leaves.
if picturing {
    let drawing = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    guard let drawing, let image = NSImage(named: NSImage.computerName) else { exit(1) }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: drawing)
    image.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
    guard let png = drawing.representation(using: .png, properties: [:]) else { exit(1) }
    FileHandle.standardOutput.write(png.base64EncodedData())
    exit(0)
}

if once {
    slowBrew.readNow()
    let body = try JSONSerialization.data(withJSONObject: status(), options: [.sortedKeys, .prettyPrinted])
    FileHandle.standardOutput.write(body + Data("\n".utf8))
    exit(0)
}

// Homebrew sends an interrupt when the cask is removed. Leaving with 0 tells launchd not to
// start the helper again.
signal(SIGINT) { _ in _exit(0) }

// An upgrade puts a new copy of the helper where this one was started from, and this one then
// leaves so that launchd starts the new copy. It leaves only once macOS will run that copy:
// Homebrew marks the new app as approved a moment after installing it, and a copy started
// sooner is held for an "Open" prompt that nobody answers on a Mac with no one at its screen.
let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
func fileNumber(_ path: String) -> UInt64? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
}
let startedAs = fileNumber(executable)

func leaveIfReplaced() {
    guard underLaunchd, let now = fileNumber(executable), now != startedAs else { return }
    // The download flag starts with a hexadecimal number, and 0x40 in it is the approval.
    // A copy with no flag at all starts as well.
    var flag = [CChar](repeating: 0, count: 256)
    if getxattr(executable, "com.apple.quarantine", &flag, 255, 0, 0) > 0,
       (Int(String(cString: flag).prefix { $0 != ";" }, radix: 16) ?? 0) & 0x40 == 0 { return }
    FileHandle.standardError.write(Data("fleetd \(version): replaced by an upgrade, handing over to the new copy\n".utf8))
    // Leaving with a failure for launchd to start the new copy is not enough: while a logout or restart is pending,
    // as one an app stopped, launchd starts no job that exits until the logout ends or is cancelled, and on mini on
    // 2026-12-03 that left it with no helper for 96 minutes. A demand start of its own job, which stops this copy
    // and starts the new one, launchd still does then. launchd names the job in XPC_SERVICE_NAME.
    // `kickstart -k` from here is no good: launchd stops this copy, and with it the launchctl it ran, and the new
    // copy is then started only as after any failure. So a launchctl in a session of its own, which launchd leaves
    // running when this job ends, asks two seconds after this copy has gone. When launchd has started the new copy
    // by then, the ask does nothing.
    if let job = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"], job.hasPrefix("com.chetangoel.") {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addopen(&files, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let command = "sleep 2; /bin/launchctl kickstart gui/\(getuid())/\(job)"
        var child: pid_t = 0
        let argv = ["/bin/sh", "-c", command].map { strdup($0) } + [nil]
        posix_spawn(&child, "/bin/sh", &files, &attributes, argv, environ)
        argv.forEach { free($0) }
    }
    exit(1)  // launchd starts the helper again after a failure, outside a logout
}

// A restart (or logout) an app would not quit for is not over: loginwindow shows a message on the Mac and waits,
// and until someone answers it launchd starts no job that ends (see leaveIfReplaced). The status names the app, so
// the iPhone can say what stopped the restart. A helper started after the message went up does not know of it.
Thread {
    let notices = DistributedNotificationCenter.default()
    notices.addObserver(forName: Notification.Name(logoutNotices + ".logoutInterrupted"), object: nil, queue: nil) { notice in
        let id = notice.object as? String ?? ""
        let name = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName
        work.async { stoppedBy.value = name ?? (id.isEmpty ? "an app" : id); lastSnapshot = nil }
    }
    notices.addObserver(forName: Notification.Name(logoutNotices + ".logoutCancelled"), object: nil, queue: nil) { _ in
        work.async { stoppedBy.value = nil; lastSnapshot = nil }
    }
    RunLoop.current.run()
}.start()

sampler.schedule(deadline: .now(), repeating: 20, leeway: .seconds(2))
sampler.setEventHandler { sample(); holdOrRelease(); leaveIfReplaced() }
sampler.resume()

let parameters = NWParameters.tcp
parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
parameters.allowLocalEndpointReuse = true
let listener = try NWListener(using: parameters)
listener.newConnectionHandler = { handle($0) }
listener.stateUpdateHandler = { state in
    if case .failed(let error) = state {
        FileHandle.standardError.write(Data("fleetd: cannot listen on 127.0.0.1:\(port): \(error)\n".utf8))
        exit(1)
    }
}
listener.start(queue: work)
work.async(execute: startLan)
startTailscaleAfterStartUp()
dispatchMain()
