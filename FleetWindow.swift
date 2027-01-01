// Fleet's window: the answers the menu shows, with room for every reading and a page per Mac.
//
// The helpers are asked when the window opens, when it comes to the front and on Refresh, besides
// the menu's 30-minute re-check and the asks after an action, and the title bar says when the
// answers on screen landed.

import Charts
import SwiftUI
import UniformTypeIdentifiers

enum Page: Hashable {
    case overview, machine(String), pi, services, scheduled

    /// The names `--window` takes: overview, pi, services, scheduled, or a Mac's name.
    init?(named name: String) {
        switch name {
        case "overview": self = .overview
        case "pi", piName: self = .pi
        case "services": self = .services
        case "scheduled": self = .scheduled
        default:
            guard machines.contains(where: { $0.name == name }) else { return nil }
            self = .machine(name)
        }
    }
}

@Observable
final class Shown {
    var page: Page? = .overview
    var curves: String?     // the Mac whose fan curve editor is open
}

let shown = Shown()
private var window: NSWindow?

/// Brings the window forward, making it the first time. `printNumber` is for `--window`:
/// `screencapture -l <number>` then captures the window alone.
/// `checkHeight` is for capturing a whole page: a window that tall, whose size is not remembered.
func openWindow(_ page: Page? = nil, printNumber: Bool = false, checkHeight: CGFloat? = nil) {
    if let page { shown.page = page }
    if window == nil {
        let controller = NSHostingController(rootView: FleetWindow())
        controller.sceneBridgingOptions = [.toolbars, .title]
        let made = NSWindow(contentViewController: controller)
        made.title = "Fleet"
        made.contentMinSize = NSSize(width: 720, height: 420)
        made.setContentSize(NSSize(width: 940, height: checkHeight ?? 640))
        made.isReleasedWhenClosed = false      // it is kept and shown again after a close
        made.center()
        if checkHeight == nil { made.setFrameAutosaveName("Fleet") }
        // A size saved before there was a least one.
        if made.contentLayoutRect.width < 720 || made.contentLayoutRect.height < 420 {
            made.setContentSize(NSSize(width: max(made.contentLayoutRect.width, 720), height: max(made.contentLayoutRect.height, 420)))
        }
        window = made
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
    // Fleet has no Dock icon, and macOS may not bring it forward when it asks, as on its first open (the window stayed
    // behind, inactive, on the check's clean Macs, 2027-01-01): the window comes to the front all the same.
    if !NSApp.isActive { window?.orderFrontRegardless() }
    fleet.refresh(unlessWithin: 5)
    if printNumber {
        print(window?.windowNumber ?? 0)
        fflush(stdout)
    }
}

// MARK: - One Mac, as the window shows it

struct Mac: Identifiable {
    var machine: Machine
    var fetched: Fetched
    var pending: Bool       // asked again and not yet heard from: what is shown may be old
    var seen: Seen? = nil   // its last answer with readings since Fleet opened
    var why = Silence.unknown   // while it does not answer, what this Mac's Tailscale says of it
    var atHome = false          // it last answered on its home network, not by Tailscale

    var id: String { machine.name }
    var status: Status? { if case .status(let status) = fetched { status } else { nil } }
    var failure: String? { if case .failed(let reason) = fetched { reason } else { nil } }
    /// What the window draws: the latest answer or, while the Mac does not answer, the last one it gave, greyed.
    var shown: Status? { status ?? (failure == nil ? nil : seen?.status) }
    var stale: Bool { status == nil && shown != nil }
    /// "m1-server is online on the tailnet, but its helper is not answering." over "The request timed out. Last answered
    /// at 10:42 PM", for a tooltip.
    var silence: String {
        guard let failure else { return "" }
        // URLSession's reasons end in a full stop of their own ("The request timed out.").
        let reason = failure.hasSuffix(".") ? String(failure.dropLast()) : failure
        return why.sentence(machine.name, "helper") + "\n" + reason + (seen.map { ". Last answered \(answered($0.at))" } ?? "")
    }
    /// "Helper not answering", "Offline", "Out of reach": why it does not answer, for its page.
    var silentWord: String {
        let word = why.word("helper")
        return word.prefix(1).uppercased() + word.dropFirst()
    }
    /// Red while it does not answer, unless that is no warning: a Mac often asleep gone quiet, or this Mac off the tailnet.
    /// A warning hidden until it is fixed (`Notices`) colours nothing, its silence included.
    var level: Level {
        if let status { return ownLevel(unhidden(problems(status, on: machine, now: Date()), on: machine.name), on: machine) }
        return failure != nil && !why.expected(sleeps: machine.sleeps) && !notices.isHidden(noticeKey(machine.name, "silent"), level: .bad) ? .bad : .off
    }
}

extension Fleet {
    var macs: [Mac] {
        let reach = self.reach, reached = self.reached
        return machines.indices.map {
            Mac(machine: reached[$0], fetched: answers[$0], pending: pending.contains($0), seen: seen[$0], why: reach.silence(of: machines[$0]),
                atHome: atHome.contains(machines[$0].name))
        }
    }
}

/// "10:42 PM" today, else "Dec 22, 10:42 PM" (and the year, from another): the window's numbers are from another day
/// after a night's sleep, when nothing asked again, and the clock time alone passed for today's (2026-12-23).
func clockAndDay(_ time: Date) -> String {
    let clock = time.formatted(date: .omitted, time: .shortened)
    return Calendar.current.isDateInToday(time) ? clock : "\(calendarDay(time)), \(clock)"
}

/// "at 10:42 PM" today, "Tuesday at 10:42 PM" within the week, else the date.
func answered(_ time: Date) -> String {
    let clock = time.formatted(date: .omitted, time: .shortened)
    if Calendar.current.isDateInToday(time) { return "at \(clock)" }
    if Date().timeIntervalSince(time) < 6 * 86400 { return "\(time.formatted(.dateTime.weekday(.wide))) at \(clock)" }
    return time.formatted(date: .abbreviated, time: .shortened)
}

/// The device type macOS has for a model and case colour, which carries its picture and name.
/// A colour macOS does not know falls back to the model alone.
func deviceType(_ hardware: Status.Hardware?) -> UTType? {
    let codes = UTTagClass(rawValue: "com.apple.device-model-code")
    func known(_ code: String) -> UTType? {
        UTType(tag: code, tagClass: codes, conformingTo: nil).flatMap { $0.isDynamic ? nil : $0 }
    }
    guard let model = hardware?.model else { return nil }
    return hardware?.color.flatMap { known("\(model)@ECOLOR=\($0)") } ?? known(model)
}

func picture(_ hardware: Status.Hardware?) -> NSImage {
    NSWorkspace.shared.icon(for: deviceType(hardware) ?? UTType("com.apple.mac") ?? .data)
}

/// A Mac's picture: macOS's own for its model and case colour. A model this Mac's macOS does not know (m5-macbook's
/// Mac17,13 on mini, 2026-12-09, which drew a desktop display) is asked of that Mac's helper, which draws its own
/// (`/picture`, from 0.3.3), as the iPhone app does. The helper lets it be kept for a year, so it shows at once after.
struct MacPicture: View {
    var mac: Mac
    var size: CGFloat

    var body: some View {
        let known = Image(nsImage: picture(mac.shown?.hardware)).resizable()
        Group {
            if !mac.machine.isMac {
                // Fleet's own drawing, the iPhone app's: a Pi's board, a desktop for a Windows PC (iOS/icon/desktop.svg), or a
                // rack server (iOS/icon/server.svg).
                let drawn = mac.shown?.hardware?.model?.hasPrefix("Raspberry Pi") == true ? piImage
                    : mac.machine.system == "windows" ? desktopImage : serverImage
                if let drawn { Image(nsImage: drawn).resizable().interpolation(.high).scaledToFit() } else { Image(systemName: "server.rack").resizable().scaledToFit().padding(size * 0.2) }
            } else if mac.machine.ssh != nil, deviceType(mac.shown?.hardware) == nil, mac.machine.url.scheme == "http",
                      let url = URL(string: "picture", relativeTo: mac.machine.url)?.absoluteURL {
                // Not on its home network's port, whose certificate AsyncImage's session would not take.
                AsyncImage(url: url) { image in image.resizable().interpolation(.high) } placeholder: { known }
            } else {
                known
            }
        }
        .frame(width: size, height: size)
        // Grey while it does not answer, as on the iPhone, fading to it and back over a quarter second with its readings.
        .animation(.easeOut(duration: 0.25)) { $0.saturation(mac.failure == nil ? 1 : 0).opacity(mac.failure == nil ? 1 : 0.6) }
    }
}

extension Level {
    var color: Color {
        switch self {
        case .ok: .green
        case .warn: .orange
        case .bad: .red
        case .off: Color(nsColor: .tertiaryLabelColor)
        }
    }
}

// MARK: - The window

struct FleetWindow: View {
    @Environment(\.controlActiveState) private var active
    @State var spins = 0

    var body: some View {
        @Bindable var shown = shown
        let contents = fleet.contents
        let statuses = fleet.macs.compactMap(\.status)
        NavigationSplitView {
            List(selection: $shown.page) {
                Label("Overview", systemImage: "square.grid.2x2").tag(Page.overview)
                Section("Machines") {
                    ForEach(fleet.macs) { mac in
                        Label { Text(mac.machine.name) } icon: { Dot(level: mac.level) }.tag(Page.machine(mac.id))
                    }
                    if let pi = fleet.pi {
                        Label { Text("Raspberry Pi") } icon: { Dot(level: pi.level) }.tag(Page.pi)
                    }
                }
                // A badge only for what is out of the ordinary: stopped containers, failed jobs.
                // The tag goes last: a row whose badge is added after its tag cannot be selected by a click.
                Section("All Macs") {
                    Label("Services", systemImage: "shippingbox")
                        .badge(statuses.reduce(0) { $0 + ($1.containers.items ?? []).filter(\.down).count })
                        .tag(Page.services)
                    // Another app's own agent counts for nothing, as in the menu (`jobRows`).
                    Label("Scheduled jobs", systemImage: "clock")
                        .badge(statuses.reduce(0) { $0 + ($1.jobs.failed ?? []).filter { !$0.running && $0.app == nil }.count })
                        .tag(Page.scheduled)
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        } detail: {
            // A new identity per page, the scroll view's own included: numbers and bars animate when an answer lands, never
            // when the page changes, and each page opens at its top (mini, m5 and the Pi opened scrolled to where the page
            // before was left, their names and buttons out of sight, 2026-12-09).
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // On every page while this Mac is off the tailnet: it is why nothing else answers.
                    if let here = contents.here, let cutOff = fleet.reach.cutOff {
                        CutOffBanner(here: cutOff, row: here).transition(.opacity)
                    }
                    page(contents)
                }
                .padding(20).frame(maxWidth: .infinity, alignment: .topLeading)
                .animation(.easeOut(duration: 0.25), value: contents.here?.title)
            }
            .id(shown.page)
            .navigationTitle("Fleet")
            // A clock time, not "2 minutes ago": nothing here runs to keep a relative time true. With the day, when not today.
            .navigationSubtitle(fleet.answeredAt.map { "As of \(clockAndDay($0))" } ?? "")
            .toolbar {
                // Opens pairing for 10 minutes, and the overview, where its panel says so. The iPhone names it when this Mac
                // is not taking pairing ("Then click Pair iPhone at the top of its window").
                Button {
                    takePairing(true)
                    shown.page = .overview
                } label: {
                    Label("Pair iPhone", systemImage: "iphone.radiowaves.left.and.right")
                }
                .labelStyle(.titleAndIcon)
                .help("Take pairing from an iPhone on this Wi\u{2011}Fi for 10 minutes")
                Button {
                    spins += 1
                    fleet.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").symbolEffect(.rotate, options: .nonRepeating, value: spins)
                }
                .keyboardShortcut("r")
            }
        }
        .onChange(of: active) {
            if active == .key { fleet.refresh(unlessWithin: 5) }
        }
        // Room for the sidebar and two cards side by side: at 400 points a Mac's name broke a few letters a line and a
        // button's name was clipped (2026-12-09).
        .frame(minWidth: 720, minHeight: 420)
    }

    @ViewBuilder
    private func page(_ contents: Contents) -> some View {
        switch shown.page ?? .overview {
        case .overview:
            Overview(contents: contents)
        case .machine(let name):
            if let mac = fleet.macs.first(where: { $0.id == name }) { MacPage(mac: mac) }
        case .pi:
            if let pi = fleet.pi { PiPage(state: pi) }
        case .services:
            listed("Services", in: contents, none: "No containers", why: "No Mac answered with a running Docker or OrbStack.", symbol: "shippingbox")
        case .scheduled:
            listed("Scheduled jobs", in: contents, none: "No scheduled jobs", why: "Neither Claude nor Codex has a job switched on, and no background job failed.", symbol: "clock")
        }
    }

    /// A page that lists what one of the menu's flyouts lists, found by the row's title, under the page's own icon.
    @ViewBuilder
    private func listed(_ title: String, in contents: Contents, none: String, why: String, symbol: String) -> some View {
        if let row = contents.rows.first(where: { $0.title == title }) {
            Box(title: title, symbol: symbol, value: row.value, level: row.level) { Rows(rows: row.children).tile() }
        } else {
            ContentUnavailableView(none, systemImage: symbol, description: Text(why)).frame(maxWidth: .infinity, minHeight: 400)
        }
    }
}

struct Overview: View {
    var contents: Contents
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Without this Mac off the tailnet, which the banner over every page says.
        let alerts = contents.alerts.filter { $0.title != contents.here?.title }
        // The menu's warnings, with what a warning counts beside it (Syncthing's folders), which the menu has room for only in
        // the tooltip.
        let whole = { (alert: Row) -> Row in
            guard let more = alert.more else { return alert }
            var whole = alert
            whole.value += " · " + more
            return whole
        }
        VStack(alignment: .leading, spacing: 24) {
            // Someone new: Pair your iPhone, then the Mac's half of setting up (FleetWelcome.swift).
            WelcomePanels()
            if !alerts.isEmpty || !contents.hidden.isEmpty {
                NeedsAttention(rows: alerts.map(whole), hidden: contents.hidden.map(whole))
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
            VStack(spacing: 12) {
                // Across the row's whole width where they fit side by side, which a grid of fixed-width columns left a third
                // empty at 1430 points while the Pi's card under them took it all (2026-12-09); two a row where they do not.
                Spread(minimum: 220) {
                    ForEach(fleet.macs) { mac in
                        // The tooltip on the button, which is what takes the pointer.
                        Button { shown.page = .machine(mac.id) } label: { Card(mac: mac) }.buttonStyle(Pressable(corner: 12)).help(mac.silence)
                            // Over the card, not in it, so a click on it is its own and does not open the page.
                            .overlay(alignment: .topTrailing) { CardCorner(mac: mac).padding(10) }
                    }
                }
                // The Pi across the width under the Macs, once it has answered or failed to: it is not one of them.
                if let pi = fleet.pi, pi.answer != nil || pi.failure != nil {
                    Button { shown.page = .pi } label: { PiCard(state: pi) }.buttonStyle(Pressable(corner: 12))
                        .help(pi.failure.map { pi.why.sentence("the Raspberry Pi", "watcher") + "\n" + $0 } ?? "")
                }
            }
            // What runs across the Macs, from the same rows as the menu: every container.
            if let services = contents.rows.first(where: { $0.title == "Services" }) {
                Box(title: "Services", symbol: "shippingbox", value: services.value, level: services.level) {
                    Rows(rows: services.children, sideBySide: true).tile()
                }
            }
        }
        // The cards slide down for a warning that arrives, and back up when it clears, in place of a jump.
        .animation(.smooth(duration: 0.25), value: alerts.count)
    }
}

/// In a card's corner, as on the iPhone: Keep Awake, a cup that opens the two lengths, lit while Fleet holds the Mac
/// (a click then lets it sleep again); or, for a Mac that does not answer, Wake, where a Mac that answers can send it.
struct CardCorner: View {
    var mac: Mac

    var body: some View {
        Group {
            if let status = mac.status {
                if let awake = details(status, on: mac.machine, now: Date()).quick.first(where: { if case .awake? = $0.action { true } else { $0.title == "Keep Awake" } }) {
                    Act(row: awake, compact: true)
                }
            } else if mac.failure != nil, let wake = wakeRow(mac.machine, among: Array(zip(machines, fleet.answers)), why: mac.why) {
                Act(row: wake, compact: true)
            }
        }
        .controlSize(.small)
    }
}

/// What tells one Mac's state at a glance: its picture, power, CPU, memory and the drive closest to full.
struct Card: View {
    var mac: Mac
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MacPicture(mac: mac, size: 128).padding(.vertical, -10).frame(maxWidth: .infinity)
            HStack(spacing: 6) {
                StatusDot(level: mac.level, asking: mac.pending)
                // On one line. Where the name and power do not fit side by side, the watts go before the name is cut
                // ("m5-macbook" beside "80% · 8 W" in a card a third of a 940-point window, 2026-12-09).
                // Last, for a Mac that does not answer, the name alone: its red dot, faded readings and tooltip say the rest.
                ViewThatFits(in: .horizontal) {
                    header(watts: true)
                    header(watts: false)
                    header(watts: false, short: true)
                    header(watts: false, silence: false)
                }
            }
            // While it does not answer, what it said last, faded: the tooltip says when.
            if let status = mac.shown {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(details(status, on: mac.machine, now: Date()).now.filter { ["CPU", "Memory"].contains($0.title) }, id: \.title) {
                            Figure(row: $0, compact: true).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    // The fullest drive that is not a backup drive, which is full by design.
                    let drives = (status.disks.items ?? []).filter { status.timeMachine.destinations?.contains($0.name) != true }
                    if let tightest = drives.min(by: { $0.freeGb / max($0.totalGb, 1) < $1.freeGb / max($1.totalGb, 1) }) {
                        Drive(disk: tightest, low: status.lowDisks.contains { $0.name == tightest.name }, compact: true)
                    }
                }
                // Only the fade is animated (a quarter second, ease-out): what comes and goes with it changes at once, as
                // a spring on the whole card left old rows fading over tiles that had already moved (2026-12-09).
                .animation(.easeOut(duration: 0.25)) { $0.opacity(mac.stale ? 0.4 : 1) }
                // In words over them, since the header may have room only for the name. Always there once the Mac has
                // answered, and shown only while it does not, so it can grow in from 95% (only fade, under Reduce Motion),
                // quicker than the readings fade so its ground covers their captions sooner.
                .overlay {
                    if let seen = mac.seen {
                        Text("Last answered \(answered(seen.at))").font(.callout).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .animation(.easeOut(duration: 0.15)) { $0.opacity(mac.stale ? 1 : 0).scaleEffect(mac.stale || reduceMotion ? 1 : 0.95) }
                            .accessibilityHidden(!mac.stale)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 236, alignment: .top)
        .tile()
        .contentShape(Rectangle())
    }

    /// The name, then battery and power with the glyph that says which number is the battery, as on the iPhone;
    /// orange while it runs down. Without `watts`, a Mac with a battery shows only its charge. With `short`, a Mac that does
    /// not answer says why in fewer words ("helper down"); without `silence`, not at all.
    private func header(watts: Bool, silence: Bool = true, short: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(mac.machine.name).font(.headline).lineLimit(1)
            Spacer(minLength: 8)
            if let status = mac.status, !summary(status).isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: powerSymbol(status.power)).imageScale(.small).foregroundStyle(lowBattery(status) ? Color.orange : .secondary)
                    let power = watts ? summary(status) : status.power.batteryPct.map { "\(Int($0))%" } ?? summary(status)
                    Text(power).monospacedDigit().rolling(power)        // as the figures under it, in place of a jump
                }
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            } else {
                Text(mac.failure == nil || !silence ? "" : short ? mac.why.shortWord("helper") : mac.why.word("helper")).foregroundStyle(.secondary).fixedSize()
            }
        }
    }
}

