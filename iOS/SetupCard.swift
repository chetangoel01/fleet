// What is left to set up on a computer just paired on this Wi‑Fi, as a card on the overview: reaching it away from home,
// Terminal and Files, and on a Mac its Screen. Each row ticks by itself once the computer's answers or a knock on its ports
// say it is done; what only the person at the computer can do, its helper brings up on its screen (`/open/sharing`,
// `/open/tailscale`, from 0.4.14). The card goes once every row is done, or when hidden from its menu.

import SwiftUI

/// Where Tailscale is got for a computer whose helper cannot open it there: a Linux machine, a Windows PC, an older Mac.
let tailscaleDownload = URL(string: "https://tailscale.com/download")!

/// Whether a computer answers across Tailscale: asked at its Tailscale address, the way it would be asked away from home,
/// across Fleet's own Tailscale when that is on and else this iPhone's own way (the Tailscale app's VPN).
func reachesAway(_ saved: Saved) async -> Bool {
    guard saved.tailscale != nil, let way = saved.ways.first(where: { !$0.home }) else { return false }
    if case .status = await fetch(saved.machine(way)) { return true }
    return false
}

struct SetupCard: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var route = RemoteRoute()
    @State private var away = false
    @State private var setUp: RemoteHost?           // the Set Up sheet for Terminal and Files, or Screen
    @State private var signedIn = false             // a login is kept for it
    @State private var finished = false
    private var tailnet: Tailnet { .shared }

    private var awayDone: Bool { mac.saved.away == true }
    private var remoteDone: Bool { signedIn && route.reach.answers }
    private var screenDone: Bool { route.reach == .answers(screen: true) }
    private var offersRemote: Bool { !mac.isWindows }
    private var allDone: Bool { awayDone && (!offersRemote || remoteDone) && (!mac.isMac || screenDone) }

    var body: some View {
        let host = mac.remote(key: store.key)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: finished ? "checkmark" : "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(finished ? Color.green : Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                Text(finished ? "\(mac.machine.name) is set up" : "Finish setting up \(mac.machine.name)")
                    .font(.headline)
                    .contentTransition(.opacity)
                Spacer(minLength: 0)
                Menu {
                    Button("Hide", systemImage: "eye.slash") { withAnimation(.smooth(duration: 0.25)) { store.change(mac.id) { $0.setup = nil } } }
                } label: {
                    Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 34, height: 34).contentShape(Rectangle())
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("setup-more")
            }
            .padding(.bottom, 8)
            SetupLine(symbol: "point.3.filled.connected.trianglepath.dotted", title: "Away from home",
                      detail: awayDone ? "Over Tailscale" : "Over Tailscale, free", done: awayDone, action: "Set Up") { away = true }
                .accessibilityIdentifier("setup-away")
            if offersRemote {
                Divider().padding(.leading, 46)
                SetupLine(symbol: "apple.terminal", title: "Terminal & Files", detail: remoteDetail, done: remoteDone, action: "Turn On") { setUp = host }
                    .accessibilityIdentifier("setup-remote")
            }
            if mac.isMac {
                Divider().padding(.leading, 46)
                SetupLine(symbol: "display", title: "Screen", detail: screenDone ? "Screen Sharing on" : "See and use its screen",
                          done: screenDone, action: "Turn On") { setUp = host }
                    .accessibilityIdentifier("setup-screen")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: cardRadius, style: .continuous).strokeBorder(Color.accentColor.opacity(0.3)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("setup \(mac.machine.name)")
        .animation(.smooth(duration: 0.25), value: awayDone)
        .animation(.smooth(duration: 0.25), value: route.reach)
        .animation(.smooth(duration: 0.25), value: signedIn)
        // Remote Login and Screen Sharing, looked at on arrival and every 20 seconds: either can be turned on at the computer.
        .task(id: "\(host.address) \(setUp == nil)") {
            while !Task.isCancelled {
                signedIn = Logins.load(host.address) != nil
                await route.check(host)
                try? await Task.sleep(for: .seconds(20))
            }
        }
        // Across Tailscale, once the computer is on it, asked again when Fleet's own Tailscale comes on.
        .task(id: "\(mac.saved.tailscale ?? "") \(tailnet.isRunning) \(away)") {
            guard !awayDone, !away, mac.saved.tailscale != nil else { return }
            if await reachesAway(mac.saved) { store.change(mac.id) { $0.away = true } }
        }
        // Done: it says so for a moment, then goes.
        .task(id: allDone && setUp == nil && !away) {
            guard allDone, setUp == nil, !away else { return }
            withAnimation { finished = true }
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            withAnimation(.smooth(duration: 0.25)) { store.change(mac.id) { $0.setup = nil } }
        }
        .sheet(isPresented: $away) { AwaySheet(name: mac.id) }
        .sheet(item: $setUp, onDismiss: { signedIn = Logins.load(host.address) != nil }) { host in
            if let door = host.door {
                SetUp(host: host, door: door, reach: route.reach) {}
            } else {
                SignIn(host: host) {}
            }
        }
    }

    private var remoteDetail: String {
        if remoteDone { return "Signed in as \(Logins.load(host.address)?.user ?? "")" }
        if route.reach == .off { return mac.isMac ? "Remote Login is off" : "SSH is off" }
        return "Its files and a terminal, here"
    }

    private var host: RemoteHost { mac.remote(key: store.key) }
}

