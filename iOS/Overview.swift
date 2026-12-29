// The first screen: what needs attention, a card per Mac with Keep Awake on it, then the downloads.

import SwiftUI

struct Overview: View {
    @Environment(Store.self) private var store
    private var tailnet: Tailnet { .shared }
    @State private var editing = false
    @State private var picked: Nearby?          // the computer on this Wi‑Fi being paired with, from the first screen
    @State private var refreshed = 0
    @Namespace private var cards

    var body: some View {
        NavigationStack {
            Group {
                if store.saved.isEmpty {
                    // The computers on this Wi‑Fi to pair with; one on the tailnet is added in the sheet.
                    FirstRun(picked: $picked) { editing = true }
                } else {
                    content
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Fleet")
            .navigationSubtitle(subtitle)
            .toolbar {
                if !store.saved.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Macs", systemImage: "list.bullet") { editing = true }
                    }
                }
            }
            // A card opens into its page, and closes back into it: the system's zoom, which a drag can interrupt.
            .navigationDestination(for: String.self) { name in
                Group { if name == PiPage.id { PiPage() } else { MacPage(name: name) } }
                    .navigationTransition(.zoom(sourceID: name, in: cards))
            }
            .sheet(isPresented: $editing) { MacsEditor() }
        }
        // Here, not on the first screen, so the pairing stays to say the computer is added as the cards take its place;
        // and on the stack, apart from the Macs sheet on the view inside it.
        .pairingNearby($picked, looking: false)
    }

    /// The whole fleet in a few words, and when it last answered: "All well · 6:40 PM" or "Needs a look · 6:40 PM".
    /// The cards and the panel say which and how many. Until a Mac answers since the app opened, the time alone,
    /// from the last answer kept and with its day when that was not today; with no answer ever, a blank. The bar
    /// always has a subtitle, so the title stays where it is: one that arrives late moves the title, and cuts its top.
    /// While nothing answers at all, "Out of reach" with that time: "All well" would say the opposite of the banner.
    private var subtitle: String {
        guard let at = store.answeredAt ?? store.saved.compactMap(\.seen).max() else { return " " }
        let time = at.formatted(date: Calendar.current.isDateInToday(at) ? .omitted : .abbreviated, time: .shortened)
        if store.cutOff { return "Out of reach · \(time)" }
        guard store.answeredAt != nil else { return time }
        // A Pi that stopped answering counts, as an always-on Mac does: it was left out until 2026-12-23.
        let look = store.macs.contains { !$0.found.isEmpty || $0.level == .bad || $0.level == .warn }
            || store.pi.map { !store.piAnswering || $0.underVoltageNow == true || !piProblems($0, store.piDrive, push: store.piPush).isEmpty } == true
        return "\(look ? "Needs a look" : "All well") · \(time)"
    }