struct MacPage: View {
    var mac: Mac

    var body: some View {
        // While it does not answer, its last answer since Fleet opened, faded, under why and the ways still open to it.
        if let status = mac.shown {
            let now = Date()
            let groups = details(status, on: mac.machine, now: now)
            // While it does not answer, the warnings of its last answer, as of then, faded with the rest of it, as the Pi's page
            // keeps its own: the page dropped them (2026-12-24).
            let found = blamingPi(problems(status, on: mac.machine, now: mac.stale ? mac.seen?.at ?? now : now), on: mac.machine, pi: fleet.pi)
            let disks = status.disks.items ?? []
            let containers = status.containers.items ?? []
            let stopped = containers.filter(\.down).count
            let jobs = jobRows(status, on: mac.machine, now: now)
            // Each lesser reading goes beside what it qualifies: swap with memory, uptime with the Mac, the last backup with its drive.
            let swap = groups.more.first { $0.title == "Swap" }
            let up = groups.more.first { $0.title == "Up" }
            let backup = groups.storage.first { $0.title == "Last backup" }
            let backupDrive = disks.first { status.timeMachine.destinations?.contains($0.name) == true }?.name
            // The Time Machine drive plugged into the Raspberry Pi, for the Mac that backs up to it: a drive like its own.
            let piDrive = fleet.pi?.drive.flatMap { $0.mac == mac.machine.name && $0.fresh && $0.mounted == true ? $0 : nil }
            let otherStorage = groups.storage.filter { row in
                !disks.contains { $0.name == row.title } && !(row.title == "Last backup" && (backupDrive != nil || piDrive != nil))
            }
            let traffic = groups.more.first { $0.title == "Network" }
            let facts = groups.more.filter { !["Swap", "Up", "Network"].contains($0.title) } + files(status.files)
            let reach = network(status)
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .center, spacing: 18) {
                    MacPicture(mac: mac, size: 120).padding(.vertical, -12)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            StatusDot(level: mac.level, asking: mac.pending)
                            Text(mac.machine.name).font(.title2.weight(.semibold))
                        }
                        if mac.stale {
                            Text(mac.silentWord + (mac.seen.map { ", last answered \(answered($0.at))" } ?? "")).foregroundStyle(mac.level == .bad ? Color.red : .secondary)
                                .help(mac.silence)
                                .transition(Self.arriving)
                        }
                        // Swapped, not cross-faded, as it moves down a line for "Offline" and the like: it showed in two places.
                        Text(about(status.hardware, battery: status.power.batteryPct != nil, up: mac.stale ? nil : up?.value)).foregroundStyle(.secondary)
                            .contentTransition(.identity)
                    }
                }
                // What can be done to this Mac, in one line under the picture: beside it, four names took three lines on
                // m1-server (2026-12-09). While it does not answer, Wake and the ways still open to reach it, as the menu
                // gives them: its helper would not hear the rest.
                Group {
                    if mac.stale {
                        Flow(spacing: 8) { ForEach(silentRows, id: \.title) { Act(row: $0) } }
                    } else {
                        ActionBar(groups: groups)
                    }
                }
                .transition(Self.arriving)
                .padding(.top, -8)
                // Its readings, faded while they are its last answer and not now.
                Group {
                    if !found.isEmpty {
                        // Each with what puts it right while the Mac answers, and its × to hide it until it is fixed.
                        let rows = found.map { problem in
                            let own = problem.subject == mac.machine.name
                            return Row(title: own ? problem.whole.prefix(1).uppercased() + problem.whole.dropFirst() : problem.subject,
                                       value: own ? "" : problem.whole, level: problem.level, dot: problem.level,
                                       notice: noticeKey(mac.machine.name, problem.id), fixes: mac.stale ? [] : fixes(for: problem, in: groups))
                        }
                        let hidden = rows.filter { notices.isHidden($0.notice, level: $0.level) }
                        NeedsAttention(rows: rows.filter { !notices.isHidden($0.notice, level: $0.level) }, hidden: hidden)
                            .transition(Self.arriving)
                    }
                    // A Mac with a battery shows its power on the battery's tile; one without has a tile for power alone.
                    let watts = groups.now.first { $0.title == "Power" }
                    let onBattery = groups.now.contains { $0.title == "Battery" }
                    // Across the width where they fit in a row, as a Mac's drives do: a grid of columns at most 360 wide
                    // left them narrow with empty room beside them in a wide window (2026-12-09).
                    Spread(minimum: 160) {
                        ForEach(groups.now.filter { !(onBattery && $0.title == "Power") } + (traffic.map { [$0] } ?? []), id: \.title) { row in
                            Tile(row: row, share: share(row.title, of: status), cores: row.title == "CPU" ? status.cpu?.coresPct : nil,
                                 extra: row.title == "Memory" ? swap.map { "\($0.value) swap" } ?? "" : row.title == "Battery" ? watts?.value ?? ""
                                 : row.title == "Power" ? "from the wall" : "")
                        }
                    }
                    if let points = status.history?.points.map({ $0.filter { $0.count == 5 } }), points.count > 1, let until = status.time {
                        Box(title: "Last 3 hours", symbol: "chart.xyaxis.line") {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 12) {
                                // Before 0.2.1 a point held memory free where it now holds memory in use; such a helper
                                // sends no used_pct, and its Mac goes without the memory graph.
                                ForEach(Array(["CPU", "Memory", "Download", "Upload"].enumerated()).filter { $0.offset != 1 || status.memory.usedPct != nil }, id: \.offset) { index, title in
                                    Trend(title: title, points: points.map { (Date(timeIntervalSince1970: $0[0]), $0[index + 1]) }, until: until,
                                          top: index < 2 ? 100 : nil, label: index < 2 ? { "\(Int($0))%" } : rate, speed: index >= 2)
                                }
                            }
                        }
                    }
                    if !groups.storage.isEmpty || piDrive != nil {
                        Box(title: "Storage", symbol: "internaldrive") {
                            Spread(minimum: 190) {
                                ForEach(disks, id: \.name) { disk in
                                    // With a backup drive among them, every drive keeps a line for the note, so tiles in a row stay level.
                                    let note = disk.name == backupDrive ? "Last backup \(backup?.value ?? "")" : backupDrive != nil || piDrive != nil ? "" : nil
                                    Drive(disk: disk, low: status.lowDisks.contains { $0.name == disk.name }, note: note).tile()
                                }
                                if let piDrive, let free = piDrive.freeGb, let total = piDrive.totalGb {
                                    Drive(disk: Status.Disk(name: "Raspberry Pi", freeGb: free, totalGb: total), low: false,
                                          note: backup.map { "Last backup \($0.value)" } ?? piDrive.tempC.map { "\($0) °C" } ?? "")
                                        .tile()
                                        .help("On the Raspberry Pi. Drive health: " + piDriveHealth(piDrive).value)
                                }
                            }
                            if !otherStorage.isEmpty { Rows(rows: otherStorage).tile() }
                        }
                    }
                    if !containers.isEmpty {
                        Box(title: "Containers", symbol: "shippingbox", value: stopped == 0 ? "\(containers.filter(\.running).count) running" : "\(stopped) of \(containers.count) stopped", level: stopped == 0 ? nil : .bad) {
                            Rows(rows: containerRows(containers, on: mac.machine), sideBySide: true).tile()
                        }
                    }
                    if !jobs.rows.isEmpty {
                        Box(title: "Scheduled jobs", symbol: "clock", value: jobs.failures > 0 ? "\(jobs.failures) failed" : "", level: .warn) { Rows(rows: jobs.rows).tile() }
                    }
                    if !reach.isEmpty {
                        Box(title: "Network", symbol: "network") { Facts(rows: reach).tile() }
                    }
                    if !facts.isEmpty {
                        Box(title: "Details", symbol: "info.circle") { Facts(rows: facts).tile() }
                    }
                }
                // Its readings fade over a quarter second, as on its card.
                .animation(.easeOut(duration: 0.25)) { $0.opacity(mac.stale ? 0.45 : 1) }
            }
            // And what moves up or down for the buttons and warnings that come and go slides there over the same quarter
            // second, as its card does on the overview, where the tiles jumped 90 points in one frame (2026-12-09).
            .animation(.easeOut(duration: 0.25), value: mac.stale)
            .sheet(isPresented: Binding(get: { shown.curves == mac.id }, set: { if !$0 { shown.curves = nil } })) {
                if let cooling = status.cooling { CurveEditor(machine: mac.machine, cooling: cooling, thermal: status.thermal) }
            }
        } else {
            ContentUnavailableView {
                Label(mac.machine.name, systemImage: mac.machine.isMac ? "desktopcomputer" : mac.machine.system == "windows" ? "pc" : "server.rack")
            } description: {
                Text(mac.failure == nil ? "" : mac.why.sentence(mac.machine.name, "helper"))
            } actions: {
                if mac.failure != nil { ForEach(silentRows, id: \.title) { Act(row: $0) } }
            }
            .frame(maxWidth: .infinity, minHeight: 400)
            .help(mac.failure ?? "")
        }
    }

    /// What goes with a change of state is gone within a few frames, and what comes fades in once the rest has slid to
    /// its place, so neither is drawn over what moves. An identity removal kept the old warnings drawn, unfaded, for the
    /// whole slide, and an insertion faded in over tiles still passing through (2026-12-09).
    static var arriving: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.15).delay(0.25)), removal: .opacity.animation(.linear(duration: 0.05)))
    }

    /// The rows the menu gives a Mac that is not answering: Wake, and the ways still open to reach it.
    private var silentRows: [Row] {
        let fetched = Array(zip(machines, fleet.answers))
        return [wakeRow(mac.machine, among: fetched, why: mac.why)].compactMap { $0 } + reachRows(mac.machine, why: mac.why)
    }

    /// "MacBook Pro (Mac17,13) · macOS 27.2 · up 7 days · This Mac", with whatever of it is known. A model this Mac's
    /// macOS has no name for is at least a MacBook when it has a battery, not a bare "Mac17,13".
    private func about(_ hardware: Status.Hardware?, battery: Bool, up: String?) -> String {
        // A Linux machine or Windows PC: "Virtual machine · Ubuntu 24.04.1 LTS · 2 cores · up 7 days".
        if !mac.machine.isMac {
            return [hardware?.model, hardware?.os, hardware?.cores.map { "\($0) cores" }, up.map { "up \($0)" }, via].compactMap { $0 }.joined(separator: " · ")
        }
        let model = hardware?.model.map { code in deviceType(hardware)?.localizedDescription.map { "\($0) (\(code))" } ?? (battery ? "MacBook (\(code))" : code) }
        return [model, hardware?.os.map { "macOS \($0)" }, up.map { "up \($0)" }, mac.machine.ssh == nil ? "This Mac" : nil, via]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// How this Mac reached it, when that was not by Tailscale.
    private var via: String? { mac.atHome && mac.status != nil ? "over the home network" : nil }

    /// A reading that is a share of something gets a ring: charge left in the battery, memory in use.
    /// Power and temperature have no ceiling to be a share of.
    private func share(_ title: String, of status: Status) -> Double? {
        switch title {
        case "Battery": status.power.batteryPct.map { $0 / 100 }
        case "Memory": status.memory.usedPct.map { $0 / 100 }
        default: nil
        }
    }

    /// How this Mac is connected, its addresses, and how the Mac running Fleet reaches it over the tailnet.
    private func network(_ status: Status) -> [Row] {
        var rows: [Row] = []
        if let network = status.network {
            if let kind = network.kind ?? network.interface {
                rows.append(Row(title: "Connection", value: kind + (network.kind != nil && network.interface != nil ? " (\(network.interface!))" : "")))
            }
            if let address = network.address { rows.append(Row(title: "Address", value: address)) }
            if let address = network.tailscale { rows.append(Row(title: "Tailscale address", value: address)) }
        }
        // Each helper reports the paths from its own Mac, so the path to this one is in this Mac's answer.
        let here = fleet.macs.first { $0.machine.ssh == nil }?.status?.tailnet?.peers ?? []
        if let peer = here.first(where: { $0.name == mac.machine.name }) {
            rows.append(Row(title: "Path from this Mac", value: peer.direct ? "Direct" : peer.active ? "Through Tailscale's \(peer.relay) relay" : "Idle"))
        }
        if mac.machine.ssh == nil, let peers = status.tailnet?.peers, !peers.isEmpty {
            rows.append(Row(title: "Tailnet devices online", value: peers.map { $0.name + ($0.direct ? "" : $0.active ? " (relayed)" : " (idle)") }.joined(separator: ", ")))
        }
        return rows
    }

    private func files(_ files: Status.Files) -> [Row] {
        var rows: [Row] = []
        if let open = files.open, let limit = files.limit {
            rows.append(Row(title: "Open files", value: "\(Int(open).formatted()) of \(Int(limit).formatted())"))
        }
        if let free = files.vnodesFree, let limit = files.vnodesLimit, limit > 0 {
            rows.append(Row(title: "Vnodes free", value: "\(Int((free / limit * 100).rounded()))%"))
        }
        return rows
    }
}

