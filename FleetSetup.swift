import AppKit
import ServiceManagement

// MARK: - The helper, started by the app itself

/// The helper's launchd job as the Homebrew cask writes it. A Mac with it runs the helper that way, and the app leaves
/// it alone: two jobs of the same label cannot both be loaded, and one of another label would start a second helper.
let caskJob = NSHomeDirectory() + "/Library/LaunchAgents/com.chetangoel.fleetd.plist"

/// The same job carried in the app (LaunchAgents/), for a Mac where Fleet was opened from a download rather than put
/// there by Homebrew: the app asks macOS to run it, and nothing has to be typed in Terminal.
let helperJob = SMAppService.agent(plistName: "com.chetangoel.fleetd.plist")

/// Starts the helper on a Mac that has no job for it, the first time Fleet is opened there. Only a copy in an
/// Applications folder does: one run from its build folder or from the disk image would point launchd at itself there,
/// and the job would break when that copy went. macOS says once, in a notification, that Fleet added a background item.
func startHelper() {
    // A job never registered on this Mac is .notFound rather than .notRegistered (macOS 15 and 26, seen on clean Macs):
    // either way it is not there yet. One the person turned off in Login Items is .requiresApproval, and stays off.
    guard !FileManager.default.fileExists(atPath: caskJob), [.notRegistered, .notFound].contains(helperJob.status) else { return }
    let bundle = Bundle.main.bundlePath
    guard bundle.hasPrefix("/Applications/") || bundle.hasPrefix(NSHomeDirectory() + "/Applications/") else { return }
    do { try helperJob.register() } catch {
        FileHandle.standardError.write(Data("Fleet: the helper could not be started: \(error.localizedDescription)\n".utf8))
    }
}

/// Whether the helper the app started has been turned off in System Settings' Login Items, where only the person can
/// turn it on again.
var helperTurnedOff: Bool {
    !FileManager.default.fileExists(atPath: caskJob) && helperJob.status == .requiresApproval
}

// MARK: - iPhones paired over the home network

/// An iPhone this Mac's helper lets in, as the helper keeps it in phones.json beside the key: its name as it gave it,
/// the SHA-256 of its key (never the key) and when it was let in.
struct PairedPhone: Decodable {
    var name: String
    var keySHA256: String
    var added: String
    enum CodingKeys: String, CodingKey { case name, keySHA256 = "key_sha256", added }
    /// What the helper's status and its forget command call it.
    var mark: String { String(keySHA256.prefix(8)) }
}

let phonesFile = NSHomeDirectory() + "/" + (keyFile as NSString).deletingLastPathComponent + "/phones.json"

/// The iPhones let in, read afresh each time, as the helper writes the file when one pairs.
func pairedPhones() -> [PairedPhone] {
    if showsSamples { return [PairedPhone(name: "iPhone", keySHA256: keyMark(Samples.key), added: "2026-12-29T12:00:00Z")] }
    return FileManager.default.contents(atPath: phonesFile).flatMap { try? JSONDecoder().decode([PairedPhone].self, from: $0) } ?? []
}

/// Takes an iPhone off the list, after asking. The helper reads the list at every request, so the iPhone is shut out
/// at once. The app writes the file itself rather than asking the helper, whose forget command needs this Mac's key,
/// which a Mac set up only by pairing does not have; the file is this account's alone either way.
func forgetPhone(mark: String, name: String) {
    let alert = NSAlert()
    alert.messageText = "Forget “\(name)”?"
    alert.informativeText = "It can pair again on this Wi‑Fi."
    alert.addButton(withTitle: "Forget")
    alert.addButton(withTitle: "Cancel")
    NSApp.activate()
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    // Every field each entry has is kept, so a newer helper's additions survive.
    guard let data = FileManager.default.contents(atPath: phonesFile),
          let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { NSSound.beep(); return }
    let kept = list.filter { (($0["key_sha256"] as? String) ?? "").prefix(8) != mark }
    let scratch = phonesFile + ".new"
    guard let out = try? JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys]),
          FileManager.default.createFile(atPath: scratch, contents: out, attributes: [.posixPermissions: 0o600]),
          rename(scratch, phonesFile) == 0 else { NSSound.beep(); return }
    fleet.refresh()
}

/// Where someone new gets Fleet for their iPhone: the site's downloads, which lead to the App Store.
let phoneAppPage = URL(string: "https://chetangoel01.github.io/fleet/#download")!

/// Where the helper looks to see whether Restart is turned off for the iPhones: a file beside its key while it is.
let noRestartFile = NSHomeDirectory() + "/Library/Application Support/Fleet/no-restart"

/// Whether the iPhones may not restart this Mac.
func restartTurnedOffHere() -> Bool { FileManager.default.fileExists(atPath: noRestartFile) }

