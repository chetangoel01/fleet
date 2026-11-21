// Fleet for iPhone: the menu bar item's answers, asked of each Mac's helper over the tailnet.
//
// Like the Mac app it keeps no timers. It asks every Mac when it opens, when it comes back to the
// front (unless it asked in the last 5 seconds, since the helper would send the same snapshot) and
// on a pull to refresh. The Macs are the ones added on the phone, by their names on the tailnet.

import SwiftUI
import UniformTypeIdentifiers

@main
struct FleetPhone: App {
    @State private var store = Store()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Overview()
                .environment(store)
                .task(id: phase) { if phase == .active { await store.refresh(unlessWithin: 5) } }
        }
    }
}

/// A Mac as added on the phone. One that is always on raises a warning when it stops answering
/// or runs on battery; one that is not (a laptop that travels, a Mac that sleeps) goes grey.
struct Saved: Codable, Hashable, Identifiable {
    var name: String
    var alwaysOn = false
    var id: String { name }

    /// Asked by name, where Tailscale forwards port 4791 to the helper. The helper answers only to its own name.
    var machine: Machine {
        Machine(name: name, url: URL(string: "http://\(name):4791/status")!, sleeps: !alwaysOn, server: alwaysOn)
    }

    /// A name that can go in that address: what Tailscale gives a Mac, such as m1-server.
    static func valid(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]*/) != nil
    }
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
    var found: [Problem] { status.map { problems($0, on: machine, now: Date()) } ?? [] }
    var level: Level {
        if status != nil { return ownLevel(found, on: machine) }
        return failure != nil && saved.alwaysOn ? .bad : .off
    }
    /// The line under its name: battery and power, or why there is nothing to show.
    var caption: String {
        if let status { return summary(status) }
        return failure == nil ? "Asking…" : "Not answering"
    }
}

@Observable
final class Store {
    var saved: [Saved] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "macs") }
    }
    private(set) var answers: [String: Fetched] = [:]
    private(set) var pending: Set<String> = []          // asked and not yet heard from
    private(set) var answeredAt: Date?
    @ObservationIgnored private var askedAt = Date.distantPast
    @ObservationIgnored private var asked: [String: Int] = [:]

    init() {
        saved = UserDefaults.standard.data(forKey: "macs").flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
    }

    var macs: [Mac] {
        saved.map { Mac(saved: $0, fetched: answers[$0.name] ?? .waiting, pending: pending.contains($0.name)) }
    }

    /// Every Mac's warnings, then each always-on Mac that did not answer.
    var alerts: [Problem] {
        macs.flatMap(\.found) + macs.filter { $0.failure != nil && $0.saved.alwaysOn }.map {
            Problem(subject: $0.id, detail: "not answering", level: .bad)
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
                answeredAt = Date()
            }
        }
        for ask in asks { await ask.value }
    }

    /// Keeps a Mac awake or lets it sleep, then asks that Mac again so the page shows the hold.
    /// Only that one: a Mac that is off would hold the button up until it timed out.
    func hold(_ mac: Mac, minutes: Int?) async -> Bool {
        let worked = await keepAwake(mac.machine, minutes: minutes)
        if worked { await refresh(named: mac.id) }
        return worked
    }
}

/// The SF Symbol for a Mac, from the model code its helper sends, through the system's own list of Apple devices.
func symbol(_ hardware: Status.Hardware?) -> String {
    guard let model = hardware?.model,
          let type = UTType(tag: model, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil)
    else { return "desktopcomputer" }
    let kinds = Set(type.supertypes.map(\.identifier) + [type.identifier])
    if kinds.contains("com.apple.mac.laptop") { return "macbook" }
    if kinds.contains("com.apple.macmini") { return "macmini" }
    if kinds.contains("com.apple.macstudio") { return "macstudio" }
    if kinds.contains("com.apple.macpro") { return "macpro.gen3" }
    return "desktopcomputer"
}