// MARK: - This Mac off the tailnet

/// Across the top of every page while this Mac is off the tailnet: that nothing else answers is no sign of trouble
/// there, and the menu's warning row as the button that puts it back (Connect Tailscale, Sign In to Tailscale, …).
struct CutOffBanner: View {
    var here: Tailnet.Here
    var row: Row

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: here == .noNetwork ? "wifi.slash" : "network.slash").font(.title2).foregroundStyle(.red).frame(width: 28)
            Text(here.sentence).font(.headline)
            Spacer(minLength: 12)
            if row.action != nil { Act(row: Row(title: row.title, note: row.note, action: row.action)) }
        }
        // A tile tinted red, the one on the page: it is about this Mac, and outranks any warning under it.
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .help(row.note ?? "")
    }
}

// MARK: - Pieces

struct Dot: View {
    var level: Level
    var body: some View { Circle().fill(level.color).frame(width: 8, height: 8) }
}

/// A machine's dot, which turns into a small spinner while it has been asked again and has not answered. What is shown
/// stays at full strength: a card or page at half strength while it was asked turned its orange and red warnings the grey
/// of a machine out of reach, and a Mac slow to answer read as one that had gone quiet (2026-12-23). The spinner waits half
/// a second, so an answer that comes straight back changes the numbers and nothing else.
struct StatusDot: View {
    var level: Level
    var asking: Bool
    @State private var spinning = false

