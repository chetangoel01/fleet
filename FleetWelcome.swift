// Fleet's first minutes on a Mac of someone new: the window opens by itself the first time, with Pair your iPhone at its
// top, and pairing open; once an iPhone is in, the Mac's half of setting up (Tailscale, Remote Login, Screen Sharing),
// each ticking by itself as it is turned on. The iPhone's half is its "Finish setting up" card (iOS/SetupCard.swift).
// A Mac that opened Fleet before this shows none of it, but for the pairing panel while pairing is open.

import AppKit
import CoreImage.CIFilterBuiltins
import Network
import SwiftUI

/// Where this Mac is in it, kept as "onboarding" in Fleet's settings: "pair" from the first open until an iPhone is
/// paired, "finish" while the Mac's half is left, "done" after, or nil on a Mac that opened Fleet before 0.4.14.
/// `--welcome pair`, `pairing` (open, as if for 10 minutes) or `finish` shows a stage for pictures, and keeps nothing.
enum Welcome {
    private static let key = "onboarding"
    private static let shown: String? = CommandLine.arguments.firstIndex(of: "--welcome").flatMap { CommandLine.arguments.dropFirst($0 + 1).first }

    static var stage: String? {
        get { shown ?? UserDefaults.standard.string(forKey: key) }
        set { if shown == nil { UserDefaults.standard.set(newValue, forKey: key) } }
    }

    /// Whether a stage is shown for pictures (`--welcome`): then as for a Mac with no iPhone paired yet.
    static var forPictures: Bool { shown != nil }

    /// Until when pairing is open, or as if open for pictures.
    static var pairingUntil: Date? { shown == "pairing" ? Date().addingTimeInterval(599) : pairingOpenUntil() }

    /// Opening Fleet while it runs, from Finder, Spotlight or the iPhone's "Open Fleet on …": until a first iPhone is
    /// paired, that also opens pairing, so the iPhone that asked goes on by itself.
    static func reopened() {
        if stage == "pair", pairedPhones().isEmpty, pairingOpenUntil() == nil { takePairing(true) }
        openWindow(.overview)
    }
}

/// Where someone new gets Fleet for their iPhone, as the pairing panel's code says it.
func qrCode(_ text: String) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
          let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: output.extent.width / 10, height: output.extent.height / 10))
}

/// At the top of the overview: Pair your iPhone while that is the stage or pairing is open, then Finish setting up.
struct WelcomePanels: View {
    @State private var tick = 0     // redrawn every few seconds, for the minutes left and what has been turned on

