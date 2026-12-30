// Face ID before the way into a Mac: Terminal, Files and Screen, on any Mac or the Pi, and the sign-in they share. Fleet
// itself opens straight to the Macs, as before: readings, alerts, Restart, Sleep, Wake and Keep Awake never ask. One
// unlock opens all three on every Mac until Fleet has been out of the front for a minute. While one of them is open and
// Fleet leaves the front, a cover hides it (the app switcher shows the cover); back after the minute, the cover stays and
// asks again, and the terminal, files or screen behind it go on as they were. The iPhone's passcode stands in when Face
// ID fails, as everywhere on iOS. On by default; a switch in Settings turns it off, which itself asks first. A
// phone without a passcode has nothing to ask with, so there the switch is off and says why.

import LocalAuthentication
import SwiftUI

@Observable
final class RemoteLock {
    static let shared = RemoteLock()

    /// How long Fleet may be out of the front before the way in asks again: a minute. A UI test passes a shorter one as
    /// `-lockGrace`.
    static let grace: TimeInterval = UserDefaults.standard.double(forKey: "lockGrace") > 0 ? UserDefaults.standard.double(forKey: "lockGrace") : 60

    /// The switch in Settings.
    private(set) var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "faceIDLock") }
    }
    /// Face ID passed, and Fleet has not been away for the minute since.
    private(set) var unlocked = false
    /// The cover is up over Fleet: it left the front with Terminal, Files or Screen open, or came back after the minute.
    private(set) var covered = false
    /// Fleet is in front, so the cover offers Unlock rather than only hiding what is behind it.
    private(set) var front = true
    private(set) var asking = false
    /// What this iPhone asks with, looked at when Fleet starts and each time it comes to the front (Face ID or the
    /// passcode may have been set up or taken away in Settings meanwhile), not at every look: each look asks the system.
    private(set) var method: Method? = RemoteLock.check()
    /// Every Mac's and the Pi's way in, weakly, for the cover's Close, which closes whatever of them is open.
    @ObservationIgnored private var routes = NSHashTable<RemoteRoute>.weakObjects()
    @ObservationIgnored private var leftAt: Date?
    @ObservationIgnored private var prompted = false
    /// Terminal, Files and Screen pages on screen now, each folder of Files counted: more than none means a cover is
    /// needed when Fleet leaves the front.
    @ObservationIgnored private var showing = 0

    private init() {
        // On unless turned off; `-faceIDLock NO` turns it off for one run (the UI tests that are not about it).
        enabled = UserDefaults.standard.object(forKey: "faceIDLock") == nil || UserDefaults.standard.bool(forKey: "faceIDLock")
    }

    /// What this iPhone asks with: Face ID, Touch ID, Optic ID, or the passcode alone. Nil without a passcode.
    enum Method {
        case faceID, touchID, opticID, passcode
        var name: String {
            switch self {
            case .faceID: "Face ID"
            case .touchID: "Touch ID"
            case .opticID: "Optic ID"
            case .passcode: "Passcode"
            }
        }
        var symbol: String {
            switch self {
            case .faceID: "faceid"
            case .touchID: "touchid"
            case .opticID: "opticid"
            case .passcode: "lock.fill"
            }
        }
    }

    private static func check() -> Method? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return nil }
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .passcode
        }
    }

    /// Whether the switch is on and something can ask: what the switch shows.
    var on: Bool { enabled && method != nil }

    /// Whether the next way in asks first: what the lock on the buttons shows.
    var locked: Bool { on && !unlocked }

    /// Asks for Face ID, or the passcode, unless unlocked already. True once the way in is open.
    func unlock() async -> Bool {
        guard locked else { return true }
        guard await ask("Open Terminal, Files and Screen") else { return false }
        unlocked = true
        covered = false
        return true
    }

    /// The switch in Settings. Turning it off asks first: anyone holding the phone could otherwise.
    func set(_ on: Bool) async {
        guard on != enabled else { return }
        if !on && method != nil {
            guard await ask("Turn off Face ID for Terminal, Files and Screen") else { return }
        }
        enabled = on
        if on { unlocked = false }
    }

    private func ask(_ reason: String) async -> Bool {
        guard !asking else { return false }
        asking = true
        defer { asking = false }
        do {
            return try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }

    /// Fleet's place on screen changed. Face ID's own prompt makes Fleet inactive too, so asking is let through.
    func phase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            front = true
            if !asking { method = Self.check() }
            if let leftAt, Date().timeIntervalSince(leftAt) > Self.grace { unlocked = false }
            leftAt = nil
            guard covered else { return }
            if !locked || showing == 0 {
                covered = false
            } else if !prompted {
                prompted = true         // once a return: after a cancel, the cover's Unlock asks again
                Task {
                    try? await Task.sleep(for: .milliseconds(350))      // once Fleet is in front: Face ID asks of the app in front
                    _ = await unlock()
                }
            }
        case .inactive:
            front = false
            if on && showing > 0 && !asking { covered = true }
        case .background:
            front = false
            if leftAt == nil { leftAt = Date() }
            prompted = false
            if on && showing > 0 { covered = true }
        @unknown default:
            break
        }
    }

    /// Closes every open Terminal, Files and Screen, from the cover, and takes the cover away.
    func closeAll() {
        for route in routes.allObjects {
            route.opened = nil
            route.sharing = false
        }
        covered = false
    }

    func follow(_ route: RemoteRoute) { routes.add(route) }

    func appeared() { showing += 1 }
    func disappeared() { showing = max(0, showing - 1) }
}

