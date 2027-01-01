// Finding the computers on this Wi‑Fi, and pairing with one. Each helper that answers on the home network says so by
// Bonjour (`_fleet._tcp`, fleetd/main.swift and helper/); pairing gives this iPhone a key of its own for that computer
// once the person there clicks Allow, after checking that both screens show the same six digits.

import CryptoKit
import Network
import SwiftUI
import UIKit

/// Where a person gets Fleet for a computer that is not on the list yet: the site's downloads, a Mac's, a Linux machine's
/// and a Windows PC's side by side.
let downloadPage = URL(string: "https://chetangoel01.github.io/fleet/#download")!

/// A computer Bonjour found on this Wi‑Fi, as its helper describes itself: its name, what it is, its model, and the start
/// of its certificate's fingerprint, which tells it apart from any other and finds it again at a new address.
/// What this iPhone calls itself when it pairs: its own name, or `-phoneName iPhone` for pictures from a simulator,
/// whose name is the simulator's ("Fleet iPhone 17").
let phoneName = UserDefaults.standard.string(forKey: "phoneName") ?? UIDevice.current.name

struct Nearby: Identifiable, Hashable {
    var name: String
    var kind: String            // "mac", "linux" or "windows"
    var model: String?
    var id: String              // the first 16 hexadecimal characters of the certificate's fingerprint
    var endpoint: NWEndpoint

    static func == (a: Nearby, b: Nearby) -> Bool { a.id == b.id && a.name == b.name && a.endpoint == b.endpoint }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// "Mac", "Linux" or "Windows PC", under its name.
    var kindName: String { kind == "linux" ? "Linux" : kind == "windows" ? "Windows PC" : "Mac" }
}

/// Bonjour's list of Fleet's helpers on this Wi‑Fi, kept while something shows it. iOS asks the person once whether
/// Fleet may look, the first time it does; `denied` is their No, which Settings can change.
@MainActor @Observable
final class NearbyBrowser {
    static let shared = NearbyBrowser()
    private(set) var found: [Nearby] = []
    private(set) var denied = false
    private(set) var looking = false
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var users = 0
    /// A UI test's scratch helper, at an address in place of Bonjour (`-nearbyHelper 127.0.0.1:4798`), a Mac's or, with
    /// `-nearbyKind linux`, a Linux machine's.
    @ObservationIgnored private let standInAddress = UserDefaults.standard.string(forKey: "nearbyHelper")
    @ObservationIgnored private let standInKind = UserDefaults.standard.string(forKey: "nearbyKind") ?? "mac"
    /// The name it goes by, `-nearbyName studio`, for pictures; scratch-mac or scratch-linux without it.
    @ObservationIgnored private let standInName = UserDefaults.standard.string(forKey: "nearbyName")
    /// Whether a UI test's stand-in is in Bonjour's place, which is on this Wi‑Fi whatever the simulator's network is.
    var standIn: Bool { standInAddress != nil }

    func start() {
        users += 1
        guard browser == nil else { return }
        looking = true
        if let standIn = standInAddress, let colon = standIn.lastIndex(of: ":"), let port = NWEndpoint.Port(String(standIn[standIn.index(after: colon)...])) {
            found = [Nearby(name: standInName ?? "scratch-\(standInKind)", kind: standInKind, model: standInKind == "mac" ? "Mac16,10" : "Linux computer",
                            id: "scratch", endpoint: .hostPort(host: NWEndpoint.Host(String(standIn[..<colon])), port: port))]
            return
        }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_fleet._tcp", domain: "local."), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            let list = results.compactMap { result -> Nearby? in
                guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let record) = result.metadata,
                      let id = record["id"], id.count >= 16 else { return nil }
                return Nearby(name: name, kind: record["kind"] ?? "mac", model: record["model"], id: id, endpoint: result.endpoint)
            }
            MainActor.assumeIsolated {
                // Macs first, then the rest, each by name.
                self.found = list.sorted { a, b in
                    (a.kind == "mac") != (b.kind == "mac") ? a.kind == "mac" : a.name.lowercased() < b.name.lowercased()
                }
                self.looking = false
            }
        }
        browser.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self.denied = false
                // kDNSServiceErr_PolicyDenied: Local Network is off for Fleet.
                case .waiting(.dns(-65570)), .failed(.dns(-65570)): self.denied = true; self.looking = false
                default: break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        browser?.cancel()
        browser = nil
    }
}

