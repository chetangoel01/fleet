// A Mac's Terminal, Files and Screen Sharing, opened from its page: the row of buttons under its name, the setting up or
// sign-in they share, and the one question SSH asks the first time it meets a Mac whose helper does not vouch for it. The
// Raspberry Pi's page has Terminal and Files.

import Network
import NIOSSH
import SwiftUI

/// What a button opens.
enum RemoteKind: String, Identifiable, CaseIterable {
    case terminal, files, screen
    var id: String { rawValue }

    var title: String {
        switch self {
        case .terminal: "Terminal"
        case .files: "Files"
        case .screen: "Screen"
        }
    }

    var symbol: String {
        switch self {
        case .terminal: "apple.terminal"
        case .files: "folder"
        case .screen: "display"
        }
    }
}

/// A machine the buttons reach: a Mac, or a Linux machine (the Raspberry Pi, the VPS), which has no screen to share.
struct RemoteHost: Equatable {
    var address: String     // as this iPhone reaches it, and the key its login is kept under
    var name: String
    var isMac = true
    var door: HelperDoor? = nil
    var called: String? = nil   // what the sign-in's notes call it, where not "the Mac" or "the Pi": a Linux machine's name

    var kinds: [RemoteKind] { isMac ? RemoteKind.allCases : [.terminal, .files] }
    /// "the Mac", "the Pi" or a Linux machine's name, in the sign-in's notes.
    var noun: String { called ?? (isMac ? "the Mac" : "the Pi") }
}

/// Fleet's helper on a Mac, as far as setting up Terminal and Files goes: what it says of the Mac's Remote Login, and the
/// key this iPhone asks it with, when the helper takes this iPhone's key (nil: it cannot be asked).
struct HelperDoor: Equatable {
    var machine: Machine
    var login: Status.RemoteLogin
    var key: String?
    var locked: Bool
    /// What the helper brings up on the Mac's screen when asked (0.4.14 on): "sharing" for Remote Login and Screen Sharing.
    var opens: [String] = []

    static func == (a: HelperDoor, b: HelperDoor) -> Bool {
        a.machine.url == b.machine.url && a.login == b.login && a.key == b.key && a.locked == b.locked
    }
}

extension Mac {
    /// What its buttons reach, with its helper's word on Remote Login while the helper answers (0.4.9 on). `key` is this
    /// iPhone's key for the helpers' commands, used only where this Mac's helper takes it.
    func remote(key: String?) -> RemoteHost {
        let key = machine.key ?? key    // a computer paired over the home network takes the key made for it
        let door = status.flatMap { status in
            status.remoteLogin.map { HelperDoor(machine: machine, login: $0, key: status.takes(key) ? key : nil, locked: status.locked == true,
                                                opens: status.opens ?? []) }
        }
        // Kept by the address it was added by, or its helper's home address for one paired over the home network; reached
        // wherever it last answered (`Dial`).
        return RemoteHost(address: saved.remoteAddress, name: machine.name, isMac: isMac, door: door, called: isMac ? nil : machine.name)
    }
}

/// Where each computer is reached now, by the address its login and SSH identity are kept by (`Saved.remoteAddress`): the
/// address it last answered Fleet at, which may be its home network's while it was added by its Tailscale address.
/// Terminal, Files, Screen and the knock under their buttons connect there; logins and host keys stay where they are.
/// Kept up to date by the app's list (`Store`).
nonisolated enum Dial {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: [String: String] = [:]

    static func set(_ all: [String: String]) {
        lock.withLock { hosts = Dictionary(all.map { ($0.key.lowercased(), $0.value) }) { first, _ in first } }
    }

    static func host(_ address: String) -> String {
        lock.withLock { hosts[address.lowercased()] } ?? address
    }
}

/// The SSH identities Macs' helpers vouch for, by the address the Mac is reached at: the host keys in each helper's last
/// answer. A Mac that shows one of them needs no question, since its own helper, reached over the tailnet, named it.
@MainActor enum Vouched {
    static var keys: [String: [String]] = [:]
}