    var body: some View {
        Dot(level: level)
            .opacity(spinning ? 0 : 1)
            .overlay { if spinning { ProgressView().controlSize(.mini).frame(width: 12, height: 12) } }
            .task(id: asking) {
                guard asking else { spinning = false; return }
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { spinning = true }
            }
    }
}

extension Level? {
    /// Orange or red for a warning. Everything else is drawn in grey, so colour in the window always means something.
    var fill: Color { self == .warn || self == .bad ? self!.color : .primary.opacity(0.45) }
}

extension View {
    /// A changed value: a number rolls toward the new one, its digits turning the way the number went; a word, or a
    /// number giving way to a word, is swapped. Rolling words scrambled their letters ("6% of vnodes free" into "not
    /// answering"), and 58% rolled through 98% on its way to 93% (2026-12-09).
    func rolling(_ value: String) -> some View {
        // A measure only: a number with units ("23%", "↓ 12.4 MB/s", "80% · 8 W"). "6% of vnodes free" is words that
        // start with a number, and rolled into "not answering" letter by letter.
        let digits = value.drop(while: { "↓↑ ".contains($0) }).prefix(while: { $0.isNumber || $0 == "." || $0 == "," })
        let measure = value.allSatisfy { !$0.isLetter || "KMGTBWs".contains($0) }
        let number = measure && digits.first?.isNumber == true ? Double(digits.replacingOccurrences(of: ",", with: "")) : nil
        // A word swaps in place: cross-fading, the old one drifted past its box's edge as its frame changed (2026-12-09).
        // And only a measure is animated: a word given the spring slid in from where the old one began, past its box's edge.
        return contentTransition(number.map { ContentTransition.numericText(value: $0) } ?? ContentTransition.identity)
            .animation(number == nil ? nil : .smooth(duration: 0.25), value: value)
    }