/// Turns Restart from the iPhones on or off for this Mac. The helper reads the file on each command, so it holds at once.
func restartFromPhones(_ on: Bool) {
    if on {
        try? FileManager.default.removeItem(atPath: noRestartFile)
    } else {
        try? FileManager.default.createDirectory(atPath: (noRestartFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: noRestartFile, contents: Data("Restart from the iPhones is turned off in Fleet's menu.\n".utf8),
                                       attributes: [.posixPermissions: 0o600])
    }
    fleet.refresh()
}

// MARK: - Taking pairing

/// The file the helper looks for before it lets an iPhone begin pairing: it takes pairing for 10 minutes from when the
/// file was written, so a device on the home network cannot ask the person at this Mac at any other time. The helper
/// takes it away once an iPhone is let in.
let pairingOpenFile = NSHomeDirectory() + "/Library/Application Support/Fleet/pairing-open"

/// Until when this Mac takes pairing, or nil when it does not.
func pairingOpenUntil() -> Date? {
    if showsSamples { return nil }
    guard let written = (try? FileManager.default.attributesOfItem(atPath: pairingOpenFile))?[.modificationDate] as? Date else { return nil }
    let until = written.addingTimeInterval(600)
    return until > Date() && written < Date().addingTimeInterval(60) ? until : nil
}

/// Opens pairing for the next 10 minutes ("Pair an iPhone…"), or closes it ("Stop Pairing").
func takePairing(_ open: Bool) {
    if showsSamples { return }
    if open {
        try? FileManager.default.createDirectory(atPath: (pairingOpenFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: pairingOpenFile, contents: Data("Fleet takes pairing for 10 minutes from when this was written.\n".utf8),
                                       attributes: [.posixPermissions: 0o600])
    } else {
        try? FileManager.default.removeItem(atPath: pairingOpenFile)
    }
    fleet.refresh()
}

/// The first time Fleet opens on a Mac with no iPhone paired, it takes pairing for 10 minutes, so someone new can go
/// straight to their iPhone, and says whether it did, for the window to open with Pair your iPhone (FleetWelcome.swift);
/// after that "Pair iPhone" at the top of the window, "Pair an iPhone…" in the menu, or opening Fleet again until a first
/// iPhone is in, opens it.
func takePairingOnFirstOpen() -> Bool {
    let asked = "pairingOpenedOnFirstOpen"
    guard !showsSamples, !UserDefaults.standard.bool(forKey: asked) else { return false }
    UserDefaults.standard.set(true, forKey: asked)
    guard pairedPhones().isEmpty else { return false }
    Welcome.stage = "pair"
    takePairing(true)
    return true
}

/// The iPhones row: those let in, each with Forget; Pair an iPhone…, or while pairing is open how long it stays open
/// and what to do on the iPhone; then whether they may restart this Mac, which only someone at it can change.
func phonesRow(_ phones: [PairedPhone], restartOff: Bool = false, pairingUntil: Date? = nil) -> Row {
    let restart = Row(title: restartOff ? "Turn On Restart from iPhones" : "Turn Off Restart from iPhones", action: .restartFromPhones(restartOff))
    let pairing: [Row]
    if let pairingUntil {
        let minutes = max(1, Int((pairingUntil.timeIntervalSinceNow / 60).rounded(.up)))
        pairing = [Row(title: "Pairing", value: "open · \(minutes) min left", symbol: "iphone.radiowaves.left.and.right"),
                   Row(title: "Open Fleet on your iPhone"), Row(title: "on this Wi‑Fi and pick this Mac."),
                   Row(title: "Stop Pairing", action: .pairing(false))]
    } else {
        pairing = [Row(title: "Pair an iPhone…", action: .pairing(true))]
    }
    let state = [pairingUntil == nil ? nil : "pairing open", restartOff ? "Restart off" : nil].compactMap { $0 }
    guard !phones.isEmpty else {
        return Row(title: "iPhones", value: (["none yet"] + state).joined(separator: " · "), symbol: "iphone",
                   children: pairing + [.separator, Row(title: "Get Fleet for iPhone…", action: .open(phoneAppPage)), restart])
    }
    let shown = ISO8601DateFormatter()
    let day = Date.FormatStyle().month(.abbreviated).day()
    return Row(title: "iPhones", value: (["\(phones.count)"] + state).joined(separator: " · "), symbol: "iphone", children: phones.map { phone in
        let since = shown.date(from: phone.added).map { "since " + $0.formatted(day) } ?? ""
        return Row(title: phone.name, value: since, symbol: "iphone",
                   children: [Row(title: "Forget This iPhone…", action: .forgetPhone(mark: phone.mark, name: phone.name))])
    } + [.separator] + pairing + [restart])
}
