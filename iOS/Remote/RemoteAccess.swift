// A Mac's Terminal, Files and Screen Sharing, opened from its page: the row of buttons under its name, the sign-in they
// share, and the one question SSH asks the first time it meets a Mac. The Raspberry Pi's page has Terminal and Files.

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

/// A machine the buttons reach: a Mac, or the Raspberry Pi, which has no screen to share.
struct RemoteHost: Equatable {
    var address: String     // as this iPhone reaches it, and the key its login is kept under
    var name: String
    var isMac = true

    var kinds: [RemoteKind] { isMac ? RemoteKind.allCases : [.terminal, .files] }
    /// "the Mac" or "the Pi", in the sign-in's notes.
    var noun: String { isMac ? "the Mac" : "the Pi" }
}

extension Mac {
    var remote: RemoteHost { RemoteHost(address: id, name: machine.name) }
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
                    Button { route.open(kind, on: host.address) } label: {
                        VStack(spacing: 5) {
                            Image(systemName: kind.symbol).font(.system(size: 19, weight: .medium)).frame(height: 22)
                            Text(kind.title).font(.caption.weight(.semibold))
                        }
                        .frame(width: 92, height: 60)
                        .foregroundStyle(.tint)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(Pressable(scale: 0.94))
                    .contextMenu {
                        Button("Sign-In Details…", systemImage: "person.crop.circle") { route.signingIn = RemoteRoute.SignInAsk() }
                    }
                    .accessibilityIdentifier("remote-\(kind.rawValue)")
                }
            }
            ReachLine(reach: route.reach, host: host)
        }
        .fixedSize()
        .frame(maxWidth: .infinity)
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
            let who = Logins.load(host.address).map { "signed in as \($0.user)" } ?? "not signed in yet"
            return (.ok, ["\(service) on", who, screen == false ? "Screen Sharing off" : nil].compactMap { $0 }.joined(separator: " · "))
        case .off:
            return (.warn, host.isMac ? "Remote Login is off: turn it on in the Mac's Sharing settings" : "SSH is off on the Pi")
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

    /// The sign-in sheet, and what to open once it is saved: nil when it was asked for to change the login.
    struct SignInAsk: Identifiable {
        let id = UUID()
        var opening: RemoteKind?
    }

    func open(_ kind: RemoteKind, on address: String) {
        if Logins.load(address) == nil { signingIn = SignInAsk(opening: kind) } else { show(kind) }
    }

    func show(_ kind: RemoteKind) {
        if kind == .screen { sharing = true } else { opened = kind }
    }

    /// Knocks on the host's SSH port, and on a Mac its Screen Sharing port too, at the ports its login names.
    func check(_ host: RemoteHost) async {
        let login = Logins.load(host.address)
        let address = host.address, sshPort = login?.sshPort ?? 22, screenPort = login?.screenPort ?? 5900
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
            if let host { SignIn(host: host) { route.then = ask.opening } }
        }
        .navigationDestination(item: $route.opened) { kind in
            if let host {
                switch kind {
                case .terminal: TerminalPage(mac: host.address, name: host.name)
                case .files: FilesPage(mac: host.address, name: host.name)
                case .screen: EmptyView()
                }
            }
        }
        .fullScreenCover(isPresented: $route.sharing) {
            if let host, host.isMac { ScreenPage(mac: host.address, name: host.name) }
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
                } footer: {
                    if host.isMac {
                        Text("The account on \(host.name), by its short name, as its home folder is named. Kept in this iPhone's Keychain only. On the Mac, turn on Remote Login for Terminal and Files, and Screen Sharing for its screen, in System Settings > General > Sharing.")
                    } else {
                        Text("The account on \(host.name) that ssh signs in to. Kept in this iPhone's Keychain only.")
                    }
                }
                if let line = PhoneKey.publicLine {
                    Section {
                        Text(line).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("phone-key")
                        Button(copied ? "Copied" : "Copy Key", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            UIPasteboard.general.string = line
                            withAnimation(.smooth(duration: 0.2)) { copied = true }
                        }
                        .accessibilityIdentifier("copy-key")
                    } header: {
                        Text("This iPhone's key")
                    } footer: {
                        Text("Add it as a line to ~/.ssh/authorized_keys on \(host.noun), and Terminal and Files sign in without the password. It never leaves this iPhone.")
                    }
                }
                Section {
                    PortField(title: "SSH", port: $login.sshPort, id: "ssh-port")
                    if host.isMac { PortField(title: "Screen Sharing", port: $login.screenPort, id: "screen-port") }
                } header: {
                    Text(host.isMac ? "Ports" : "Port")
                } footer: {
                    Text(host.isMac ? "Leave them as they are unless the Mac's services were moved: 22 and 5900." : "Leave it as it is unless ssh was moved: 22.")
                }
                if known || KnownHosts.key(for: host.address, port: login.sshPort) != nil {
                    Section {
                        if let key = KnownHosts.key(for: host.address, port: login.sshPort), !forgotten {
                            LabeledContent("SSH identity") { Text(fingerprint(key)).font(.caption.monospaced()).lineLimit(2) }
                            Button("Forget SSH Identity", role: .destructive) {
                                KnownHosts.trust(nil, for: host.address, port: login.sshPort)
                                forgotten = true
                            }
                        }
                        if known {
                            Button("Sign Out", role: .destructive) {
                                Logins.save(nil, for: host.address)
                                dismiss()
                            }
                        }
                    } footer: {
                        Text("The identity is the one \(host.name) showed the first time. Forget it only after reinstalling or replacing \(host.noun).")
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
        if let trusted = KnownHosts.key(for: address, port: port) {
            return trusted == shown ? nil : .changedKey(fingerprint(shown))
        }
        guard await ask(fingerprint(shown)) else { return .untrusted }
        KnownHosts.trust(shown, for: address, port: port)
        return nil
    }
    return try await SSHConnection.open(host: address, port: port, user: login.user, password: login.password, key: PhoneKey.key(), check: check)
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
