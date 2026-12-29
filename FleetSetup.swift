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
    guard !FileManager.default.fileExists(atPath: caskJob), helperJob.status == .notRegistered else { return }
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
    FileManager.default.contents(atPath: phonesFile).flatMap { try? JSONDecoder().decode([PairedPhone].self, from: $0) } ?? []
}

/// Takes an iPhone off the list, after asking. The helper reads the list at every request, so the iPhone is shut out
/// at once. The app writes the file itself rather than asking the helper, whose forget command needs this Mac's key,
/// which a Mac set up only by pairing does not have; the file is this account's alone either way.
func forgetPhone(mark: String, name: String) {
    let alert = NSAlert()
    alert.messageText = "Forget “\(name)”?"
    alert.informativeText = "It can no longer see this Mac or restart it, keep it awake or put it to sleep, until it pairs again on this Wi‑Fi."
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

/// Where someone new gets Fleet for their iPhone.
let phoneAppPage = URL(string: "https://github.com/chetangoel01/fleet#iphone")!

/// The iPhones row: those let in, each with Forget, or how to pair one when there are none yet.
func phonesRow(_ phones: [PairedPhone]) -> Row {
    guard !phones.isEmpty else {
        return Row(title: "iPhones", value: "none yet", symbol: "iphone",
                   children: [Row(title: "Open Fleet on your iPhone, on this Wi‑Fi,"), Row(title: "and pick this Mac to pair it."),
                              .separator, Row(title: "Get Fleet for iPhone…", action: .open(phoneAppPage))])
    }
    let shown = ISO8601DateFormatter()
    let day = Date.FormatStyle().month(.abbreviated).day()
    return Row(title: "iPhones", value: "\(phones.count)", symbol: "iphone", children: phones.map { phone in
        let since = shown.date(from: phone.added).map { "since " + $0.formatted(day) } ?? ""
        return Row(title: phone.name, value: since, symbol: "iphone",
                   children: [Row(title: "Forget This iPhone…", action: .forgetPhone(mark: phone.mark, name: phone.name))])
    })
}