    private var content: some View {
        let macs = store.macs
        // Each problem is said once, where its subject is: a Mac's own on its card, the rest (stopped
        // containers) here, each leading to its Mac. The store's full list is still what counts. Each row is
        // keyed by its Mac and what it says: keyed by place, the rows under one that cleared took its place
        // with their words changing in it.
        let alerts = keyed(macs.flatMap { mac in
            mac.found.filter { $0.subject != mac.machine.name }.map { (mac: mac.id, name: mac.machine.name, problem: $0) }
        }) { "\($0.mac) \($0.problem.subject) \($0.problem.detail)" }
        // Fleet's own Tailscale asks for a sign-in only where it would help: while nothing answers, or once Tailscale has
        // signed it out. Its card then stands in for the out-of-reach one; Not Now puts it off until tomorrow.
        let signedOut = if case .signedOut = tailnet.state { true } else { false }
        let ask = (tailnet.asks || tailnet.signing) && (store.cutOff || signedOut)
        return ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if ask {
                    TailnetAsk().transition(.opacity)
                } else if store.cutOff {
                    OutOfReach().transition(.opacity)
                }
                // `-hideSamplesNote YES` leaves the card out, for the site's screenshots of the samples.
                if store.showingSamples, !UserDefaults.standard.bool(forKey: "hideSamplesNote") {
                    SamplesNote().transition(.opacity)
                }
                if tailnet.joinedAt != nil, case .running(let name, _) = tailnet.state {
                    TailnetJoined(name: name, answering: macs.filter { $0.status != nil }.count).transition(.opacity)
                }
                if !alerts.isEmpty {
                    Panel(inset: 56) {
                        ForEach(alerts) { entry in
                            let alert = entry.item
                            HStack(spacing: 0) {
                                NavigationLink(value: alert.mac) {
                                    Line(title: alert.problem.subject, value: alert.problem.whole, level: alert.problem.level,
                                         note: macs.count > 1 ? alert.name : nil, service: alert.problem.subject)
                                }
                                .buttonStyle(RowPress())
                                // A stopped container starts here, in one tap.
                                if let mac = macs.first(where: { $0.id == alert.mac }),
                                   let item = mac.status?.containers.items?.first(where: { $0.name == alert.problem.subject }) {
                                    ContainerButton(item: item, mac: mac)
                                }
                            }
                        }
                    }
                    .transition(.opacity)
                }
                VStack(spacing: 12) {
                    ForEach(macs) { mac in
                        NavigationLink(value: mac.id) {
                            Card(mac: mac).matchedTransitionSource(id: mac.id, in: cards)
                        }
                        .buttonStyle(Pressable(scale: 0.98))
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
                        .contextMenu {
                            if mac.saved.sample == nil { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = mac.id } }
                        }
                        .accessibilityIdentifier(mac.machine.name)
                        // Beside the card's link, not in it, so a tap on a button does not open the page.
                        .overlay(alignment: .topTrailing) { HStack(spacing: -10) { WakeButton(mac: mac); PowerButton(mac: mac); AwakeButton(mac: mac) } }
                    }
                    if let pi = store.pi {
                        NavigationLink(value: PiPage.id) { PiCard().matchedTransitionSource(id: PiPage.id, in: cards) }
                            .buttonStyle(Pressable(scale: 0.98))
                            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
                            .contextMenu {
                                if let address = pi.tailscaleIp {
                                    Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = address }
                                }
                            }
                            .accessibilityIdentifier("Raspberry Pi")
                            .transition(.opacity)
                    } else if store.piUnheard {
                        PiPlaceholder().transition(.opacity)
                    }
                }
                .animation(.smooth(duration: 0.25), value: macs.map(\.id))
                .animation(.smooth(duration: 0.25), value: store.pi == nil)
                Downloads(macs: macs)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            // The cards move down for a warning that arrives, in place of a jump.
            .animation(.smooth(duration: 0.25), value: alerts.count)
            .animation(.smooth(duration: 0.25), value: store.cutOff)
            .animation(.smooth(duration: 0.25), value: ask)
            .animation(.smooth(duration: 0.25), value: tailnet.joinedAt)
        }
        // Just signed in: every Mac is asked again across the new connection, and the green line goes a few seconds later.
        .task(id: "\(tailnet.joinedAt?.timeIntervalSince1970 ?? 0) \(tailnet.isRunning)") {
            guard tailnet.joinedAt != nil, tailnet.isRunning else { return }
            await store.refresh()
            guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            tailnet.joinedAt = nil
        }
        // A pull ends with a tap once every Mac has answered or given up.
        .refreshable { await store.refresh(); refreshed += 1 }
        .sensoryFeedback(.success, trigger: refreshed)
    }
}

/// Across the top of the first screen while nothing answers this iPhone at all, the Pi included: most likely its own way to
/// the tailnet, so the cards under it say out of reach and are not counted as down. The Mac app says the same in a banner
/// when its own Tailscale is off; iOS does not let an app read another's VPN, so this one goes by nothing answering.
private struct OutOfReach: View {
    @Environment(Store.self) private var store

    var body: some View {
        let asking = !store.pending.isEmpty
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "network.slash").font(.title2).foregroundStyle(.red).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(store.saved.contains { $0.watcher == true } ? "Can’t reach your Macs or the Pi" : "Can’t reach your Macs").font(.headline)
                Text(hint + " Until something answers, they show as out of reach, not as down.")
                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { Task { await store.refresh() } } label: {
                    // The words keep the button's width while it asks, so it does not shrink to the spinner.
                    Text("Try Again").opacity(asking ? 0 : 1).overlay { if asking { ProgressView() } }
                }
                .buttonStyle(.bordered)
                .disabled(asking)
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    /// Where the trouble likelier is, by the way Fleet goes to the tailnet.
    private var hint: String {
        switch Tailnet.shared.state {
        case .running: "Fleet is on your tailnet, so is this iPhone online?"
        case .starting: "Fleet's Tailscale connection is still coming up."
        default: "Is Tailscale on on this iPhone?"
        }
    }
}