    /// The filled, rounded ground a reading or a list sits on.
    func tile() -> some View {
        padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// For things that do something when clicked: a tint under the pointer, and a slight give while held
/// (the tint alone under Reduce Motion). The tint lies over the content, since a card's own fill would
/// cover one drawn behind it. `outset` lets it reach past the content's own edges.
struct Pressable: ButtonStyle {
    var corner: CGFloat = 6
    var outset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View { Pressed(configuration: configuration, corner: corner, outset: outset) }

    private struct Pressed: View {
        let configuration: Configuration
        var corner: CGFloat
        var outset: CGFloat
        @State var hovered = false
        @Environment(\.accessibilityReduceMotion) var reduceMotion

        var body: some View {
            configuration.label
                .overlay(RoundedRectangle(cornerRadius: corner).fill(.primary.opacity(configuration.isPressed ? 0.09 : hovered ? 0.05 : 0)).padding(-outset).allowsHitTesting(false))
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hovered)
                .onHover { hovered = $0 }
        }
    }
}

/// A titled section, with an optional value beside the title.
struct Box<Content: View>: View {
    var title: String
    var symbol: String?
    var value = ""
    var level: Level?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                if let symbol { Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18) }
                Text(title).font(.headline)
                Spacer()
                Text(value).foregroundStyle(level?.color ?? .secondary)
            }
            content
        }
    }
}