extension View {
    /// Counts this page as a way into a Mac, for the cover.
    func lockedPage() -> some View {
        onAppear { RemoteLock.shared.appeared() }
            .onDisappear { RemoteLock.shared.disappeared() }
    }

    /// Puts the cover up and takes it down as the lock says, and tells the lock where Fleet is.
    func remoteLockCover() -> some View { modifier(LockCoverWatcher()) }
}

private struct LockCoverWatcher: ViewModifier {
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onChange(of: phase, initial: true) { _, phase in RemoteLock.shared.phase(phase) }
            .onChange(of: RemoteLock.shared.covered, initial: true) { _, covered in LockCover.shared.show(covered) }
    }
}

/// The cover, in a window of its own above Fleet's, so it is over sheets and the screen too.
final class LockCover {
    static let shared = LockCover()
    private var window: UIWindow?

    func show(_ shown: Bool) {
        guard shown else {
            guard let window else { return }
            window.isHidden = true
            self.window = nil
            // Fleet's own window takes the keyboard and the status bar back.
            window.windowScene?.windows.first { !$0.isHidden && $0.windowLevel == .normal }?.makeKey()
            return
        }
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        let host = CoverController(rootView: LockCoverView())
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.makeKeyAndVisible()      // key, so its light status bar shows and nothing behind it takes typing
        self.window = window
    }
}

/// The cover's dark wants the status bar's light text, whatever Fleet's own pages have.
private final class CoverController: UIHostingController<LockCoverView> {
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
}

/// Fleet's icon and a lock on Terminal's dark, and once Fleet is in front, Unlock and the way out.
private struct LockCoverView: View {
    var lock = RemoteLock.shared

    var body: some View {
        ZStack {
            TerminalTheme.background.ignoresSafeArea()
            VStack(spacing: 18) {
                Image("FleetIcon")
                    .resizable()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                Image(systemName: "lock.fill").font(.title2).foregroundStyle(.white.opacity(0.7))
                if lock.front {
                    VStack(spacing: 6) {
                        Text("Terminal, Files and Screen are locked").font(.headline).foregroundStyle(.white)
                        Text("You've been away from Fleet for a minute.").font(.subheadline).foregroundStyle(.white.opacity(0.6))
                    }
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                    Button {
                        Task { _ = await lock.unlock() }
                    } label: {
                        Label("Unlock", systemImage: lock.method?.symbol ?? "faceid").frame(minWidth: 150)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(lock.asking)
                    .padding(.top, 8)
                    .accessibilityIdentifier("unlock")
                    Button("Close Terminal, Files and Screen") { lock.closeAll() }
                        .font(.subheadline)
                        .tint(.white.opacity(0.75))
                        .accessibilityIdentifier("close-remote")
                }
            }
            .padding(32)
            .animation(.easeOut(duration: 0.2), value: lock.front)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)       // so the name is the cover's, not taken by every button in it
        .accessibilityIdentifier("lock-cover")
    }
}

/// The switch in Settings: Face ID (or the passcode) before Terminal, Files or Screen opens. Readings, alerts, Restart and
/// Sleep never ask. With no passcode on the iPhone there is nothing to ask with, and the row says so in place of the switch.
struct RemoteLockRow: View {
    var lock = RemoteLock.shared

    var body: some View {
        let method = lock.method
        // "Require Face ID", as iOS says it for its own apps; the passcode alone where there is no Face ID.
        let label = Label {
            VStack(alignment: .leading, spacing: 1) {
                Text("Require \(method?.name ?? "Face ID")")
                Text("Terminal, Files & Screen").font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: method?.symbol ?? "faceid")
        }
        if method == nil {
            LabeledContent { Text("Needs a passcode") } label: { label }
                .accessibilityIdentifier("face-id-lock")
        } else {
            Toggle(isOn: Binding(get: { lock.on }, set: { on in Task { await lock.set(on) } })) { label }
                .disabled(lock.asking)
                .accessibilityIdentifier("face-id-lock")
        }
    }
}