/// Terminal, Files and Screen as a row of buttons under the Mac's name, and a line under them that says whether they can
/// work: Remote Login on and the account signed in, or what is missing. A first tap with no login saved for the Mac
/// asks for it, then opens what was tapped. A long press offers the login again, to change it. While the Mac's helper
/// does not answer, the row is faded unless SSH answers, which it can when only the helper stopped.
struct RemoteActions: View {
    var host: RemoteHost
    var route: RemoteRoute
    var faded = false
    var refreshed = 0           // the page was pulled to refresh: look again

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(host.kinds) { kind in
                    Button { route.open(kind, on: host) } label: {
                        VStack(spacing: 5) {
                            Image(systemName: kind.symbol).font(.system(size: 19, weight: .medium)).frame(height: 22)
                            Text(kind.title).font(.caption.weight(.semibold))
                        }
                        .frame(width: 92, height: 60)
                        .foregroundStyle(.tint)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        // A small lock while the next tap asks for Face ID first.
                        .overlay(alignment: .topTrailing) {
                            if RemoteLock.shared.locked {
                                Image(systemName: "lock.fill").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.tertiary)
                                    .padding(8)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(Pressable(scale: 0.94))
                    .contextMenu {
                        Button("Sign-In Details…", systemImage: "person.crop.circle") { route.askSignIn() }
                    }
                    .accessibilityIdentifier("remote-\(kind.rawValue)")
                }
            }
            // The account read here, where a sign-in or a sign-out shows (`route.signIns`): the line alone would be
            // drawn again only when the knock's answer changes, and kept saying "signed in" after a Sign Out.
            ReachLine(reach: route.reach, host: host, user: route.signIns >= 0 ? Logins.load(host.address)?.user : nil)
        }
        .fixedSize()
        .frame(maxWidth: .infinity)
        .onChange(of: host.door?.login.hostKeys, initial: true) { _, keys in if let keys { Vouched.keys[host.address] = keys } }
        .opacity(faded && !route.reach.answers ? 0.45 : 1)
        .animation(.easeOut(duration: 0.2), value: route.reach)
        // Looked at on arrival, after a pull or a sign-in, and every half minute while the page shows.
        .task(id: "\(host.address) \(refreshed) \(route.signIns)") {
            while !Task.isCancelled {
                await route.check(host)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
}

/// The line under the buttons: a dot, green while Remote Login answers, and what it means for the three.
private struct ReachLine: View {
    var reach: Reach
    var host: RemoteHost
    var user: String?           // the account signed in to, if one is

    var body: some View {
        let (level, text) = words
        HStack(spacing: 6) {
            Circle().fill(level.color).frame(width: 7, height: 7)
            Text(text)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("remote-reach")
    }

    private var words: (Level, String) {
        let service = host.isMac ? "Remote Login" : "SSH"
        switch reach {
        case .checking:
            return (.off, "Checking \(service)…")
        case .answers(let screen):
            let who = user.map { "signed in as \($0)" } ?? (host.door != nil ? "not set up yet" : "not signed in yet")
            return (.ok, ["\(service) on", who, screen == false ? "Screen Sharing off" : nil].compactMap { $0 }.joined(separator: " · "))
        case .off:
            return (.warn, host.isMac ? "Remote Login is off: turn it on in the Mac's Sharing settings" : "SSH is off on \(host.noun)")
        case .silent:
            return (.off, "Out of reach right now")
        }
    }
}

/// Whether a Mac's Remote Login answers, and its Screen Sharing, found by knocking on their ports: that tells on, off and
/// out of reach apart without signing in.
enum Reach: Equatable {
    case checking
    case answers(screen: Bool?)     // Remote Login answers; Screen Sharing on, off, or not asked (the Pi has none)
    case off                        // the Mac turned the knock away: Remote Login is off
    case silent                     // nothing came back: asleep, off, or off the tailnet

    var answers: Bool { if case .answers = self { true } else { false } }
}

/// Where the buttons lead, kept by the Mac's page rather than the buttons: the page shows them in one place while the Mac
/// answers and in another while it does not, and a terminal open over it stays open when that changes.
@Observable
final class RemoteRoute {
    var signingIn: SignInAsk?
    var opened: RemoteKind?
    var sharing = false
    var reach = Reach.checking
    var signIns = 0             // each time the sign-in sheet goes, so the line under the buttons looks again
    @ObservationIgnored var then: RemoteKind?

    /// The sign-in sheet, and what to open once it is saved: nil when it was asked for to change the login. With the
    /// Mac's helper as it answered when the button was tapped, the sheet sets up with it, in place of the form.
    struct SignInAsk: Identifiable {
        let id = UUID()
        var opening: RemoteKind?
        var door: HelperDoor?
    }

    init() {
        RemoteLock.shared.follow(self)
    }

    /// Face ID first, unless unlocked in the last minute away (RemoteLock.swift), then the sign-in or what was tapped.
    func open(_ kind: RemoteKind, on host: RemoteHost) {
        Task {
            guard await RemoteLock.shared.unlock() else { return }
            if Logins.load(host.address) == nil { signingIn = SignInAsk(opening: kind, door: host.door) } else { show(kind) }
        }
    }

    /// The long press's Sign-In Details, which shows the account and its password: Face ID first, as for the pages.
    func askSignIn() {
        Task {
            guard await RemoteLock.shared.unlock() else { return }
            signingIn = SignInAsk()
        }
    }

    func show(_ kind: RemoteKind) {
        if kind == .screen { sharing = true } else { opened = kind }
    }

    /// Knocks on the host's SSH port, and on a Mac its Screen Sharing port too, at the ports its login names.
    func check(_ host: RemoteHost) async {
        let login = Logins.load(host.address)
        let address = Dial.host(host.address), sshPort = login?.sshPort ?? 22, screenPort = login?.screenPort ?? 5900
        async let ssh = knock(address, port: sshPort)
        async let screen = knock(address, port: screenPort)
        let door = await ssh
        let view: Knock? = host.isMac ? await screen : nil
        guard !Task.isCancelled else { return }
        switch door {
        case .open: reach = .answers(screen: view.map { $0 == .open })
        case .refused: reach = .off
        case .silent: reach = .silent
        }
    }
}

/// What a knock on a port got: a connection, a refusal (nothing listens there), or nothing in time.
nonisolated enum Knock: Sendable { case open, refused, silent }

/// Opens a TCP connection to `host`'s `port` and closes it at once, to see whether anything listens there.
nonisolated func knock(_ host: String, port: Int, within seconds: Double = 4) async -> Knock {
    if Tailnet.carries(host) {
        do {
            Darwin.close(try await Tailnet.dial(host, port, within: seconds))
            return .open
        } catch RemoteError.refused {
            return .refused
        } catch {
            return .silent
        }
    }
    guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .silent }
    let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
    let queue = DispatchQueue(label: "knock")
    return await withCheckedContinuation { waiting in
        let once = Once(waiting, connection)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.give(.open)
            case .waiting(let error), .failed(let error):
                // Network waits on a refusal for a better path; a refusal is the answer.
                if case .posix(let code) = error, code == .ECONNREFUSED { once.give(.refused) }
                else if case .failed = state { once.give(.silent) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + seconds) { once.give(.silent) }
    }
}

/// A knock's answer, given once, whichever comes first.
private nonisolated final class Once: @unchecked Sendable {
    private var waiting: CheckedContinuation<Knock, Never>?
    private let connection: NWConnection
    private let lock = NSLock()

    init(_ waiting: CheckedContinuation<Knock, Never>, _ connection: NWConnection) {
        self.waiting = waiting
        self.connection = connection
    }

    func give(_ answer: Knock) {
        lock.lock()
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        guard let waiting else { return }
        connection.cancel()
        waiting.resume(returning: answer)
    }
}

extension View {
    /// The sign-in sheet, the terminal and files pages and the screen, for `host`.
    func remoteRoutes(_ route: RemoteRoute, host: RemoteHost?) -> some View {
        @Bindable var route = route
        return sheet(item: $route.signingIn, onDismiss: {
            // What was tapped opens once the sheet has gone, if a login was saved for it.
            if let next = route.then { route.show(next) }
            route.then = nil
            route.signIns += 1
        }) { ask in
            if let host {
                // Opened by a first tap, on a Mac whose helper answers: set up with it. The long press's Sign-In Details,
                // the Pi, and an older helper: the form.
                if let door = ask.door {
                    SetUp(host: host, door: door, reach: route.reach) { route.then = ask.opening }
                } else {
                    SignIn(host: host) { route.then = ask.opening }
                }
            }
        }
        .navigationDestination(item: $route.opened) { kind in
            if let host {
                switch kind {
                case .terminal: TerminalPage(mac: host.address, name: host.name).lockedPage()
                case .files: FilesPage(mac: host.address, name: host.name).lockedPage()
                case .screen: EmptyView()
                }
            }
        }
        .fullScreenCover(isPresented: $route.sharing) {
            if let host, host.isMac { ScreenPage(mac: host.address, name: host.name).lockedPage() }
        }
    }
}

/// The Mac's account, as Terminal, Files and Screen Sharing sign in with it: its short user name and password, kept in this
/// iPhone's Keychain alone. This iPhone's key, to copy into the Mac's authorized_keys, lets Terminal and Files in without
/// the password; Screen Sharing always needs it.
struct SignIn: View {
    var host: RemoteHost
    var saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var login: Login
    @State private var copied = false
    @State private var forgotten = false
    @State private var advanced = false
    @FocusState private var focused: Field?

    private enum Field { case user, password }

    init(host: RemoteHost, saved: @escaping () -> Void) {
        self.host = host
        self.saved = saved
        _login = State(initialValue: Logins.load(host.address) ?? Login(user: Logins.lastUser ?? ""))
    }

    var body: some View {
        let known = Logins.load(host.address) != nil
        let user = login.user.trimmingCharacters(in: .whitespaces)
        NavigationStack {
            Form {
                Section {
                    TextField("User name", text: $login.user)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused, equals: .user)
                        .submitLabel(.next)
                        .onSubmit { focused = .password }
                        .accessibilityIdentifier("user")
                    SecureField("Password", text: $login.password)
                        .textContentType(.password)
                        .focused($focused, equals: .password)
                        .submitLabel(.done)
                        .onSubmit { if !user.isEmpty { save() } }
                        .accessibilityIdentifier("password")
                }
                // The key's text is a line of letters to paste, not to read: the button copies it, and carries it for
                // VoiceOver and the UI tests.
                if let line = PhoneKey.publicLine {
                    Section {
                        Button(copied ? "Copied" : "Copy This iPhone\u{2019}s Key", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            UIPasteboard.general.string = line
                            withAnimation(.smooth(duration: 0.2)) { copied = true }
                        }
                        .accessibilityValue(line)
                        .accessibilityIdentifier("copy-key")
                    }
                }
                // Ports almost never move, and the SSH identity is Fleet's to keep: both out of the way until asked for.
                Section {
                    DisclosureGroup(isExpanded: $advanced) {
                        PortField(title: "SSH", port: $login.sshPort, id: "ssh-port")
                        if host.isMac { PortField(title: "Screen Sharing", port: $login.screenPort, id: "screen-port") }
                        if let key = KnownHosts.key(for: host.address, port: login.sshPort), !forgotten {
                            LabeledContent("SSH identity") { Text(fingerprint(key)).font(.caption.monospaced()).lineLimit(2) }
                            Button("Forget SSH Identity", role: .destructive) {
                                KnownHosts.trust(nil, for: host.address, port: login.sshPort)
                                forgotten = true
                            }
                        }
                    } label: {
                        LabeledContent("Advanced") {
                            if !advanced { Text(host.isMac ? "SSH \(login.sshPort) · Screen \(login.screenPort)" : "SSH \(login.sshPort)") }
                        }
                    }
                }
                if known {
                    Section {
                        Button("Sign Out", role: .destructive) {
                            Logins.save(nil, for: host.address)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Sign In to \(host.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(user.isEmpty) }
            }
            .onAppear { focused = login.user.isEmpty ? .user : known ? nil : .password }
        }
    }

    private func save() {
        login.user = login.user.trimmingCharacters(in: .whitespaces)
        Logins.save(login, for: host.address)
        Logins.lastUser = login.user
        saved()
        dismiss()
    }
}

/// Setting up Terminal, Files and Screen on a Mac whose helper answers, in place of the form: what is on and what is
/// missing there, and one button that asks the Mac to let this iPhone in. The Mac asks "Allow this iPhone?" on its screen;
/// once that is allowed, the account the helper named is saved with no password, since Terminal and Files sign in with
/// this iPhone's key. Screen Sharing asks for the Mac's password the first time it opens. The form is a tap away.
struct SetUp: View {
    var host: RemoteHost
    var door: HelperDoor
    var saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reach: Reach
    @State private var login: Status.RemoteLogin
    @State private var locked: Bool
    @State private var step = Step.ready
    @State private var ports: Login
    @State private var byPassword = false
    @State private var advanced = false
    @State private var asking: Task<Void, Never>?
    @State private var sharing = Opening.ready   // Sharing settings brought up on the Mac, for Remote Login or Screen Sharing
    @State private var watching: Task<Void, Never>?

    enum Step: Equatable { case ready, asking, refused(String) }
    enum Opening: Equatable { case ready, opened, failed }

    init(host: RemoteHost, door: HelperDoor, reach: Reach, saved: @escaping () -> Void) {
        self.host = host
        self.door = door
        self.saved = saved
        _reach = State(initialValue: reach)
        _login = State(initialValue: door.login)
        _locked = State(initialValue: door.locked)
        _ports = State(initialValue: Logins.load(host.address) ?? Login(user: door.login.user))
    }

    /// The mark of this iPhone's key, as the helper lists the keys it lets in.
    private var mine: String? { PhoneKey.publicKey.flatMap { $0.split(separator: " ").dropFirst().first }.map { keyMark(String($0)) } }
    private var allowed: Bool { mine.map { login.allowed?.contains($0) == true } ?? false }

    var body: some View {
        if byPassword {
            SignIn(host: host, saved: saved)
        } else {
            NavigationStack {
                List {
                    Section {
                        remoteLogin
                        screenSharing
                        if sharingOff, door.opens.contains("sharing") {
                            Button(sharing == .opened ? "Open Sharing Again on \(host.name)" : "Open Sharing on \(host.name)") { openSharing() }
                                .accessibilityIdentifier("setup-open-sharing")
                        }
                        SetUpRow(state: .done, title: "Account", detail: login.user)
                        if login.hostKeys?.isEmpty == false {
                            SetUpRow(state: .done, title: "The Mac's identity", detail: "Known")
                        }
                        SetUpRow(state: allowed ? .done : step == .asking ? .waiting : .missing, title: "This iPhone", detail: iPhoneDetail)
                            .accessibilityIdentifier("setup-iphone")
                    } header: {
                        Text("On \(host.name)")
                    }
                    Section {
                        let waiting = !allowed && (step == .asking || door.key == nil || mine == nil)
                        Group {
                            if allowed {
                                Button("Done") { finish() }
                                    .accessibilityIdentifier("setup-done")
                            } else {
                                Button(step == .asking ? "Waiting for \(host.name)…" : "Let This iPhone In") { ask() }
                                    .disabled(waiting)
                                    .accessibilityIdentifier("setup-allow")
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .listRowBackground(Color.accentColor.opacity(waiting ? 0.45 : 1))
                    } footer: {
                        // Only what stands in the way: the button can't ask without Fleet's key.
                        if door.key == nil, !allowed { Text("Needs Fleet\u{2019}s key first: on a Mac, Fleet\u{2019}s menu \u{203A} Copy iPhone Key.") }
                    }
                    Section {
                        DisclosureGroup(isExpanded: $advanced) {
                            PortField(title: "SSH", port: $ports.sshPort, id: "ssh-port")
                            PortField(title: "Screen Sharing", port: $ports.screenPort, id: "screen-port")
                        } label: {
                            LabeledContent("Advanced") { if !advanced { Text("SSH \(ports.sshPort) · Screen \(ports.screenPort)") } }
                        }
                    }
                    Section {
                        Button("Sign In with a Password Instead") { byPassword = true }
                            .accessibilityIdentifier("setup-password")
                    }
                }
                .navigationTitle("Set Up \(host.name)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    // The number pad has no return key: this puts it away, back to the button.
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                            .accessibilityIdentifier("keyboard-done")
                    }
                }
                .animation(.smooth(duration: 0.25), value: allowed)
                .animation(.smooth(duration: 0.25), value: step)
                .animation(.smooth(duration: 0.25), value: reach)
                .task(id: "\(ports.sshPort) \(ports.screenPort)") { await look() }
                .onDisappear { asking?.cancel(); watching?.cancel() }
            }
        }
    }

    @ViewBuilder private var remoteLogin: some View {
        switch reach {
        case .answers: SetUpRow(state: .done, title: "Remote Login", detail: "On")
        case .off: SetUpRow(state: sharing == .opened ? .waiting : .missing, title: "Remote Login", detail: offDetail("Remote Login"))
        case .checking, .silent: SetUpRow(state: .waiting, title: "Remote Login", detail: "Not heard from yet")
        }
    }

    @ViewBuilder private var screenSharing: some View {
        if case .answers(let screen) = reach, let screen {
            SetUpRow(state: screen ? .done : sharing == .opened ? .waiting : .missing, title: "Screen Sharing",
                     detail: screen ? "On" : offDetail("Screen Sharing"))
        }
    }

    /// Remote Login off, or Screen Sharing: what Open Sharing brings up on the Mac.
    private var sharingOff: Bool {
        switch reach {
        case .off: true
        case .answers(let screen): screen == false
        default: false
        }
    }

    /// What to do about a switch that is off in the Mac's Sharing settings: where it is, or, once they are open on the
    /// Mac, to turn it on there.
    private func offDetail(_ what: String) -> String {
        switch sharing {
        case .opened: locked ? "\(host.name) is locked: unlock it, then turn on \(what) in Sharing" : "Turn on \(what) in Sharing, on \(host.name)"
        case .failed: "\(host.name) didn\u{2019}t open Sharing: turn on \(what) in System Settings \u{203A} General \u{203A} Sharing"
        case .ready: door.opens.contains("sharing") ? "Off" : "Off: turn it on in System Settings \u{203A} General \u{203A} Sharing"
        }
    }

    /// Asks the Mac's helper to bring up Sharing in System Settings there, then knocks every 3 seconds until what was off
    /// answers, for up to 5 minutes.
    private func openSharing() {
        watching?.cancel()
        watching = Task {
            sharing = await command(door.machine, "open/sharing", key: door.key) ? .opened : .failed
            guard sharing == .opened else { return }
            let until = Date().addingTimeInterval(300)
            while sharingOff, Date() < until, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await look()
            }
        }
    }

    private var iPhoneDetail: String {
        if allowed { return "Let in" }
        switch step {
        case .ready: return "Not let in yet"
        case .asking:
            return locked ? "\(host.name) is locked: unlock it, then click Allow in \u{201C}Allow this iPhone?\u{201D}"
                : "Click Allow in \u{201C}Allow this iPhone?\u{201D} on \(host.name)"
        case .refused(let why): return why
        }
    }

    /// Knocks on the ports as typed, so the rows say whether Remote Login and Screen Sharing answer there: once on
    /// opening, and again a moment after a port is changed.
    private func look() async {
        let address = host.address, sshPort = ports.sshPort, screenPort = ports.screenPort
        if reach != .checking { try? await Task.sleep(for: .milliseconds(400)) }
        guard !Task.isCancelled else { return }
        async let ssh = knock(address, port: sshPort)
        async let screen = knock(address, port: screenPort)
        let (door, view) = await (ssh, screen)
        guard !Task.isCancelled else { return }
        switch door {
        case .open: reach = .answers(screen: view == .open)
        case .refused: reach = .off
        case .silent: reach = .silent
        }
    }

    /// Asks the helper to let this iPhone's key in, then follows its status until the key is among those let in, the
    /// question goes unanswered or is refused, or two minutes pass.
    private func ask() {
        guard let line = PhoneKey.publicKey, let key = door.key, let mine else { return }
        step = .asking
        asking = Task {
            guard await command(door.machine, "remote/allow", key: key, headers: ["X-Fleet-SSH-Key": line], timeout: 10) else {
                step = .refused("\(host.name) did not take the request. Try again in a moment.")
                return
            }
            let until = Date().addingTimeInterval(130)
            while Date() < until {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                guard case .status(let status) = await fetch(door.machine), let now = status.remoteLogin else { continue }
                login = now
                locked = status.locked == true
                if now.allowed?.contains(mine) == true {
                    step = .ready
                    return
                }
                if now.asking != mine {
                    step = .refused("Not let in: \(host.name) said no, or nobody answered there.")
                    return
                }
            }
            step = .refused("Nobody answered on \(host.name) in 2 minutes.")
        }
    }

    private func finish() {
        ports.user = login.user
        Logins.save(ports, for: host.address)
        Logins.lastUser = login.user
        saved()
        dismiss()
    }
}

/// One line of the setting up: done (a green check), missing (an orange mark) or waiting (a spinner), what it is, and
/// what it means.
struct SetUpRow: View {
    enum Mark { case done, missing, waiting }
    var state: Mark
    var title: String
    var detail: String

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .missing: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                case .waiting: ProgressView()
                }
            }
            .font(.title3)
            .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A port, typed as a number. Its number is selected when the field is tapped, so what is typed replaces it.
private struct PortField: View {
    var title: String
    @Binding var port: Int
    var id: String
    // Text rather than a number format: a formatted field only sets the port when it is submitted, and a number pad
    // has no return key, so Save could keep the old port.
    @State private var text = ""
    @State private var selection: TextSelection?
    @FocusState private var editing: Bool

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $text, selection: $selection)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .focused($editing)
                .onAppear { text = String(port) }
                .onChange(of: editing) {
                    // After the tap has placed the cursor.
                    if editing { Task { selection = TextSelection(range: text.startIndex..<text.endIndex) } }
                }
                .onChange(of: text) {
                    let digits = String(text.filter(\.isNumber).prefix(5))
                    if digits != text { text = digits }
                    if let typed = Int(digits) { port = min(max(typed, 1), 65535) }
                }
                .accessibilityIdentifier(id)
        }
    }
}