/// A page's warnings: each with what puts it right and, under the pointer, its × to hide it until it is fixed (right-click for
/// a day or a week); under them, how many are hidden, which a click lists, each with Show Again. With every warning hidden,
/// only that line is left.
struct NeedsAttention: View {
    var rows: [Row]
    var hidden: [Row]
    @State private var listed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !rows.isEmpty {
                Box(title: "Needs attention", symbol: "exclamationmark.triangle") { Rows(rows: rows).tile() }
            }
            if !hidden.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { listed.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right").imageScale(.small).rotationEffect(.degrees(listed ? 90 : 0))
                        Text("\(hidden.count) hidden")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(listed ? "" : "Warnings hidden until they're fixed")
                if listed { Rows(rows: hidden, hidden: true).tile().transition(.opacity) }
            }
        }
    }
}

/// "23% · 56° · fans 2687 rpm" as the figure to draw large and the rest of it. The menu's wording
/// stays the one wording; the window only sets its first part larger.
/// A reading that is a word, as the Pi's power ("Good · dipped since start-up"), sets the word large; one that could
/// not be read ("not read") gets a dash.
func figure(_ value: String) -> (large: String, rest: String) {
    if let match = value.firstMatch(of: /^(↓ )?[\d.]+ ?([KM]B\/s|[KMGT]B|[%°W])/) {
        return (String(match.0), value[match.range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ,·")))
    }
    // A word or a count that is not a measure ("Good", "3 dips") is large up to the first " · ".
    guard value.first?.isUppercase == true || value.first?.isNumber == true else { return ("", value) }
    let parts = value.components(separatedBy: " · ")
    return (parts[0], parts.dropFirst().joined(separator: " · "))
}

/// `text` with the row's warm part, if it holds it, in the row's level colour.
func warmed(_ text: String, _ row: Row) -> AttributedString {
    var attributed = AttributedString(text)
    if let warm = row.warm, let level = row.level, level == .warn || level == .bad, let found = attributed.range(of: warm) {
        attributed[found].foregroundColor = level.color
    }
    return attributed
}

/// One reading with its figure set large: an icon and the name, the figure, then what qualifies it.
struct Figure: View {
    var row: Row
    var compact = false         // on a card: smaller, and only the first of what qualifies it
    var extra = ""
    static let symbols = ["Battery": "battery.75percent", "Power": "bolt", "CPU": "cpu", "Memory": "memorychip", "Network": "arrow.up.arrow.down",
                          "Temperature": "thermometer.medium", "SD card": "sdcard"]

    var body: some View {
        let parts = figure(row.value)
        let rest = compact ? String(parts.rest.split(separator: " · ").first ?? "") : [parts.rest, extra].filter { !$0.isEmpty }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if let symbol = Figure.symbols[row.title] { Image(systemName: symbol).imageScale(.small).frame(width: 16) }
                Text(row.title)
            }
            .font(.subheadline).foregroundStyle(.secondary)
            // A changed number rolls to its new value.
            Text(parts.large.isEmpty ? "–" : parts.large)
                .font(.system(size: compact ? 20 : 28, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)     // "↓ 12.4 MB/s" is wider than a tile at four across
                .foregroundStyle((row.level == .warn || row.level == .bad) && (row.warm == nil || row.warm == parts.large) ? row.level!.color : .primary)
                .rolling(parts.large)
            // A hot CPU's temperature, in orange beside its share in the text's colour.
            Text(warmed(rest.isEmpty ? " " : rest, row)).font(compact ? .caption : .callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .help(row.note ?? "")
    }
}

/// A reading on its own ground, with a drawing beside the figure where there is something to draw:
/// a ring for a share of something, a bar per core for load.
/// A button for something that can be done to a Mac. `compact` draws the icon alone, named by its
/// tooltip. A choice among several is a menu, labelled with the choice in force when there is one
/// (the fan profile).
struct Act: View {
    var row: Row
    var compact = false

    @ViewBuilder private var label: some View {
        let label = Label(row.value.isEmpty ? row.title : row.value, systemImage: row.symbol ?? row.action?.symbol ?? "")
        if compact { label.labelStyle(.iconOnly) } else { label }
    }

    var body: some View {
        Group {
            if !row.children.isEmpty {
                Menu {
                    ForEach(Array(row.children.enumerated()), id: \.offset) { _, choice in
                        if choice.isSeparator {
                            Divider()
                        } else if choice.isHeader {
                            Text(choice.title)        // a heading over the choices under it: drawn greyed, as it does nothing
                        } else if choice.symbol == "checkmark.circle" || choice.symbol == "circle" {
                            // One of a set, the one in force checked, as in the menu bar's menu: a
                            // window menu drops the circles, and showed no profile as the current one (2026-12-09).
                            Toggle(isOn: Binding(get: { choice.symbol == "checkmark.circle" }, set: { _ in choice.action.map(carryOut) })) { Text(choice.title) }
                        } else {
                            Button { choice.action.map(carryOut) } label: { Label(choice.title, systemImage: choice.symbol ?? choice.action?.symbol ?? "") }
                        }
                    }
                } label: {
                    label
                }
                // An icon alone without the chevron, so a card's cup has one shape, lit or not (m5's had a chevron
                // where the others, lit, had none, 2026-12-09).
                .menuIndicator(compact ? .hidden : .automatic)
                .fixedSize()
            } else if case .awake(let machine, nil)? = row.action {
                // Lit while Fleet keeps the Mac awake, and named for that state, as a lit button reads: "Stop Keeping Awake" was
                // the brightest thing on the page, read as its main action (2026-12-30). A click lets it sleep again.
                Toggle(isOn: Binding(get: { true }, set: { _ in row.action.map(carryOut) })) {
                    let lit = Label("Kept Awake", systemImage: row.symbol ?? row.action?.symbol ?? "")
                    if compact { lit.labelStyle(.iconOnly) } else { lit }
                }
                .toggleStyle(.button)
                .help("Fleet keeps \(machine.name) awake. Click to let it sleep.")
            } else {
                Button { row.action.map(carryOut) } label: { label }
            }
        }
        // A tooltip names what the button does not: an icon alone, or a menu showing only its choice.
        .help(row.note ?? (compact || !row.value.isEmpty ? row.title : ""))
    }
}

/// What can be done to a Mac, in one line: what is done most as buttons (Share Screen, Open Terminal, Keep Awake) with its
/// fan profile, and the upkeep in one Maintenance menu at the line's end. Where the window is too narrow for the names, the
/// buttons are icons, named in their tooltips, rather than a second line. A dot on the fan profile says Fan Control has an
/// update, which is in its menu.
struct ActionBar: View {
    var groups: Details

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(compact: false)
            line(compact: true)
        }
    }

    private func line(compact: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(groups.quick, id: \.title) { Act(row: $0, compact: compact) }
            if let fan = groups.fan {
                Act(row: fan).overlay(alignment: .topTrailing) {
                    if fan.children.contains(where: { $0.title == "Update Fan Control…" }) {
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7).offset(x: 3, y: -3)
                            .help("Fan Control has an update, in this menu")
                    }
                }
            }
            Spacer(minLength: 16)
            if let maintenance = groups.maintenance { Act(row: maintenance) }      // named at any width: a wrench alone says little
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct Tile: View {
    var row: Row
    var share: Double?
    var cores: [Int]?
    var extra = ""

    var body: some View {
        Figure(row: row, extra: extra)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Beside the figure and clear of the line under it, which may run the tile's whole width.
            .overlay(alignment: .topTrailing) {
                Group {
                    if let share { Ring(share: share, level: row.level) } else if let cores { Cores(busy: cores) }
                }
                .padding(.top, 18)
            }
            .tile()
    }
}

/// How busy each core was, one bar a core.
struct Cores: View {
    var busy: [Int]

    var body: some View {
        // Thinner bars for more cores, so 18 take the room 10 do.
        let gap: CGFloat = busy.count > 12 ? 1 : 2
        let width = max(2, min(4, (58 - gap * CGFloat(busy.count - 1)) / CGFloat(max(busy.count, 1))))
        HStack(alignment: .bottom, spacing: gap) {
            ForEach(Array(busy.enumerated()), id: \.offset) { _, percent in
                Capsule().fill(.primary.opacity(0.1)).frame(width: width, height: 32)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(.primary.opacity(0.45)).frame(width: width, height: max(2, 32 * Double(min(percent, 100)) / 100))
                    }
            }
        }
        .animation(.smooth(duration: 0.3), value: busy)
        .help("Load on each of \(busy.count) cores")
    }
}

/// The rings, bars and figures move to a new reading on a spring without bounce (`.smooth`, critically damped, where
/// they had `.snappy`'s): a ring that overshoots shows for a moment a share that was never read.
struct Ring: View {
    var share: Double
    var level: Level?

    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.1), lineWidth: 5)
            Circle().trim(from: 0, to: min(max(share, 0), 1))
                .stroke(level.fill, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.smooth(duration: 0.3), value: share)
        }
        .frame(width: 32, height: 32)
        .padding(.trailing, 3)
    }
}