extension RemoteHost: Identifiable {
    var id: String { address }
}

/// One thing to set up: its symbol, what it is and its state, then a button, or a green check once done.
private struct SetupLine: View {
    var symbol: String
    var title: String
    var detail: String
    var done: Bool
    var action: String
    var act: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium)).foregroundStyle(.tint).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if done {
                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel("Done")
            } else {
                Button(action: act) { Text(action).font(.subheadline.weight(.semibold)) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityIdentifier("\(title) \(action)")
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }
}

/// Reaching a computer away from home: this iPhone on Tailscale (Fleet's own, or the Tailscale app), the computer on it
/// too, then one look across Tailscale to see that it answers there. The computer's half, on a Mac whose helper opens
/// it (0.4.14 on), is brought up on its screen; elsewhere the link to get Tailscale for it.
struct AwaySheet: View {
    var name: String
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var opened = false           // Tailscale brought up on the computer
    @State private var openFailed = false
    @State private var checking = false
    @State private var missed = false           // both on Tailscale, and it did not answer there
    private var tailnet: Tailnet { .shared }

    var body: some View {
        let mac = store.macs.first { $0.id == name }
        let saved = mac?.saved
        let computerOn = saved?.tailscale != nil
        let reached = saved?.away == true
        let phoneOn = tailnet.isRunning || reached
        let opens = mac?.status?.opens?.contains("tailscale") == true
        NavigationStack {
            List {
                Section {
                    SetUpRow(state: phoneOn ? .done : tailnet.signing ? .waiting : .missing, title: "Tailscale",
                            detail: phoneOn ? (tailnet.isRunning ? "Fleet is signed in" : "On") : "Fleet signs in by itself, free")
                        .accessibilityIdentifier("away-phone")
                    if !phoneOn {
                        Button { Task { await tailnet.signIn() } } label: {
                            Text("Sign In to Tailscale").frame(maxWidth: .infinity)
                        }
                        .disabled(tailnet.signing)
                        .accessibilityIdentifier("away-sign-in")
                    }
                    if case .failed(let reason) = tailnet.state, !phoneOn {
                        Text(reason).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("This iPhone")
                }
                Section {
                    SetUpRow(state: computerOn ? .done : opened ? .waiting : .missing, title: "Tailscale",
                            detail: computerOn ? "On" : opened ? "Sign in there with the same account" : "Not on Tailscale yet")
                        .accessibilityIdentifier("away-computer")
                    if !computerOn, let mac {
                        if opens {
                            Button(opened ? "Open Again on \(name)" : "Open on \(name)") { open(mac) }
                                .frame(maxWidth: .infinity)
                                .accessibilityIdentifier("away-open")
                            if openFailed { Text("\(name) didn\u{2019}t take it. Is it awake?").font(.footnote).foregroundStyle(.red) }
                        } else {
                            Link(destination: tailscaleDownload) {
                                Label("Get Tailscale for \(name)", systemImage: "arrow.up.forward.app")
                            }
                            ShareLink(item: tailscaleDownload) { Label("Send the Link to \(name)", systemImage: "square.and.arrow.up") }
                        }
                    }
                } header: {
                    Text(name)
                }
                if computerOn {
                    Section {
                        SetUpRow(state: reached ? .done : checking || !missed ? .waiting : .missing, title: "Reached over Tailscale",
                                detail: reached ? "Works away from home" : !missed ? "Checking\u{2026}"
                                    : tailnet.isRunning ? "Not answering there: the same Tailscale account on both?"
                                    : "Sign this iPhone in to Tailscale first")
                            .accessibilityIdentifier("away-reached")
                    }
                }
            }
            .navigationTitle("Away from Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(reached ? .semibold : .regular)
                        .accessibilityIdentifier("away-done")
                }
            }
            .animation(.smooth(duration: 0.25), value: phoneOn)
            .animation(.smooth(duration: 0.25), value: computerOn)
            .animation(.smooth(duration: 0.25), value: reached)
            // While the computer is not on Tailscale yet, it is asked again every 3 seconds, so its row ticks as it joins.
            .task(id: computerOn) {
                while !computerOn, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    await store.refresh(named: name)
                }
            }
            // Once the computer is on, a look across Tailscale, and again every 5 seconds until it answers there: this
            // iPhone may be on through Fleet's own Tailscale or through the Tailscale app, which Fleet cannot see.
            .task(id: "\(computerOn) \(tailnet.isRunning)") {
                guard computerOn else { return }
                while store.saved.first(where: { $0.name == name })?.away != true, !Task.isCancelled {
                    guard let saved = store.saved.first(where: { $0.name == name }) else { return }
                    checking = true
                    let answered = await reachesAway(saved)
                    checking = false
                    if answered {
                        store.change(name) { $0.away = true }
                        return
                    }
                    missed = true
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }

    private func open(_ mac: Mac) {
        Task {
            let did = await command(mac.machine, "open/tailscale", key: store.key)
            opened = opened || did
            openFailed = !did
        }
    }
}
