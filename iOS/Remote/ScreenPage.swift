// A Mac's screen, to see and to work: rootshell-vnc speaks Apple's Screen Sharing, signs in with the Mac's account, and
// draws the screen as wide as the iPhone. A glass bar along the bottom keeps the keyboard, Touch or Trackpad, the Mac's
// commands (⌘) and Done in reach, with the library's menu at its end for the rest. In Trackpad, the default, a finger
// anywhere moves the pointer as on a laptop's trackpad, so in portrait the space under the screen is the trackpad. The
// iPhone can be turned for the width. Done, or Close Connection in the menu, brings back the Mac's page.

import rootshellVNC
import SwiftUI

struct ScreenPage: View {
    var mac: String
    var name: String
    @Environment(\.dismiss) private var dismiss
    @State private var session: VNCSession
    @State private var controls = VNCDesktopControls()
    @State private var keyboard = VNCKeyboardCapture()
    @State private var connected = false
    @State private var failure: String?
    @State private var attempt = 0
    @State private var needsPassword = false

    init(mac: String, name: String) {
        self.mac = mac
        self.name = name
        _session = State(initialValue: VNCSession(configuration: ScreenQuality.chosen(for: Dial.host(mac)).configuration(for: Dial.host(mac))))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                RemoteDesktopView(session: session, keyboardCapture: keyboard, isFullScreen: true,
                                  initialPointerMode: ScreenPointer.current,
                                  hudMenuExtras: VNCHUDMenuExtras(display: {
                    Picker("Quality", selection: Binding(get: { ScreenQuality.chosen(for: Dial.host(mac)) }, set: { change($0) })) {
                        ForEach(ScreenQuality.offered(for: Dial.host(mac))) { Text($0.title).tag($0) }
                    }
                }))
                .desktopControls(controls)
                .hudAccessory(docksToBottom: true, providesKeyboardButton: true,
                              buttonStyle: { _ in VNCHUDButtonStyle(size: CGSize(width: 44, height: 44), symbolPointSize: 17) },
                              behind: { width in Color.clear.frame(width: width, height: 1) },
                              beside: { _ in ScreenBar(controls: controls, keyboard: keyboard) { dismiss() } })
                .ignoresSafeArea()
                if connected && failure == nil { TrackpadHint(session: session, controls: controls, keyboard: keyboard, size: proxy.size) }
                if needsPassword {
                    ScreenPassword(name: name, user: Logins.load(mac)?.user ?? "", close: { dismiss() }) { password in
                        guard var login = Logins.load(mac) else { return }
                        login.password = password
                        Logins.save(login, for: mac)
                        needsPassword = false
                        connect()
                    }
                } else if !connected || failure != nil {
                    ScreenState(name: name, failure: failure, retry: connect, close: { dismiss() })
                }
            }
        }
        .task(id: attempt) { await open() }
        .onChange(of: session.connectionState) { _, state in
            switch state {
            case .connected:
                connected = true
                failure = nil
            case .failed(let reason):
                failure = reason
            case .disconnected:
                // Close Connection, from the desktop's own menu, closes the page with it.
                if connected { dismiss() }
            default:
                break
            }
        }
        .onChange(of: controls.pointerMode) { _, mode in ScreenPointer.current = mode }
        .onAppear { Turning.allow(true) }
        .onDisappear {
            session.disconnect()
            Turning.allow(false)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    private func connect() {
        failure = nil
        attempt += 1
    }

    private func open() async {
        guard let login = Logins.load(mac) else { return failure = RemoteError.rejected.errorDescription }
        // A Mac set up with its helper has no password saved: Terminal and Files need none. Screen Sharing does.
        guard !login.password.isEmpty else { return needsPassword = true }
        do {
            try await session.connect(credentials: VNCCredentials(host: Dial.host(mac), port: UInt16(clamping: login.screenPort),
                                                                  password: login.password, username: login.user))
        } catch {
            failure = RemoteError.from(error, host: name, port: login.screenPort).errorDescription
        }
    }

    /// A new quality takes a new connection, which the session makes in place.
    private func change(_ quality: ScreenQuality) {
        ScreenQuality.current = quality
        if !session.reconnect(with: quality.configuration(for: Dial.host(mac))) {
            session = VNCSession(configuration: quality.configuration(for: Dial.host(mac)))
            connected = false
            connect()
        }
    }
}

/// The bar along the bottom, on the library's glass beside its menu: the keyboard, Touch or Trackpad, the Mac's
/// commands, and Done.
private struct ScreenBar: View {
    var controls: VNCDesktopControls
    var keyboard: VNCKeyboardCapture
    var done: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button { keyboard.softwareKeyboardRequested.toggle() } label: {
                Image(systemName: keyboard.softwareKeyboardRequested ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 17)).frame(width: 44, height: 44)
            }
            .accessibilityLabel(keyboard.softwareKeyboardRequested ? "Hide Keyboard" : "Show Keyboard")
            Picker("Pointer", selection: Binding(get: { controls.pointerMode }, set: { controls.setPointerMode($0) })) {
                Text("Touch").tag(RemotePointerMode.direct)
                Text("Trackpad").tag(RemotePointerMode.trackpad)
            }
            .pickerStyle(.segmented)
            .frame(width: 148)
            .accessibilityIdentifier("pointer")
            VNCRemoteCommandsMenu(controls: controls)
                .labelStyle(.iconOnly)
                .font(.system(size: 17))
                .frame(width: 44, height: 44)
            Spacer(minLength: 2)
            Button("Done", action: done)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.accentColor)
        }
        .padding(.leading, 4)
        .tint(.white)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