    var body: some View {
        let _ = tick
        let phones = Welcome.forPictures ? [] : pairedPhones()
        let stage = Welcome.stage
        Group {
            if stage == "finish" && Welcome.forPictures {
                FinishPanel()
            } else if (stage == "pair" && phones.isEmpty) || Welcome.pairingUntil != nil {
                PairPanel(until: Welcome.pairingUntil, first: phones.isEmpty)
            } else if stage == "finish" || (stage == "pair" && !phones.isEmpty) {
                FinishPanel()
            }
        }
        .task {
            while !Task.isCancelled {
                // A first iPhone in: on to the Mac's half.
                if Welcome.stage == "pair", !pairedPhones().isEmpty { Welcome.stage = "finish" }
                tick += 1
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

/// Pair your iPhone: a code for the iPhone's camera that leads to Fleet for iPhone, what to do there, and whether this
/// Mac takes pairing now, with the button that opens it when it does not.
private struct PairPanel: View {
    var until: Date?
    var first: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .center, spacing: 22) {
            if let code = qrCode(phoneAppPage.absoluteString) {
                Image(nsImage: code).interpolation(.none).resizable()
                    .frame(width: 112, height: 112)
                    .padding(8)
                    .background(.white, in: RoundedRectangle(cornerRadius: 10))
                    .help(phoneAppPage.absoluteString)
                    .accessibilityLabel("Code that opens Fleet for iPhone")
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(first ? "Pair your iPhone" : "Pair another iPhone").font(.title2.weight(.semibold))
                Text("Get Fleet on your iPhone, open it on this Wi\u{2011}Fi and tap Find Computers.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let until {
                    let minutes = max(1, Int((until.timeIntervalSinceNow / 60).rounded(.up)))
                    HStack(spacing: 10) {
                        Label("Ready to pair · \(minutes) min", systemImage: "iphone.radiowaves.left.and.right")
                            .foregroundStyle(.green).font(.headline)
                        Button("Stop") { takePairing(false) }.controlSize(.small)
                    }
                    .padding(.top, 4)
                } else {
                    Button("Pair iPhone") { takePairing(true) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(scheme == .dark ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.25)))
    }
}

/// The Mac's half of setting up, once an iPhone is paired: Tailscale for reaching it away from home, Remote Login for
/// Terminal and Files on the iPhone, Screen Sharing for its Screen. Each ticks as this Mac turns it on, and the panel goes
/// once all three are, or when closed.
private struct FinishPanel: View {
    @State private var remoteLogin = false
    @State private var screenSharing = false
    @State private var finished = false

    private var onTailnet: Bool {
        fleet.macs.first { $0.machine.url.host == "127.0.0.1" }?.status?.network?.tailscale != nil
    }

    var body: some View {
        let tailscaleThere = FileManager.default.fileExists(atPath: "/Applications/Tailscale.app")
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: finished ? "checkmark.circle.fill" : "sparkles").foregroundStyle(finished ? Color.green : Color.accentColor)
                Text(finished ? "This Mac is set up" : "Finish setting up this Mac").font(.headline)
                Spacer()
                Button { Welcome.stage = "done"; fleet.refresh() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Hide")
            }
            VStack(spacing: 0) {
                FinishRow(symbol: "point.3.filled.connected.trianglepath.dotted", title: "Tailscale",
                          detail: "Your iPhone reaches this Mac away from home", done: onTailnet,
                          action: tailscaleThere ? "Open Tailscale" : "Get Tailscale\u{2026}") {
                    NSWorkspace.shared.open(tailscaleThere ? URL(fileURLWithPath: "/Applications/Tailscale.app")
                                                           : URL(string: "macappstore://apps.apple.com/app/id1475387142")!)
                }
                Divider()
                FinishRow(symbol: "apple.terminal", title: "Remote Login", detail: "Terminal and Files on your iPhone", done: remoteLogin,
                          action: "Open Sharing\u{2026}") { openSharing() }
                Divider()
                FinishRow(symbol: "display", title: "Screen Sharing", detail: "This Mac\u{2019}s screen on your iPhone", done: screenSharing,
                          action: "Open Sharing\u{2026}") { openSharing() }
            }
            .padding(.horizontal, 12)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.2)))
        .animation(.smooth(duration: 0.25), value: remoteLogin)
        .animation(.smooth(duration: 0.25), value: screenSharing)
        // Whether Remote Login and Screen Sharing answer on this Mac, every 3 seconds while the panel shows.
        .task {
            while !Task.isCancelled {
                async let ssh = listens(22)
                async let screen = listens(5900)
                (remoteLogin, screenSharing) = await (ssh, screen)
                if onTailnet, remoteLogin, screenSharing, !finished {
                    finished = true
                    try? await Task.sleep(for: .seconds(2))
                    Welcome.stage = "done"
                    fleet.refresh()
                    return
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func openSharing() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!)
    }
}

private struct FinishRow: View {
    var symbol: String
    var title: String
    var detail: String
    var done: Bool
    var action: String
    var act: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if done {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3).accessibilityLabel("On")
            } else {
                Button(action, action: act)
            }
        }
        .padding(.vertical, 10)
    }
}

/// Whether something on this Mac listens on `port` on the loopback address: Remote Login on 22, Screen Sharing on 5900.
nonisolated func listens(_ port: UInt16) async -> Bool {
    let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    let queue = DispatchQueue(label: "listens")
    return await withCheckedContinuation { waiting in
        let once = ListenOnce(waiting, connection)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: once.give(true)
            case .waiting, .failed: once.give(false)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2) { once.give(false) }
    }
}

/// A look's answer, given once, whichever comes first.
private nonisolated final class ListenOnce: @unchecked Sendable {
    private var waiting: CheckedContinuation<Bool, Never>?
    private let connection: NWConnection
    private let lock = NSLock()

    init(_ waiting: CheckedContinuation<Bool, Never>, _ connection: NWConnection) {
        self.waiting = waiting
        self.connection = connection
    }

    func give(_ answer: Bool) {
        lock.lock()
        let waiting = self.waiting
        self.waiting = nil
        lock.unlock()
        guard let waiting else { return }
        connection.cancel()
        waiting.resume(returning: answer)
    }
}