/// One reading over the last three hours, a point a minute. The line breaks where the helper has no
/// points: the Mac slept, or the helper started after the graph does. Points older than the graph's three hours are
/// left out, from its scale too: a helper before 0.4.7 kept its last 180 points whatever their age, and after a sleep
/// an old peak set the scale, flattening the three hours along the bottom, while the old points were drawn left of the
/// axis, over its labels (2026-12-23).
struct Trend: View {
    var title: String
    var points: [(at: Date, value: Double)]
    var until: Date                     // the helper's clock, where the graph ends
    var top: Double?                    // the top of the scale, for a reading that has one
    var label: (Double) -> String
    var speed = false                   // bytes a second: the scale's labels all in the unit its top calls for
    @State private var pointed: Date?

    init(title: String, points: [(at: Date, value: Double)], until: Date, top: Double? = nil, label: @escaping (Double) -> String, speed: Bool = false) {
        let start = until.addingTimeInterval(-3 * 3600)
        self.title = title
        self.points = points.filter { $0.at >= start && $0.at <= until }
        self.until = until
        self.top = top
        self.label = label
        self.speed = speed
    }

    /// Each point with the number of the unbroken line it belongs to: a point more than two and a half
    /// minutes after the one before starts a new line.
    private var runs: [(at: Date, value: Double, run: Int)] {
        var run = 0
        return points.enumerated().map { index, point in
            if index > 0, point.at.timeIntervalSince(points[index - 1].at) > 150 { run += 1 }
            return (point.at, point.value, run)
        }
    }

    /// The top of the scale and the step between its lines: a reading's own top in halves, else a round number over the
    /// highest point, so the highest line is at the top and nothing pokes above it (12.3 MB/s gets lines at 5, 10, 15).
    /// A speed's scale goes to 10 KB/s at least: from 1 KB/s, a quiet Mac's lines read "0, 0 KB/s, 1 KB/s", the middle
    /// one being 0.5 (2026-12-23), and a few hundred bytes of chatter filled the graph.
    private var scale: (top: Double, step: Double) {
        if let top { return (top, top / 2) }
        let highest = max(points.map(\.value).max() ?? 0, 10_000)
        let rough = highest / 3
        let magnitude = pow(10, floor(log10(rough)))
        let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= rough } ?? rough
        return (step * ceil(highest / step), step)
    }

    /// A line's label. On a speed graph all of them are in the unit of the top, and the bottom one is plain 0.
    private func axis(_ value: Double) -> String {
        guard speed else { return label(value) }
        if value == 0 { return "0" }
        guard scale.top >= 1_000_000 else {
            let kilobytes = value / 1000
            return String(format: kilobytes == kilobytes.rounded() ? "%.0f KB/s" : "%.1f KB/s", kilobytes)
        }
        let megabytes = value / 1_000_000
        return String(format: megabytes == megabytes.rounded() ? "%.0f MB/s" : "%.1f MB/s", megabytes)
    }

    var body: some View {
        let shown = pointed.flatMap { at in points.min { abs($0.at.timeIntervalSince(at)) < abs($1.at.timeIntervalSince(at)) } }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                if let shown { Text("\(shown.at.formatted(date: .omitted, time: .shortened)) · \(label(shown.value))").monospacedDigit() }
            }
            .font(.subheadline).foregroundStyle(.secondary)
            Chart {
                ForEach(runs, id: \.at) { point in
                    AreaMark(x: .value("Time", point.at), y: .value(title, point.value), series: .value("Line", point.run), stacking: .unstacked)
                        .foregroundStyle(Color.primary.opacity(0.08))
                    LineMark(x: .value("Time", point.at), y: .value(title, point.value), series: .value("Line", point.run))
                        .foregroundStyle(Color.primary.opacity(0.55)).lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                }
                if let shown {
                    RuleMark(x: .value("Time", shown.at)).foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("Time", shown.at), y: .value(title, shown.value)).symbolSize(36).foregroundStyle(Color.primary)
                }
            }
            .chartXScale(domain: until.addingTimeInterval(-3 * 3600)...until)
            .chartYScale(domain: 0...scale.top)
            .chartXAxis { AxisMarks(values: .stride(by: .hour)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.hour()) } }
            .chartYAxis {
                AxisMarks(values: .stride(by: scale.step)) { mark in
                    AxisGridLine()
                    // Labels of one width on every speed graph, so Download's and Upload's plots line up side by side.
                    AxisValueLabel { if let value = mark.as(Double.self) { Text(axis(value)).frame(minWidth: speed ? 58 : 0, alignment: .leading) } }
                }
            }
            .chartOverlay { chart in
                GeometryReader { space in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let place) = phase, let plot = chart.plotFrame {
                                pointed = chart.value(atX: place.x - space[plot].origin.x, as: Date.self)
                            } else {
                                pointed = nil
                            }
                        }
                }
            }
            .frame(height: 96)
        }
        .tile()
    }
}

struct Bar: View {
    var share: Double
    var level: Level?

    var body: some View {
        Capsule().fill(.primary.opacity(0.1)).frame(height: 6)
            .overlay(alignment: .leading) {
                GeometryReader { space in
                    Capsule().fill(level.fill).frame(width: space.size.width * min(max(share, 0), 1))
                }
            }
            .animation(.smooth(duration: 0.3), value: share)
    }
}