/// At the top while the list is the sample computers: they are made up, and the way to one's own.
private struct SamplesNote: View {
    @Environment(Store.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "eye")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sample computers").font(.headline)
                    Text("Made up, to look around with. What you do here reaches no real computer, and they go once you add one of your own.")
                        .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button { withAnimation(.smooth(duration: 0.25)) { store.showSamples(false) } } label: {
                Text("Set Up Your Own").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("samples-leave")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: cardRadius, style: .continuous).strokeBorder(Color.accentColor.opacity(0.3)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("samples-note")
    }
}

/// Design A's one card, at the top while nothing answers and Fleet is not signed in to its own Tailscale, or once
/// Tailscale has signed it out: Sign In opens Tailscale's page in iOS's sign-in sheet, which closes by itself.
private struct TailnetAsk: View {
    private var tailnet: Tailnet { .shared }

    var body: some View {
        let again = if case .signedOut = tailnet.state { true } else { false }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(again ? "Tailscale signed Fleet out" : "Reach your Macs from anywhere").font(.headline)
                    Text(again ? "Tailscale ends a device's sign-in after 180 days, unless key expiry is off for it. Until Fleet signs in again, it goes through the Tailscale app on this iPhone."
                               : "Fleet can join your Tailscale by itself, so your Macs answer even when the Tailscale app on this iPhone is off.")
                        .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if case .failed(let reason) = tailnet.state {
                        Text(reason).font(.footnote).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("tailnet-failed")
                    }
                }
            }
            HStack(spacing: 10) {
                Button { withAnimation(.smooth(duration: 0.25)) { tailnet.notNow() } } label: {
                    Text("Not Now").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(tailnet.signing)
                .accessibilityIdentifier("tailnet-not-now")
                Button { Task { await tailnet.signIn() } } label: {
                    // The words keep the button's width while it signs in, so it does not shrink to the spinner.
                    Text(again ? "Sign In Again" : "Sign In to Tailscale").lineLimit(1).minimumScaleFactor(0.8)
                        .opacity(tailnet.signing ? 0 : 1)
                        .overlay { if tailnet.signing { ProgressView() } }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(tailnet.signing)
                .accessibilityIdentifier("tailnet-sign-in")
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: cardRadius, style: .continuous).strokeBorder(Color.accentColor.opacity(0.3)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tailnet-ask")
    }
}

/// For a few seconds after a sign-in: Fleet is on the tailnet, and how many Macs have answered across it so far.
private struct TailnetJoined: View {
    var name: String
    var answering: Int

    var body: some View {
        let green = Color(UIColor { $0.userInterfaceStyle == .dark ? .systemGreen : UIColor(red: 0.12, green: 0.54, blue: 0.23, alpha: 1) })
        HStack(spacing: 8) {
            Circle().fill(Color.green).frame(width: 8, height: 8)
            Text("On Tailscale as \(name)" + (answering == 0 ? "" : " · \(answering) \(answering == 1 ? "Mac answers" : "Macs answer")"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(green)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tailnet-joined")
    }
}

/// What tells one Mac's state at a glance, in one card so the fleet fits a screen: its picture, then its name
/// and power over CPU, memory and the free space on the drive closest to full, and under them what it is doing.
/// One that does not answer keeps its picture, greyed, with its name and why.
struct Card: View {
    var mac: Mac

    var body: some View {
        let waiting = mac.status == nil && mac.failure == nil
        let off = mac.status == nil && !waiting
        VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 14) {
            Picture(mac: mac, width: 124, off: off)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(mac.machine.name)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(off ? .secondary : .primary)
                            .lineLimit(1)
                        Asking(asking: mac.pending)
                    }
                    .padding(.trailing, 62)     // the two buttons' place
                    if mac.status != nil, let changing = mac.changing {
                        // Between the command and the Mac going away, apps are asked to quit.
                        Label { Text(changing) } icon: { ProgressView().controlSize(.mini) }
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if let status = mac.status, let app = status.restartStoppedBy {
                        // macOS waits for someone at the Mac to answer, whoever asked for the restart.
                        Text("Restart stopped by \(app)").font(.footnote).foregroundStyle(.orange)
                    } else if mac.status != nil, mac.saved.change?.stopped == true {
                        Text("Restart stopped on \(mac.noun)").font(.footnote).foregroundStyle(.orange)
                    } else if let status = mac.status {
                        // A Linux machine with no battery says what it runs in the battery's place.
                        if status.isMac || !summary(status).isEmpty { PowerCaption(status: status) } else { SystemCaption(status: status) }
                    }
                    if let status = mac.status {
                        // Not the drive under Free, whose figure is already orange with its share: it was said twice,
                        // "Macintosh HD 14 GB free" over "14 GB Free" (2026-12-23).
                        let shown = tightest(status).map { Problem.Kind.disk($0.name) }
                        ForEach(keyed(mac.found.filter { $0.subject == mac.machine.name && $0.kind != shown }) { $0.whole }) { ProblemLabel(problem: $0.item) }
                    } else if waiting {
                        // Holds the power line's place until the first answer.
                        Label("100% · 00 W", systemImage: "battery.100percent")
                            .labelStyle(.titleAndIcon)
                            .font(.footnote)
                            .redacted(reason: .placeholder)
                    } else {
                        if mac.changing != nil {
                            Label { Text(mac.absence) } icon: { ProgressView().controlSize(.mini) }
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Text(mac.absence).font(.footnote).foregroundStyle(mac.level == .bad ? Color.red : .secondary).lineLimit(2)
                        }
                    }
                }
                if let status = mac.status {
                    let heat = status.thermal.cpuC.flatMap { $0 >= 90 ? $0 : nil }
                    HStack(alignment: .top, spacing: 0) {
                        if let cpu = status.cpu?.usagePct {
                            Reading(value: "\(cpu)%", title: heat.map { "CPU \(Int($0.rounded()))°" } ?? "CPU", hot: heat != nil)
                        }
                        if let used = status.memory.usedPct {
                            Reading(value: "\(Int(used.rounded()))%", title: "Memory", hot: (status.memory.freePct ?? 100) < 10)
                        }
                        if let disk = tightest(status) {
                            let low = status.lowDisks.contains { $0.name == disk.name }
                            Reading(value: freeSpace(disk.freeGb), title: low ? "\(disk.freeShare) free" : "Free", hot: low)
                        }
                    }
                    .transition(.opacity)
                } else if waiting {
                    // Holds the card's shape until the first answer.
                    HStack(spacing: 0) {
                        Reading(value: "00%", title: "CPU")
                        Reading(value: "00%", title: "Memory")
                        Reading(value: "000 GB", title: "Free")
                    }
                    .redacted(reason: .placeholder)
                    .transition(.opacity)
                }
            }
        }
        if let status = mac.status {
            Doing(status: status).transition(.opacity)
        }
        }
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .animation(.easeOut(duration: 0.25), value: mac.status == nil)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
        .contentShape(Rectangle())
        .foregroundStyle(.primary)
    }
}