/// In portrait, under the Mac's screen: what a finger does there. Words only; the touches go to the screen's view, which
/// takes them anywhere on the page.
private struct TrackpadHint: View {
    var session: VNCSession
    var controls: VNCDesktopControls
    var keyboard: VNCKeyboardCapture
    var size: CGSize

    var body: some View {
        let width = CGFloat(session.framebufferWidth), height = CGFloat(session.framebufferHeight)
        // The screen as wide as the page, in the middle of what the bar along the bottom leaves.
        let picture = width > 0 ? size.width * height / width : 0
        let below = (size.height - 60) / 2 + picture / 2 + 18
        let room = size.height - 74 - below
        if size.width < size.height, picture > 0, room > 90, !keyboard.softwareKeyboardRequested {
            VStack(spacing: 6) {
                Image(systemName: controls.pointerMode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left")
                    .font(.title2)
                Text(controls.pointerMode == .trackpad ? "Trackpad" : "Touch").font(.subheadline.weight(.semibold))
                Text(controls.pointerMode == .trackpad
                     ? "Drag anywhere to move the pointer, tap to click, two fingers to scroll."
                     : "Tap on the screen where you want to click.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white.opacity(0.45))
            .padding(20)
            .frame(width: size.width - 32, height: room)
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)))
            .position(x: size.width / 2, y: below + room / 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Over the screen until it shows: connecting, or why it could not, with Try Again and Close.
private struct ScreenState: View {
    var name: String
    var failure: String?
    var retry: () -> Void
    var close: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            if let failure {
                Image(systemName: "display.trianglebadge.exclamationmark").font(.largeTitle).foregroundStyle(.secondary)
                Text(failure).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("Close", action: close).buttonStyle(.bordered)
                    Button("Try Again", action: retry).buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView()
                Text("Connecting to \(name)…").foregroundStyle(.secondary)
                Button("Cancel", action: close).buttonStyle(.bordered)
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .environment(\.colorScheme, .dark)
    }
}

/// The Mac's password, asked the first time Screen opens on a Mac set up without one, since Screen Sharing always signs in
/// with it. Kept with the rest of the sign-in, in this iPhone's Keychain.
private struct ScreenPassword: View {
    var name: String
    var user: String
    var close: () -> Void
    var signIn: (String) -> Void
    @State private var password = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.display").font(.largeTitle).foregroundStyle(.secondary)
            Text("Screen Sharing signs in with the password of \(user) on \(name).").multilineTextAlignment(.center)
            SecureField("Password", text: $password)
                .textContentType(.password)
                .focused($typing)
                .submitLabel(.go)
                .onSubmit { if !password.isEmpty { signIn(password) } }
                .padding(12)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityIdentifier("screen-password")
            Text("Kept in this iPhone's Keychain with the rest of the sign-in.").font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Cancel", action: close).buttonStyle(.bordered)
                Button("Sign In") { signIn(password) }.buttonStyle(.borderedProminent).disabled(password.isEmpty)
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .environment(\.colorScheme, .dark)
        .onAppear { typing = true }
    }
}

/// How the screen comes across, as Screen Sharing on a Mac offers it. Standard is the default: compressed, over the one
/// connection, so it works on any network. High Performance streams video over UDP, which a Mac with Apple silicon on a
/// good connection can give; Full Quality sends every pixel as it is.
enum ScreenQuality: String, CaseIterable, Identifiable {
    case standard, high, full
    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .high: "High Performance"
        case .full: "Full Quality"
        }
    }

    /// The choice as last made.
    static var current: ScreenQuality {
        get { UserDefaults.standard.string(forKey: "screenQuality").flatMap(ScreenQuality.init) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "screenQuality") }
    }

    /// High Performance's video needs UDP, which Fleet's own Tailscale does not carry for an app: across it, the picture
    /// comes over its one TCP connection, Standard or Full Quality.
    static func offered(for host: String) -> [ScreenQuality] { Tailnet.carries(host) ? [.standard, .full] : allCases }

    /// The choice as last made, where `host`'s way can give it: else Standard.
    static func chosen(for host: String) -> ScreenQuality { offered(for: host).contains(current) ? current : .standard }

    func configuration(for host: String) -> VNCConfiguration {
        let tunnel: VNCTransportProvider? = Tailnet.carries(host) ? tailnetTransport : nil
        // The Mac's own sound stays on the Mac. A dropped connection is said, not retried behind the person's back.
        return VNCConfiguration(videoQualityMode: self == .high ? .adaptive : self == .full ? .fullQuality : .standard,
                                enableRemoteAudio: false,
                                reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0),
                                transportProvider: tunnel)
    }
}

/// Touch or Trackpad, as last chosen: Trackpad at first, which works the same whether the finger is on the Mac's screen
/// or under it.
enum ScreenPointer {
    static var current: RemotePointerMode {
        get { UserDefaults.standard.string(forKey: "screenPointer").flatMap(RemotePointerMode.init) ?? .trackpad }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "screenPointer") }
    }
}