/// One drive: how much is free, and a bar of how full it is, orange under the limit that puts a drive among the warnings.
struct Drive: View {
    var disk: Status.Disk
    var low: Bool
    var compact = false         // on a card: one line and the bar
    var note: String?           // a line under the bar; "" keeps the line and leaves it empty
    var symbol: String?         // its icon, in place of the one its name and note choose

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if compact {
                HStack {
                    Text(disk.name).lineLimit(1)
                    Spacer(minLength: 12)
                    // A low drive's share free beside its space: m5-macbook's 34 GB in orange beside mini's 33 GB in grey
                    // looked like a mistake until the 3% and the 13% were said (2026-12-23).
                    Text("\(freeSpace(disk.freeGb)) free" + (low ? " (\(disk.freeShare))" : "")).foregroundStyle(.secondary).lineLimit(1)
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: symbol ?? (note?.isEmpty == false ? "clock.arrow.circlepath" : disk.name == "Macintosh HD" ? "internaldrive" : "externaldrive"))
                        .imageScale(.small).frame(width: 16)
                    Text(disk.name).lineLimit(1)
                }
                .font(.subheadline).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(freeSpace(disk.freeGb)).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                    Text("free of \(gigabytes(disk.totalGb))").foregroundStyle(.secondary)
                }
            }
            Bar(share: disk.totalGb > 0 ? 1 - disk.freeGb / disk.totalGb : 0, level: low ? .warn : nil)
            if let note { Text(note.isEmpty ? " " : note).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

/// Names with their values beside them, the values free to wrap: for readings too long for a row.
/// Tiles that share the width in one row while each can have `minimum`, and wrap at `minimum` past that: two drives
/// fill the row, not two thirds of it with an empty slot at the end.
struct Spread<Content: View>: View {
    var minimum: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(subviews: content) { $0.frame(minWidth: minimum, idealWidth: minimum, maxWidth: .infinity) }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 12)], alignment: .leading, spacing: 12) { content }
        }
    }
}

struct Facts: View {
    var rows: [Row]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
            ForEach(rows, id: \.title) { row in
                GridRow {
                    // The label in the text's colour and the value in grey at the right, as in every other box.
                    // Each with the row's note as its tooltip, as in the menu: Busiest per core, Syncthing's devices.
                    Text(row.title).help(row.note ?? "")
                    Text(row.value).textSelection(.enabled).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .help(row.note ?? "")
                }
            }
        }
    }
}

/// The menu's rows drawn in the window: a dot or an action's icon, the title, the value at the
/// right. A row with an action is a button. A long name is cut to one line and shown whole in the
/// tooltip. `sideBySide` sets many short rows in as many columns as fit.
struct Rows: View {
    var rows: [Row]
    var sideBySide = false
    var hidden = false          // warnings hidden until they are fixed: each offers Show Again in place of its ×

    var body: some View {
        if sideBySide {
            // What has a state stands side by side, under the heading it came under (each Mac's containers under its name,
            // where several Macs have some: the headings went below the grid, away from their rows); what can be done
            // about it goes underneath, across the whole width.
            let rest = rows.filter { $0.dot == nil && !$0.isSeparator && !$0.isHeader }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(sections(rows).enumerated()), id: \.offset) { _, section in
                    if let header = section.header { each([header]) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 0) {
                        each(section.rows)
                    }
                }
                if !rest.isEmpty {
                    Divider().padding(.vertical, 6)
                    each(rest)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) { each(rows) }
        }
    }

    /// The rows with a status dot, in runs under the heading before each; a heading with none under it is left out.
    private func sections(_ rows: [Row]) -> [(header: Row?, rows: [Row])] {
        var runs: [(header: Row?, rows: [Row])] = [(nil, [])]
        for row in rows {
            if row.isHeader { runs.append((row, [])) } else if row.dot != nil { runs[runs.count - 1].rows.append(row) }
        }
        return runs.filter { !$0.rows.isEmpty }
    }

    private func each(_ rows: [Row]) -> some View {
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
            if row.isSeparator {
                Divider().padding(.vertical, 6)
            } else if row.isHeader {
                Text(row.title).font(.subheadline).foregroundStyle(.secondary).padding(.top, 10).padding(.bottom, 2)
            } else {
                RowLine(row: row, sideBySide: sideBySide, hidden: hidden)
            }
        }
    }
}

/// One row. What else can be done to it (restart a container, show its logs) is in the "…" menu at
/// its end, and on right-click; clicking the row itself opens it, where it opens something.
struct RowLine: View {
    var row: Row
    var sideBySide: Bool
    var hidden = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            if let action = row.action {
                Button { carryOut(action) } label: { line }.buttonStyle(Pressable(outset: 6))
            } else {
                line
            }
            // What puts a warning right, at its end: Back Up Now on a late backup.
            ForEach(row.fixes, id: \.title) { Act(row: $0).controlSize(.small) }
            if let key = row.notice {
                if hidden {
                    Button("Show Again") { carryOut(.unhide(key)) }.controlSize(.small)
                } else {
                    // On the row under the pointer only, so a list of warnings is not a column of ×s. Still there for VoiceOver.
                    Button { carryOut(.hide(key, level: row.level ?? .warn, until: nil)) } label: {
                        Image(systemName: "xmark.circle.fill").imageScale(.medium)
                    }
                    .buttonStyle(.plain).foregroundStyle(.tertiary)
                    .opacity(hovered ? 1 : 0)
                    .help("Hide until it's fixed")
                    .accessibilityLabel("Hide \(row.title) until it's fixed")
                }
            }
            if !row.extras.isEmpty {
                Menu { extras } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .opacity(0.45)        // a menu's label takes no colour of its own
                    .accessibilityLabel("Actions for \(row.title)")
            }
        }
        .onHover { hovered = $0 }
        .contextMenu {
            extras
            hiding
        }
    }

    @ViewBuilder private var extras: some View {
        if let action = row.action, case .open = action {
            Button("Open in Browser") { carryOut(action) }
            // What changes the thing apart from what only looks at it (Restart was next to Open in Browser).
            if !row.extras.isEmpty { Divider() }
        }
        ForEach(row.extras, id: \.title) { extra in
            Button(extra.title) { extra.action.map(carryOut) }
        }
    }

    /// A warning's ways to be hidden, or shown again: until it is fixed (the ×), or for a day or a week.
    @ViewBuilder private var hiding: some View {
        if let key = row.notice {
            if hidden {
                Button("Show Again") { carryOut(.unhide(key)) }
            } else {
                let level = row.level ?? .warn
                Button("Hide Until Fixed") { carryOut(.hide(key, level: level, until: nil)) }
                Button("Hide for a Day") { carryOut(.hide(key, level: level, until: Date().addingTimeInterval(86400))) }
                Button("Hide for a Week") { carryOut(.hide(key, level: level, until: Date().addingTimeInterval(7 * 86400))) }
            }
        }
    }

    private var line: some View {
        HStack(spacing: 8) {
            if let dot = row.dot {
                Dot(level: dot)
            } else if let action = row.action {
                Image(systemName: row.symbol ?? action.symbol).foregroundStyle(.secondary)
            }
            Text(row.title).lineLimit(1)
            Spacer(minLength: 4)
            // A container shows its port, not its Mac's whole address, which the tooltip has. Side by side, a row
            // with nothing to show and no menu of its own gets an arrow to say that it opens something.
            if row.value.isEmpty {
                if sideBySide, row.action != nil, row.extras.isEmpty { Image(systemName: "arrow.up.forward").imageScale(.small).foregroundStyle(.tertiary) }
            } else {
                // At full strength while its Mac is asked again (the menu greys it): the Mac's dot spins.
                Text(row.value).lineLimit(1)
                    .foregroundStyle(row.level == .bad || row.level == .warn ? row.level!.color : .secondary)
                    .rolling(row.value)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        // Each part once: a container's port is already in its address in the note.
        .help([row.title, row.note?.contains(row.value) == true ? "" : row.value, row.note ?? ""]
            .reduce(into: [String]()) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }.joined(separator: "\n"))
    }
}

/// Lays its views out in a line and starts a new line when the next one does not fit.
struct Flow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let last = place(subviews, in: width).last
        return CGSize(width: proposal.width ?? (last.map { $0.maxX } ?? 0), height: last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, place(subviews, in: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
        }
    }

    private func place(_ subviews: Subviews, in width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += lineHeight + spacing; lineHeight = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}