/// One figure on a card with what it is under it. A hot one is orange, title and all, so the colour comes
/// with its reason.
struct Reading: View {
    var value: String
    var title: String
    var hot = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            reading(value, unit: .subheadline, hot: hot).font(.body.weight(.semibold)).monospacedDigit()
                .contentTransition(reduceMotion ? .opacity : .numericText())
            Text(title).font(.caption).foregroundStyle(hot ? Color.orange : .secondary)
        }
        .lineLimit(1)
        .foregroundStyle(hot ? Color.orange : .primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

/// What a Mac is doing, under its readings: the network's speed and the busiest app, what keeps it awake or
/// when it sleeps, and its downloads while there are any.
private struct Doing: View {
    var status: Status

    var body: some View {
        let awake = holders(status)
        let downloads = status.downloads?.items ?? []
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.bottom, 4)
            if let network = status.network, let down = network.downBps, let up = network.upBps {
                Fact(symbol: network.kind == "Wi-Fi" ? "wifi" : "network", text: "↓ \(rate(down))  ↑ \(rate(up))", label: "Network")
            }
            if let top = status.busiest.cpu {
                // As a share of the whole Mac, as in the Mac app, not of one core (265% read oddly beside a CPU at most 100%).
                let cores = status.cpu?.coresPct?.count ?? 0
                Fact(symbol: "cpu", text: "\(processName(top.name)) · \(Int((cores > 0 ? top.pct / Double(cores) : top.pct).rounded()))% CPU", label: "Busiest")
            }
            if !awake.isEmpty {
                Fact(symbol: "cup.and.saucer", text: "Kept awake by \(holdersShort(awake))")
            } else if let minutes = status.awake.sleepAfterMin {
                Fact(symbol: "moon.zzz", text: minutes == 0 ? "Never sleeps when idle" : "Sleeps after \(minutes) min idle")
            }
            if !downloads.isEmpty {
                let speed = status.downloads?.paused == true ? "paused" : rate(downloads.reduce(0) { $0 + $1.bytesPerS })
                Fact(symbol: "arrow.down.circle", text: "\(downloads.count) \(downloads.count == 1 ? "download" : "downloads") · \(speed)")
            }
            // A Linux machine's updates while any wait, and what it does for the tailnet (the VPS: exit node and relay).
            if let updates = status.updates, updates.state == "ok", let count = updates.count, count > 0 || updates.rebootRequired == true {
                let waiting = count == 0 ? nil : count == 1 ? "1 update waiting" : "\(count) updates waiting"
                Fact(symbol: "shippingbox", text: [waiting, updates.rebootRequired == true ? "restart needed" : nil].compactMap { $0 }.joined(separator: " · "),
                     label: "Updates")
            }
            if let offers = status.tailnet?.offers, !offers.isEmpty {
                Fact(symbol: "point.3.connected.trianglepath.dotted", text: tailnetRole(offers), label: "Tailscale")
            }
            // A helper that can update itself to this app's version, which its page does at a tap.
            if let update = helperUpdate(status), let build = status.build {
                Fact(symbol: "arrow.triangle.2.circlepath", text: "Helper \(build) · update to \(update)", label: "Fleet's helper")
            }
        }
        .padding(.leading, 4)
    }
}