/// The question SSH asks the first time this iPhone meets a Mac: whether the identity it shows is the Mac's. Over the
/// tailnet that is almost always so; the fingerprint is there to check against the Mac's own
/// (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the Mac).
struct TrustQuestion: Identifiable {
    let id = UUID()
    let name: String
    let fingerprint: String
    let answer: Answer

    /// The waiting connection's answer, given once whichever way the alert goes.
    final class Answer {
        private var waiting: CheckedContinuation<Bool, Never>?
        init(_ waiting: CheckedContinuation<Bool, Never>) { self.waiting = waiting }

        func give(_ trusted: Bool) {
            waiting?.resume(returning: trusted)
            waiting = nil
        }
    }

    /// Puts the question in `slot` and waits for the answer.
    static func ask(_ name: String, _ fingerprint: String, in slot: @escaping (TrustQuestion) -> Void) async -> Bool {
        await withCheckedContinuation { slot(TrustQuestion(name: name, fingerprint: fingerprint, answer: Answer($0))) }
    }
}

extension View {
    /// Asks `question`, once, and hands on the answer. Its buttons answer; a page that goes while it is asked answers no.
    func trustAlert(_ question: Binding<TrustQuestion?>) -> some View {
        alert("Trust \(question.wrappedValue?.name ?? "this Mac")?", isPresented: Binding(
            get: { question.wrappedValue != nil },
            set: { shown in if !shown { question.wrappedValue = nil } }
        ), presenting: question.wrappedValue) { asked in
            Button("Trust") { asked.answer.give(true) }
            Button("Cancel", role: .cancel) { asked.answer.give(false) }
        } message: { asked in
            Text("This is the first time this iPhone connects to \(asked.name) over SSH. Its identity is\n\(asked.fingerprint)")
        }
    }
}