/// Where a found computer answers: its IPv4 address and port, "192.168.1.20:4792", as a connection to it learns them.
/// Nil when it cannot be reached within 5 seconds.
func address(of endpoint: NWEndpoint) async -> String? {
    if case .hostPort(let host, let port) = endpoint { return "\(host):\(port.rawValue)" }
    let parameters = NWParameters.tcp
    (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
    let connection = NWConnection(to: endpoint, using: parameters)
    nonisolated final class Once: @unchecked Sendable { var done = false }
    let once = Once()
    return await withCheckedContinuation { continuation in
        // Every handler runs on the main queue, so `once` is only ever touched there.
        let finish: @Sendable (String?) -> Void = { found in
            guard !once.done else { return }
            once.done = true
            connection.cancel()
            continuation.resume(returning: found)
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if case .hostPort(.ipv4(let address), let port) = connection.currentPath?.remoteEndpoint {
                    finish("\(address.rawValue.map(String.init).joined(separator: ".")):\(port.rawValue)")
                } else {
                    finish(nil)
                }
            case .failed, .cancelled: finish(nil)
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(nil) }
    }
}

/// The keys this iPhone made for the computers it paired with, by their certificates' fingerprints: in this iPhone's
/// Keychain alone, in no backup and on no other device, as the copied key is.
enum PairedKeys {
    private static let lock = NSLock()
    private static var kept: [String: String] = [:]
    private static func item(_ pin: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.chetangoel.fleet.paired",
         kSecAttrAccount as String: pin]
    }

    static func key(for pin: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let key = kept[pin] { return key }
        var found: CFTypeRef?
        SecItemCopyMatching(item(pin).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &found)
        let key = (found as? Data).map { String(decoding: $0, as: UTF8.self) }
        kept[pin] = key
        return key
    }

    static func save(_ key: String, for pin: String) {
        lock.lock(); defer { lock.unlock() }
        SecItemDelete(item(pin) as CFDictionary)
        SecItemAdd(item(pin).merging([kSecValueData as String: Data(key.utf8),
                                      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        kept[pin] = key
    }

    static func remove(for pin: String) {
        lock.lock(); defer { lock.unlock() }
        SecItemDelete(item(pin) as CFDictionary)
        kept[pin] = nil
    }
}

func hexString<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }

/// The six digits both sides show, as "482 913": worked out of the helper's certificate as this iPhone saw it, the key it
/// made, its own number and the helper's. The helper works them out the same way (fleetd's `pairingDigits`, helper/).
func pairingDigits(fingerprint: String, key: String, phoneNonce: Data, helperNonce: Data) -> String {
    var input = Data("fleet pairing 1".utf8)
    var index = fingerprint.startIndex
    while index < fingerprint.endIndex {
        let next = fingerprint.index(index, offsetBy: 2)
        input.append(UInt8(fingerprint[index..<next], radix: 16) ?? 0)
        index = next
    }
    input += Data(SHA256.hash(data: Data(key.utf8)))
    input += phoneNonce + helperNonce
    let hash = Array(SHA256.hash(data: input))
    let number = (UInt32(hash[0]) << 24 | UInt32(hash[1]) << 16 | UInt32(hash[2]) << 8 | UInt32(hash[3])) % 1_000_000
    let digits = String(format: "%06u", number)
    return digits.prefix(3) + " " + digits.suffix(3)
}

/// One pairing, from the first connection to the person's answer at the computer.
@MainActor @Observable
final class Pairing {
    enum Step: Equatable {
        case connecting
        case waiting(String)        // a Linux machine or Windows PC with nobody at `fleetd --pair`: what to run there
        case opening(String, window: String?)   // a Mac not taking pairing: the item in Fleet's menu there that opens it, and
                                                // from 0.4.14 the button at the top of Fleet's window there, which opening Fleet shows
        case showing(String)        // the six digits, while the computer asks
        case added
        case refused                // Don't Allow
        case busy                   // the computer is answering another iPhone, or just said no to one
        case failed(String)
    }
    private(set) var step: Step = .connecting
    let nearby: Nearby
    @ObservationIgnored private var asking: (session: String, base: URL, pinned: URLSession)?

    init(_ nearby: Nearby) { self.nearby = nearby }

    private func request(_ base: URL, _ path: String, _ headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-Fleet")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func answer(_ session: URLSession, _ request: URLRequest) async -> (code: Int, body: [String: Any])? {
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    func run(into store: Store) async {
        step = .connecting
        let name = nearby.name
        guard let address = await address(of: nearby.endpoint), let base = URL(string: "https://\(address)") else {
            step = .failed("Fleet couldn\u{2019}t reach \(name) on this Wi‑Fi.")
            return
        }
        // The key this iPhone makes for that computer, and the number it commits to before it hears the computer's.
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let commitment = hexString(SHA256.hash(data: nonce + Data(key.utf8)))
        let learning = PinCheck(pin: nil)
        let learner = pinnedSession(learning)
        // A Linux machine or Windows PC asks in a terminal, and says what to run there while nobody is at one; a Mac
        // from 0.4.12 takes pairing only while Fleet's menu there has it open, and says so. This iPhone shows what to
        // do and tries again every 2 seconds, for 10 minutes; also when a pairing began there a moment ago (429).
        var begun: (code: Int, body: [String: Any])?
        let giveUp = Date().addingTimeInterval(600)
        while true {
            begun = await answer(learner, request(base, "pair/begin", ["X-Fleet-Name": phoneName, "X-Fleet-Commit": commitment]))
            guard let waiting = begun, [423, 429].contains(waiting.code), Date() < giveUp, !Task.isCancelled else { break }
            if waiting.code == 423 {
                step = if let open = waiting.body["open"] as? String { .opening(open, window: waiting.body["window"] as? String) }
                       else { .waiting(waiting.body["run"] as? String ?? "sudo fleetd --pair") }
            }
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
        }
        guard let begun, let fingerprint = learning.learned else {
            step = .failed("Fleet couldn\u{2019}t reach \(name) on this Wi‑Fi.")
            return
        }
        if begun.code == 409 { step = .busy; return }
        guard begun.code == 200, let session = begun.body["session"] as? String,
              let theirs = (begun.body["nonce"] as? String).flatMap(Self.bytes), theirs.count == 16 else {
            step = .failed("\(name) didn\u{2019}t answer as Fleet\u{2019}s helper does.")
            return
        }
        // From here on, only the computer whose certificate that was.
        let pinned = pinnedSession(PinCheck(pin: fingerprint))
        asking = (session, base, pinned)
        guard let finished = await answer(pinned, request(base, "pair/finish",
                                          ["X-Fleet-Session": session, "X-Fleet-Key": key, "X-Fleet-Nonce": hexString(nonce)])),
              finished.code == 200 else {
            step = .failed("\(name) stopped answering.")
            return
        }
        step = .showing(pairingDigits(fingerprint: fingerprint, key: key, phoneNonce: nonce, helperNonce: theirs))
        // The computer's question goes away after 2 minutes; asked every second until then.
        let until = Date().addingTimeInterval(130)
        while Date() < until, asking != nil, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard asking != nil, let state = await answer(pinned, request(base, "pair/state", ["X-Fleet-Session": session])) else { continue }
            switch state.body["state"] as? String {
            case "allowed":
                asking = nil
                PairedKeys.save(key, for: fingerprint)
                store.add(paired: nearby, title: state.body["host"] as? String, address: address, pin: fingerprint)
                step = .added
                return
            case "denied":
                asking = nil
                step = .refused
                return
            case "asking": continue
            default:
                asking = nil
                step = .failed("Nobody answered on \(name).")
                return
            }
        }
        if asking != nil {
            cancel()
            step = .failed("Nobody answered on \(name).")
        }
    }

    /// Takes the question off the computer's screen, when this iPhone gives up first.
    func cancel() {
        guard let asking else { return }
        self.asking = nil
        let request = request(asking.base, "pair/cancel", ["X-Fleet-Session": asking.session])
        Task { _ = try? await asking.pinned.data(for: request) }
    }

    private static func bytes(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

// MARK: - Screens

/// A found computer as a row: its picture by kind and model, its name, what it is.
struct NearbyRow: View {
    var nearby: Nearby
    /// A "Pair" button's look in place of the chevron, on the first screen, where pairing is the one thing to do.
    var pair = false
    var body: some View {
        HStack(spacing: 14) {
            Group {
                if nearby.kind == "mac" {
                    Image(systemName: symbol(nearby.model)).font(.system(size: 26, weight: .light))
                } else {
                    Image(nearby.kind == "windows" ? "Desktop" : "Server").resizable().interpolation(.high).scaledToFit()
                }
            }
            .frame(width: 44, height: 34)
            .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(nearby.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                Text(modelName(nearby.model) ?? nearby.kindName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if pair {
                Text("Pair").font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            } else {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("nearby \(nearby.name)")
    }
}

/// The computers on this Wi‑Fi not yet added, for a list's section: each opens its pairing. While Bonjour has found none,
/// what it is doing; when iOS was told No, how to say Yes.
/// The computers on this Wi‑Fi, each opening its pairing in `picked`. The screen holding the list presents the pairing,
/// with `pairingNearby`: a sheet on a section of a list goes on each of its rows, and went away with the row it was on
/// as the list changed (2026-12-29, in testWiFiPairing).
struct NearbySection: View {
    @Environment(Store.self) private var store
    @Binding var picked: Nearby?
    /// The first screen's: rows with Pair, the looking line saying so once a long look found nothing, and no link to get
    /// Fleet, which its own section offers to send.
    var first = false
    var quiet = false           // looked for a while and found nothing
    private var browser: NearbyBrowser { .shared }

    var body: some View {
        let added = Set(store.saved.compactMap { $0.pin.map { String($0.prefix(16)) } })
        let list = browser.found.filter { !added.contains($0.id) }
        Section {
            if browser.denied {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Fleet isn\u{2019}t allowed to look on this Wi‑Fi.")
                    Button("Allow in Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                }
                .padding(.vertical, 4)
            } else if list.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(browser.found.isEmpty ? quiet ? "No computer with Fleet here yet" : "Looking for computers with Fleet\u{2026}"
                         : "Every computer here is added")
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("nearby-looking")
            }
            ForEach(list) { nearby in
                // Plain, so the row keeps its own colours: a list's button tints its whole label, name and model too.
                Button { picked = nearby } label: { NearbyRow(nearby: nearby, pair: first) }
                    .buttonStyle(.plain)
            }
            if !first {
                // A computer shows up here once Fleet is on it: the way to put it there.
                Link(destination: downloadPage) {
                    Label("Get Fleet for a Mac, PC or Linux", systemImage: "arrow.up.forward.app")
                }
                .accessibilityIdentifier("get-fleet")
            }
        } header: {
            Text("On this Wi‑Fi")
        }
    }
}

extension View {
    /// Looks for computers on this Wi‑Fi while this shows, and pairs with the one put in `picked`.
    func pairingNearby(_ picked: Binding<Nearby?>, looking: Bool = true) -> some View {
        self.onAppear { if looking { NearbyBrowser.shared.start() } }
            .onDisappear { if looking { NearbyBrowser.shared.stop() } }
            .sheet(item: picked) { PairSheet(nearby: $0) }
    }
}

/// The first screen until a computer is added: Fleet's stack of computers, their lights off, and one button that looks
/// on this Wi‑Fi. The look begins at that tap, so iOS asks whether Fleet may look on the local network right after the
/// person asked it to; from then on it begins by itself. Each computer found lights one light, and pairs in a tap. A
/// computer without Fleet yet is a link away: sent to it by AirDrop, Messages or Mail. Off Wi‑Fi, it says so.
struct FirstRun: View {
    @Environment(Store.self) private var store
    @Binding var picked: Nearby?
    var addByAddress: () -> Void
    /// Whether the person has tapped Find Computers once, on this iPhone (`-nearbyAsked NO` for a UI test of the first tap).
    @State private var asked = UserDefaults.standard.bool(forKey: "nearbyAsked")
    @State private var looking = false
    @State private var quiet = false
    @State private var network = HomeNetwork()
    private var browser: NearbyBrowser { .shared }

    var body: some View {
        let added = Set(store.saved.compactMap { $0.pin.map { String($0.prefix(16)) } })
        let found = browser.found.filter { !added.contains($0.id) }.count
        let onWiFi = network.onWiFi || browser.standIn
        List {
            Section {
                VStack(spacing: 14) {
                    StackMark(lit: looking && onWiFi ? found : 0, looking: looking && onWiFi && !browser.denied)
                        .frame(width: 124)
                        .padding(.bottom, 6)
                    Text("Find your computers").font(.title2.weight(.bold))
                    Text("On this Wi\u{2011}Fi. No account.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .listRowBackground(Color.clear)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("first-run")
            }
            if !asked {
                Section {
                    Button {
                        asked = true
                        UserDefaults.standard.set(true, forKey: "nearbyAsked")
                        begin()
                    } label: {
                        Text("Find Computers").font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .accessibilityIdentifier("find-computers")
                }
            } else if !onWiFi {
                Section {
                    Label("Join your home Wi\u{2011}Fi to find your computers.", systemImage: "wifi.slash")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("nearby-off-wifi")
                }
            } else {
                NearbySection(picked: $picked, first: true, quiet: quiet)
            }
            if asked {
                // A computer shows up here once Fleet is on it: the link to put it there, sent to that computer.
                Section {
                    ShareLink(item: downloadPage, subject: Text("Fleet"), message: Text("Fleet for this computer")) {
                        Label("Send Fleet to a Computer", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("send-fleet")
                } header: {
                    Text("Not here yet?")
                }
            }
            Section {
                Button("Try Sample Computers") { withAnimation(.smooth(duration: 0.25)) { store.showSamples(true) } }
                    .accessibilityIdentifier("samples-show")
                Button("Add by Tailscale Address", action: addByAddress)
                    .accessibilityIdentifier("add-by-address")
            }
        }
        .animation(.smooth(duration: 0.25), value: asked)
        .animation(.smooth(duration: 0.25), value: found)
        .animation(.smooth(duration: 0.25), value: onWiFi)
        .onAppear {
            network.start()
            if asked { begin() }
        }
        .onDisappear {
            network.stop()
            if looking { NearbyBrowser.shared.stop() }
            looking = false
        }
        // After 15 seconds of looking with nothing found, the looking line says so.
        .task(id: looking) {
            quiet = false
            guard looking, (try? await Task.sleep(for: .seconds(15))) != nil else { return }
            quiet = true
        }
    }

    private func begin() {
        guard !looking else { return }
        looking = true
        NearbyBrowser.shared.start()
    }
}

/// Whether this iPhone is on a Wi‑Fi (or wired) network, where Bonjour can find computers: on cellular alone it cannot.
@MainActor @Observable
final class HomeNetwork {
    private(set) var onWiFi = true
    @ObservationIgnored private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            // No network at all, or cellular alone: off Wi‑Fi. Anything else may be a home network.
            let local = path.availableInterfaces.contains { $0.type == .wifi || $0.type == .wiredEthernet }
            let off = path.status != .satisfied || (!local && path.availableInterfaces.contains { $0.type == .cellular })
            MainActor.assumeIsolated { self.onWiFi = !off }
        }
        monitor.start(queue: .main)
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}

/// Fleet's logo, three computers stacked, each with a light: off until looking, a blinking amber on the next while
/// looking, green on one for each computer found.
struct StackMark: View {
    var lit: Int
    var looking: Bool
    @State private var blink = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Drawn in the logo's own box, 120 by 104, and scaled to the width given.
        GeometryReader { box in
            let scale = box.size.width / 120
            ZStack(alignment: .topLeading) {
                ForEach(0..<3, id: \.self) { index in
                    let y = (4 + Double(index) * 34) * scale
                    RoundedRectangle(cornerRadius: 8.5 * scale, style: .continuous)
                        .fill(LinearGradient(colors: [Color(white: 0.3), Color(white: 0.115)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 108 * scale, height: 27 * scale)
                        .offset(x: 6 * scale, y: y)
                    Capsule().fill(.black.opacity(0.45))
                        .frame(width: 32 * scale, height: 3 * scale)
                        .offset(x: 18 * scale, y: y + 12 * scale)
                    light(index, scale: scale)
                        .offset(x: (96 - 9) * scale, y: y + (13.5 - 9) * scale)
                }
            }
        }
        .aspectRatio(120 / 104, contentMode: .fit)
        .onAppear { blink = true }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func light(_ index: Int, scale: Double) -> some View {
        ZStack {
            if index < lit {
                Circle().fill(RadialGradient(colors: [Color(red: 0.73, green: 1, blue: 0.69), .green, .green.opacity(0)],
                                             center: .center, startRadius: 0, endRadius: 9 * scale))
                Circle().fill(Color(red: 0.43, green: 1, blue: 0.5)).frame(width: 6.8 * scale, height: 6.8 * scale)
            } else if looking && index == lit {
                Circle().fill(Color.yellow).frame(width: 6.8 * scale, height: 6.8 * scale)
                    .opacity(reduceMotion ? 1 : blink ? 1 : 0.25)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.7).repeatForever(), value: blink)
            } else {
                Circle().fill(Color(white: 0.37)).frame(width: 6.8 * scale, height: 6.8 * scale)
            }
        }
        .frame(width: 18 * scale, height: 18 * scale)
    }
}

/// Pairing with one computer: the six digits to check against its screen, then its answer.
struct PairSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var pairing: Pairing
    @State private var attempt = 0

    init(nearby: Nearby) { _pairing = State(initialValue: Pairing(nearby)) }

    var body: some View {
        let name = pairing.nearby.name
        NavigationStack {
            VStack(spacing: 18) {
                Spacer()
                Group {
                    if pairing.nearby.kind == "mac" {
                        Image(systemName: symbol(pairing.nearby.model)).font(.system(size: 64, weight: .ultraLight))
                    } else {
                        Image(pairing.nearby.kind == "windows" ? "Desktop" : "Server").resizable().scaledToFit().frame(height: 72)
                    }
                }
                .foregroundStyle(.secondary)
                switch pairing.step {
                case .connecting:
                    Text("Connecting to \(name)\u{2026}").font(.title3.weight(.semibold))
                    ProgressView()
                case .waiting(let command):
                    Text("Run this on \(name)").font(.title3.weight(.semibold))
                    Text(pairing.nearby.kind == "windows" ? "In PowerShell, run as administrator:" : "In a terminal there:")
                        .foregroundStyle(.secondary)
                    HStack(alignment: .top) {
                        Text(command).font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("pair-command")
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = command }
                            .labelStyle(.iconOnly)
                    }
                    .padding(12)
                    .background(.fill.tertiary, in: .rect(cornerRadius: 10))
                    ProgressView().padding(.top, 4)
                case .opening(let item, let window):
                    if let window {
                        // Opening Fleet there shows its window, which opens pairing by itself until a first iPhone is in.
                        Text("Open Fleet on \(name)").font(.title3.weight(.semibold))
                        Text("Then click \(window) at the top of its window.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                            .accessibilityIdentifier("pair-open")
                    } else {
                        Text("Open pairing on \(name)").font(.title3.weight(.semibold))
                        Text("Click Fleet\u{2019}s icon in the menu bar there, then iPhones \u{203A} \(item)")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                            .accessibilityIdentifier("pair-open")
                    }
                    ProgressView().padding(.top, 4)
                case .showing(let digits):
                    Text("Check \(name)").font(.title3.weight(.semibold))
                    Text(digits)
                        .font(.system(size: 56, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .tracking(2)
                        .accessibilityLabel(digits.replacingOccurrences(of: " ", with: ""))
                        .accessibilityIdentifier("pair-digits")
                    Text("Click Allow on \(name) if it shows the same number.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    ProgressView().padding(.top, 4)
                case .added:
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(.green)
                    Text("\(name) is added").font(.title3.weight(.semibold)).accessibilityIdentifier("pair-added")
                case .refused:
                    Text("\(name) didn\u{2019}t allow this iPhone").font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                    Button("Try Again") { attempt += 1 }.buttonStyle(.bordered)
                case .busy:
                    Text("\(name) is busy").font(.title3.weight(.semibold))
                    Button("Try Again") { attempt += 1 }.buttonStyle(.bordered)
                case .failed(let why):
                    Text(why).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                    Button("Try Again") { attempt += 1 }.buttonStyle(.bordered)
                }
                Spacer()
                Spacer()
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if pairing.step != .added { Button("Cancel") { pairing.cancel(); dismiss() } }
                }
            }
        }
        .interactiveDismissDisabled(pairing.step != .added)
        .task(id: attempt) {
            await pairing.run(into: store)
            if pairing.step == .added {
                try? await Task.sleep(for: .seconds(1.2))
                dismiss()
            }
        }
        .onDisappear { pairing.cancel() }
    }
}
