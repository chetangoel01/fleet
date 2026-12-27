// A Mac's screen, to see and to work: rootshell-vnc speaks Apple's Screen Sharing, signs in with the Mac's account, and
// gives the touch, trackpad and keyboard controls and the menu (bottom right) that hold the rest. It fills the iPhone,
// which can be turned for the width. Close Connection in that menu, or Done, brings back the Mac's page.

import rootshellVNC
import SwiftUI

struct ScreenPage: View {
    var mac: String
    var name: String
    @Environment(\.dismiss) private var dismiss
    @State private var session = VNCSession(configuration: ScreenQuality.current.configuration)
    @State private var connected = false
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteDesktopView(session: session, isFullScreen: true, hudMenuExtras: VNCHUDMenuExtras(display: {
                Picker("Quality", selection: Binding(get: { ScreenQuality.current }, set: { change($0) })) {
                    ForEach(ScreenQuality.allCases) { Text($0.title).tag($0) }
                }
            }))
            .ignoresSafeArea()
            if !connected || failure != nil {
                ScreenState(name: name, failure: failure, retry: connect, close: { dismiss() })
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
        guard !login.password.isEmpty else {
            return failure = "Screen Sharing signs in with the Mac's password, which is not saved for \(name). Add it in Sign-In Details: a long press on Screen."
        }
        do {
            try await session.connect(credentials: VNCCredentials(host: mac, port: UInt16(clamping: login.screenPort),
                                                                  password: login.password, username: login.user))
        } catch {
            failure = RemoteError.from(error, host: name, port: login.screenPort).errorDescription
        }
    }

    /// A new quality takes a new connection, which the session makes in place.
    private func change(_ quality: ScreenQuality) {
        ScreenQuality.current = quality
        if !session.reconnect(with: quality.configuration) {
            session = VNCSession(configuration: quality.configuration)
            connected = false
            connect()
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

    static var current: ScreenQuality {
        get { UserDefaults.standard.string(forKey: "screenQuality").flatMap(ScreenQuality.init) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "screenQuality") }
    }

    var configuration: VNCConfiguration {
        // The Mac's own sound stays on the Mac. A dropped connection is said, not retried behind the person's back.
        VNCConfiguration(videoQualityMode: self == .high ? .adaptive : self == .full ? .fullQuality : .standard,
                         enableRemoteAudio: false,
                         reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
    }
}