/// Opens an SSH connection to the Mac at `address` with its saved login. A host key seen before must be the same; one
/// seen for the first time is put to the person by `ask`, and kept once trusted.
func openSSH(to address: String, name: String, ask: @escaping @MainActor @Sendable (String) async -> Bool) async throws -> SSHConnection {
    guard let login = Logins.load(address) else { throw RemoteError.rejected }
    let port = login.sshPort
    let check: HostKeyCheck = { @MainActor hostKey in
        let shown = String(openSSHPublicKey: hostKey)
        // One the Mac's own helper names is the Mac's: kept without a question, in place of one kept before, which a Mac
        // set up again no longer shows.
        if Vouched.keys[address]?.contains(shown) == true {
            if KnownHosts.key(for: address, port: port) != shown { KnownHosts.trust(shown, for: address, port: port) }
            return nil
        }
        if let trusted = KnownHosts.key(for: address, port: port) {
            return trusted == shown ? nil : .changedKey(fingerprint(shown))
        }
        guard await ask(fingerprint(shown)) else { return .untrusted }
        KnownHosts.trust(shown, for: address, port: port)
        return nil
    }
    return try await SSHConnection.open(host: Dial.host(address), port: port, user: login.user, password: login.password,
                                        key: PhoneKey.key(), check: check)
}

/// Lets the screen turn while a terminal or a Mac's screen is showing, which want the width; the rest of the app stays
/// upright. The app delegate gives iOS the orientations this allows.
enum Turning {
    static var allowed = false

    static func allow(_ on: Bool) {
        allowed = on
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if !on { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) }
        }
    }
}
