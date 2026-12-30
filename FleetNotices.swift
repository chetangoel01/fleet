import Foundation
import Observation

// MARK: - Warnings hidden until they are fixed

/// The warnings hidden on this Mac, by name: "m1-server|backup", a machine's name and its `Problem.key`. A hidden warning
/// leaves the top of the menu, the count beside the icon and Needs attention, and stops colouring its machine's dot; the
/// reading it is about stays as it is. It comes back by itself once it is fixed and then happens again, once it gets
/// worse (orange to red), or once the day or the week it was hidden for is over. A machine that does not answer keeps its
/// hidden warnings: nothing says they cleared. Kept in this Mac's preferences, so each Mac running Fleet hides its own.
@Observable
final class Notices {
    struct Hidden: Equatable {
        var level: Level        // how bad it was when hidden: worse than this, it shows again
        var until: Date?        // nil: until it is fixed
    }

    private static let defaultsKey = "hiddenNotices"
    private(set) var hidden: [String: Hidden]

    init() {
        let saved = UserDefaults.standard.dictionary(forKey: Notices.defaultsKey) as? [String: [String: Any]] ?? [:]
        hidden = saved.compactMapValues { entry in
            guard let level = (entry["level"] as? String).flatMap(Level.init(rawValue:)) else { return nil }
            return Hidden(level: level, until: (entry["until"] as? Double).map { Date(timeIntervalSince1970: $0) })
        }
    }

    /// Whether the warning of this name, as bad as `level`, is hidden now.
    func isHidden(_ key: String?, level: Level?, now: Date = Date()) -> Bool {
        guard let key, let entry = hidden[key] else { return false }
        if let until = entry.until, until <= now { return false }
        return severity(level ?? .warn) <= severity(entry.level)
    }

    func hide(_ key: String, level: Level, until: Date?) {
        hidden[key] = Hidden(level: level, until: until)
        save()
    }

    func show(_ key: String) {
        guard hidden.removeValue(forKey: key) != nil else { return }
        save()
    }

    /// What an answer from `machine` says of the warnings hidden for it: one it no longer has was fixed, and one that got worse
    /// is back, so neither is hidden any more; nor is one whose time is up. `found` is every warning it has now, by key.
    func heard(from machine: String, found: [String: Level], now: Date = Date()) {
        let mine = hidden.filter { $0.key.hasPrefix(machine + "|") }
        let over = mine.filter { key, entry in
            guard let level = found[String(key.dropFirst(machine.count + 1))] else { return true }
            return severity(level) > severity(entry.level) || entry.until.map { $0 <= now } == true
        }
        guard !over.isEmpty else { return }
        for key in over.keys { hidden.removeValue(forKey: key) }
        save()
    }

    private func severity(_ level: Level) -> Int {
        switch level {
        case .bad: 2
        case .warn: 1
        case .ok, .off: 0
        }
    }

    private func save() {
        UserDefaults.standard.set(hidden.mapValues { entry -> [String: Any] in
            var saved: [String: Any] = ["level": entry.level.rawValue]
            if let until = entry.until { saved["until"] = until.timeIntervalSince1970 }
            return saved
        }, forKey: Notices.defaultsKey)
    }
}

let notices = Notices()

/// A warning's name for hiding it: its machine's name and what it is.
func noticeKey(_ machine: String, _ what: String) -> String { "\(machine)|\(what)" }

/// The warnings of `machine` that are not hidden.
func unhidden(_ found: [Problem], on machine: String, now: Date = Date()) -> [Problem] {
    found.filter { !notices.isHidden(noticeKey(machine, $0.id), level: $0.level, now: now) }
}

/// A machine's warnings by key, for `Notices.heard`.
func byKey(_ found: [Problem]) -> [String: Level] {
    Dictionary(found.map { ($0.id, $0.level) }, uniquingKeysWith: { severityMax($0, $1) })
}

private func severityMax(_ a: Level, _ b: Level) -> Level { a == .bad || b == .bad ? .bad : a }

/// What puts a warning right, from what can be done to its Mac: Back Up Now on a late backup, Clean Up Disk… on a full disk,
/// Start on a stopped container, the upgrade on waiting security updates. None for a backup that is late because the
/// Raspberry Pi it goes to does not answer: backing up cannot work then.
func fixes(for problem: Problem, in groups: Details) -> [Row] {
    let all = groups.quick + groups.actions
    func named(_ title: String) -> [Row] { all.first { $0.title == title }.map { [$0] } ?? [] }
    switch problem.kind {
    case .backup: return problem.more == nil ? named("Back Up Now") : []
    case .disk: return named("Clean Up Disk…")
    case .other: break
    }
    if problem.key.hasPrefix("container:") { return named("Start \(problem.subject)") }
    if problem.key == "security" { return all.filter { $0.title.wholeMatch(of: /Upgrade \d+ Packages?/) != nil } }
    return []
}