/// One line of what a Mac is doing: a glyph for what it is about, then the words.
struct Fact: View {
    var symbol: String
    var text: String
    var label: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small).frame(width: 18)
            Text(text).lineLimit(1).truncationMode(.tail)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.map { "\($0), \(text)" } ?? text)
    }
}

/// Keep Awake in one tap, on a Mac's card: a cup, filled and tinted while Fleet holds the Mac. A tap holds it
/// until told otherwise, or lets it go; it turns at once and turns back if the helper refuses. The timed hold
/// is in the page's menu. Only a helper from 0.2.0 on can be told to keep its Mac awake.
struct AwakeButton: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var wanted: Bool?
    @State private var outcome: Bool?

    var body: some View {
        if let kept = mac.status?.awake.fleet {
            let on = wanted ?? kept.on
            Button {
                outcome = nil
                withAnimation(.smooth(duration: 0.25)) { wanted = !on }
                Task {
                    outcome = await store.hold(mac, minutes: on ? nil : 0)
                    withAnimation(.smooth(duration: 0.25)) { wanted = nil }
                }
            } label: {
                Image(systemName: on ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(Pressable(scale: 0.88))
            .disabled(wanted != nil)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel(on ? "Kept awake" : "Keep awake")
            .accessibilityIdentifier("awake \(mac.machine.name)")
        }
    }
}

/// Sleep and Restart, on a Mac's card: one tap asks, and the answer says what Sleep costs, since the phone
/// cannot undo it. Only a helper from 0.3.4 on takes Sleep, and from 0.3.5 Restart.
struct PowerButton: View {
    var mac: Mac
    @Environment(Store.self) private var store
    @State private var asking = false
    @State private var busy = false
    @State private var outcome: Bool?

    private func run(_ work: @escaping () async -> Bool) {
        busy = true
        outcome = nil
        Task {
            outcome = await work()
            busy = false
        }
    }

    var body: some View {
        // Sleep unless the Mac is set never to sleep, which refuses it; Restart and Lock from a helper that can,
        // and Lock while the screen is not locked already.
        // A Linux machine's helper says what it takes: Restart, where it can, and no Sleep or Lock.
        let isMac = mac.status?.isMac != false
        let sleeps = isMac && mac.status?.awake.sleepDisabled != true
        // Restart can be turned off on the computer itself: a Mac says so, and another system's helper stops offering it.
        let restarts = isMac ? mac.status?.helper(atLeast: "0.3.5") == true && mac.status?.restartOff != true : mac.status?.offers("restart") == true
        let locks = isMac && mac.status?.helper(atLeast: "0.3.7") == true && mac.status?.locked != true
        let choices = [locks ? "Lock Screen" : nil, sleeps ? "Sleep" : nil, restarts ? "Restart" : nil].compactMap { $0 }
        if store.commands(mac), !choices.isEmpty {
            Button { asking = true } label: {
                ZStack {
                    if busy { ProgressView() } else { Image(systemName: "power").foregroundStyle(.secondary) }
                }
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(Pressable(scale: 0.88))
            .disabled(busy)
            .confirmationDialog(choices.count > 1 ? mac.machine.name : "\(choices[0]) \(mac.machine.name)?", isPresented: $asking, titleVisibility: .visible) {
                if locks { Button("Lock Screen") { run { await store.lock(mac) } } }
                if sleeps { Button("Sleep") { run { await store.power(mac, restart: false) } } }
                // The Apple menu's Restart, which an app with unsaved changes can stop.
                if restarts { Button("Restart") { run { await store.power(mac, restart: true) } } }
            } message: {
                if sleeps { Text("Asleep, it stops answering until it is woken, which this iPhone cannot do.") }
                if !isMac { Text("It stops answering while it starts again, usually for a minute or two.") }
            }
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel(choices.joined(separator: ", "))
            .accessibilityIdentifier("power \(mac.machine.name)")
        }
    }
}

/// Wakes a Mac that is not answering, where another Mac can send it the wake packet. On a card it is the power
/// glyph, tinted, in the place the power button takes on a Mac that answers; on the Mac's page (`titled`) a button
/// that says Wake. It spins until the Mac answers or a minute is up.
struct WakeButton: View {
    var mac: Mac
    var titled = false
    @Environment(Store.self) private var store
    @State private var busy = false
    @State private var outcome: Bool?

    var body: some View {
        if mac.failure != nil && store.waker(of: mac) != nil || busy {
            let button = Button {
                busy = true
                outcome = nil
                Task {
                    outcome = await store.wake(mac)
                    busy = false
                }
            } label: {
                if titled {
                    // The word keeps the button's width while it waits, so it does not shrink to the spinner.
                    Text("Wake").opacity(busy ? 0 : 1).overlay { if busy { ProgressView() } }
                } else {
                    ZStack {
                        if busy { ProgressView() } else { Image(systemName: "power").foregroundStyle(.tint) }
                    }
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
                }
            }
            .disabled(busy)
            .sensoryFeedback(trigger: outcome) { _, worked in worked.map { $0 ? .success : .error } }
            .accessibilityLabel("Wake")
            .accessibilityIdentifier("wake \(mac.machine.name)")
            if titled { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(Pressable(scale: 0.88)) }
        }
    }
}

/// Battery and power under a Mac's name, with a glyph that says which number is the battery.
struct PowerCaption: View {
    var status: Status

    var body: some View {
        let text = summary(status)
        if !text.isEmpty {
            Label {
                Text(text)
            } icon: {
                // A battery running down is orange.
                Image(systemName: powerSymbol(status.power)).foregroundStyle(lowBattery(status) ? Color.orange : .secondary)
            }
            .labelStyle(.titleAndIcon)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }
}

/// What a Linux machine runs, where a Mac's card has its battery: "Ubuntu 24.04.1", a symbol of a server before it.
struct SystemCaption: View {
    var status: Status

    var body: some View {
        if let os = status.hardware?.os {
            Label(shortSystem(os), systemImage: status.system == "windows" ? "pc" : "server.rack")
                .labelStyle(.titleAndIcon)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

/// A distribution's name short enough for a card: "Ubuntu 24.04.1 LTS" as "Ubuntu 24.04.1", "Debian GNU/Linux 12
/// (bookworm)" as "Debian 12".
func shortSystem(_ name: String) -> String {
    var short = name.replacing(/\s\(.*\)$/, with: "").replacing(" GNU/Linux", with: "")
    if short.hasSuffix(" LTS") { short.removeLast(4) }
    return short
}

/// What a machine does for the rest of the tailnet, in words: "Exit node and relay for the tailnet".
func tailnetRole(_ offers: [String]) -> String {
    let words = offers.count > 1 ? offers.dropLast().joined(separator: ", ") + " and " + offers.last! : offers.first ?? ""
    return words.prefix(1).uppercased() + words.dropFirst() + " for the tailnet"
}

/// A running container that opens in a browser, or `nil`: 6881 is the torrent port, which no browser can open, and a sample
/// computer's containers are nowhere.
func link(_ item: Status.Container, on mac: Mac) -> URL? {
    guard item.state == "running", mac.saved.sample == nil, let port = item.ports?.first(where: { $0 != 6881 }) else { return nil }
    return URL(string: "http://\(mac.id):\(port)")
}
