// The pieces the screens are built from: pictures, icons, dots, rings, grouped panels and rows.
//
// Colour has one meaning each: the accent for a reading, orange for worth a look, red for wrong, green
// for a Mac that is well. The icon tiles beside rows, as in Settings, take their colours from the rest
// (blue, indigo, purple, teal, cyan, pink, brown, grey) so they never read as a state.

import SwiftUI

/// The corner of every card and panel, close to the system's grouped lists on iOS 26.
let cardRadius: CGFloat = 24

extension Level {
    var color: Color {
        switch self {
        case .ok: .green
        case .warn: .orange
        case .bad: .red
        case .off: .gray
        }
    }
}

struct Dot: View {
    var level: Level
    var body: some View {
        Circle().fill(level.color).frame(width: 8, height: 8)
            .animation(.easeOut(duration: 0.2), value: level)
    }
}

/// One state giving way to another, as from waiting to an answer, fades through a slight blur, so it reads
/// as one thing changing rather than two things swapping.
struct Unblur: ViewModifier {
    var amount: Double
    func body(content: Content) -> some View { content.blur(radius: amount * 3).opacity(1 - amount) }
}

extension AnyTransition {
    static var unblur: AnyTransition { .modifier(active: Unblur(amount: 1), identity: Unblur(amount: 0)) }
}

/// Cards and buttons give slightly when pressed, so a tap is felt to land. With Reduce Motion they dim instead.
/// A full-width card gives less, since 3% of its width is more movement than a press needs.
struct Pressable: ButtonStyle {
    var scale = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
            .animation(.spring(duration: 0.2, bounce: 0), value: configuration.isPressed)
    }
}

/// A row in a panel highlights when pressed, at once, as rows in the system's lists do.
struct RowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .background(configuration.isPressed ? Color(.systemFill) : .clear)
    }
}

/// A share of something as a ring with its percentage inside. It fills from empty the first time it is
/// shown and moves to each new value, which explains the change. A hot one is orange, title and all, so the
/// colour comes with its reason.
struct Gauge: View {
    var title: String
    var percent: Double
    var hot = false
    var size: CGFloat = 52
    @State private var shown: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let large = size >= 72
        let value = shown ?? 0
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: size / 9)
                Circle()
                    .trim(from: 0, to: min(max(value / 100, 0), 1))
                    .stroke(hot ? Color.orange : .accentColor, style: StrokeStyle(lineWidth: size / 9, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(value.rounded()))%")
                    .font(.system(size: size * 0.26, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: value))
            }
            .frame(width: size, height: size)
            .onAppear {
                guard shown == nil else { return }
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { shown = percent }
            }
            .onChange(of: percent) { _, new in withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { shown = new } }
            Text(title)
                .font(large ? .footnote : .caption)
                .foregroundStyle(hot ? Color.orange : large ? .primary : .secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(Int(percent.rounded())) percent")
    }
}

/// A share as a number over a thin bar, with what it is under them: the card's compact ring. It fills from
/// empty the first time it is shown and moves to each new value; a hot one is orange, title and all.
struct Meter: View {
    var value: String
    var title: String
    var symbol: String
    var share: Double
    var hot = false
    @State private var shown: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            GeometryReader { geometry in
                Capsule().fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule().fill(hot ? Color.orange : .accentColor)
                            .frame(width: geometry.size.width * min(max(shown ?? 0, 0), 1))
                    }
            }
            .frame(height: 4)
            Label(title, systemImage: symbol)
                .font(.caption)
                .labelStyle(Tight())
                .foregroundStyle(hot ? Color.orange : .secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            guard shown == nil else { return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { shown = share }
        }
        .onChange(of: share) { _, new in withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { shown = new } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

/// How full the drive closest to full is: its name, what is free and a bar of what is used.
struct DriveBar: View {
    var disk: Status.Disk
    var low: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(disk.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 8)
                Text("\(gigabytes(disk.freeGb)) free").font(.subheadline).monospacedDigit().foregroundStyle(low ? .orange : .secondary)
            }
            GeometryReader { geometry in
                Capsule().fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule().fill(low ? Color.orange : .accentColor)
                            .frame(width: geometry.size.width * min(max(1 - disk.freeGb / max(disk.totalGb, 1), 0), 1))
                    }
            }
            .frame(height: 6)
        }
    }
}

/// The fullest drive that is not a backup drive, which fills up by design.
func tightest(_ status: Status) -> Status.Disk? {
    (status.disks.items ?? [])
        .filter { status.timeMachine.destinations?.contains($0.name) != true }
        .min { $0.freeGb / max($0.totalGb, 1) < $1.freeGb / max($1.totalGb, 1) }
}

/// Whether `problem` is the low-drive warning for the drive `tightest` picks, which its ring or bar already shows.
func shows(_ status: Status, _ problem: Problem) -> Bool {
    guard let disk = tightest(status) else { return false }
    return problem.detail == "\(disk.name) \(gigabytes(disk.freeGb)) free"
}

/// A group's title above its panel, in the sentence case of iOS 26's lists.
struct PanelTitle: View {
    var title: String
    var symbol: String? = nil
    var value = ""

    var body: some View {
        HStack {
            if let symbol {
                Label(title, systemImage: symbol).labelStyle(Tight()).fontWeight(.semibold)
            } else {
                Text(title).fontWeight(.semibold)
            }
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
    }
}

/// A titled group of rows on a rounded panel, as in Settings.
struct Panel<Content: View>: View {
    var title: String
    var symbol: String? = nil
    var value: String = ""
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelTitle(title: title, symbol: symbol, value: value)
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider().padding(.leading, 16) }
                        row
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        }
    }
}

/// One line of a panel: a title and its value, coloured when it is worth a look. One that opens
/// something elsewhere ends in an arrow.
struct Line: View {
    var title: String
    var value: String = ""
    var level: Level? = nil
    var dot: Level? = nil
    var opens = false
    var note: String? = nil        // a second line under the title, such as which Mac a container is on
    var icon: Icon? = nil          // a tile before the title, as in Settings
    var service: String? = nil     // or the symbol of the container it names

    var body: some View {
        HStack(spacing: 12) {
            if let icon { IconTile(icon: icon) }
            if let service { ServiceIcon(name: service, size: 28) }
            if let dot, icon == nil, service == nil { Dot(level: dot) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(level == .warn || level == .bad ? level!.color : .secondary)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
            if opens {
                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// A Mac's own warning, in its colour, as a sentence.
struct ProblemLabel: View {
    var problem: Problem

    var body: some View {
        Label(problem.detail.prefix(1).uppercased() + problem.detail.dropFirst(),
              systemImage: problem.level == .bad ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
            .font(.footnote.weight(.medium))
            .foregroundStyle(problem.level.color)
    }
}

extension Line {
    init(_ row: Row, icon: Icon? = nil) {
        self.init(title: row.title, value: row.value, level: row.level, dot: row.dot, icon: icon ?? Icon(row: row.title))
    }
}

/// A Label whose icon sits close to its words, for small captions and titles.
struct Tight: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

/// A symbol and the colour of its tile.
struct Icon {
    var symbol: String
    var color: Color

    /// The icon for one of the readings' rows, by its title; none for a row it does not know.
    init?(row title: String) {
        switch title {
        case "Battery": (symbol, color) = ("battery.75percent", .gray)
        case "Power": (symbol, color) = ("bolt.fill", .indigo)
        case "Fans": (symbol, color) = ("fan.fill", .teal)
        case "CPU": (symbol, color) = ("cpu", .blue)
        case "Memory", "Swap": (symbol, color) = ("memorychip", .purple)
        case "Network": (symbol, color) = ("network", .blue)
        case "Busiest": (symbol, color) = ("flame.fill", .pink)
        case "Kept awake by": (symbol, color) = ("cup.and.saucer.fill", .brown)
        case "Sleeps when idle": (symbol, color) = ("moon.fill", .indigo)
        case "Fan profile": (symbol, color) = ("wind", .teal)
        case "Last backup": (symbol, color) = ("clock.arrow.trianglehead.counterclockwise.rotate.90", .gray)
        default: return nil
        }
    }

    init(_ symbol: String, _ color: Color) { self.symbol = symbol; self.color = color }
}

/// A white symbol on a small rounded square of colour, as Settings marks its rows.
struct IconTile: View {
    var icon: Icon
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: icon.symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(icon.color.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

/// A Mac's picture on a tile, with its status dot on the corner. One that does not answer is drawn faint.
struct MacPicture: View {
    var model: String?
    var level: Level
    var size: CGFloat = 44
    var faint = false

    var body: some View {
        Image(systemName: symbol(model))
            .font(.system(size: size * 0.46, weight: .regular))
            .foregroundStyle(faint ? .secondary : .primary)
            .frame(width: size, height: size)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                Circle().fill(level.color)
                    .frame(width: size * 0.26, height: size * 0.26)
                    .padding(2)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    .offset(x: 3, y: 3)
                    .animation(.easeOut(duration: 0.2), value: level)
            }
            .accessibilityHidden(true)
    }
}

/// A service's own icon, as its web page declares it, or a symbol for what it is until then and when it has none.
struct ServiceIcon: View {
    var name: String
    var url: URL?
    var size: CGFloat = 22
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .transition(.opacity)
            } else {
                Image(systemName: serviceSymbol(name))
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            }
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: url) { if let url { image = await Favicons.shared.icon(for: url) } }
        .accessibilityHidden(true)
    }
}

/// A symbol for a service by its name, for the ones commonly run on a home server; a globe for the rest.
func serviceSymbol(_ name: String) -> String {
    let name = name.lowercased()
    let known: [(String, String)] = [
        ("audiobook", "headphones"), ("immich", "photo.on.rectangle.angled"), ("photo", "photo.on.rectangle.angled"),
        ("jellyfin", "play.tv"), ("plex", "play.tv"), ("emby", "play.tv"), ("radarr", "film"), ("sonarr", "tv"),
        ("lidarr", "music.note"), ("readarr", "book"), ("prowlarr", "magnifyingglass"), ("seerr", "star.bubble"),
        ("torrent", "arrow.down.circle"), ("transmission", "arrow.down.circle"), ("gluetun", "lock.shield"),
        ("byparr", "shield.lefthalf.filled"), ("flaresolverr", "shield.lefthalf.filled"), ("shelf", "books.vertical"),
        ("home", "house"), ("grafana", "chart.xyaxis.line"), ("postgres", "cylinder.split.1x2"), ("redis", "cylinder.split.1x2"),
        ("nextcloud", "cloud"), ("docker", "shippingbox"), ("pihole", "network.badge.shield.half.filled"), ("adguard", "network.badge.shield.half.filled"),
    ]
    return known.first { name.contains($0.0) }?.1 ?? "globe"
}

/// Each service's icon, looked for once a launch: the icons its page links to, the largest kind first, then
/// /favicon.ico. SVG icons are passed over, since UIImage cannot draw them.
final class Favicons {
    static let shared = Favicons()
    private var found: [URL: UIImage?] = [:]

    func icon(for page: URL) async -> UIImage? {
        if let known = found[page] { return known }
        let image = await Self.look(page)
        found[page] = .some(image)
        return image
    }

    nonisolated private static func look(_ page: URL) async -> UIImage? {
        var candidates: [URL] = []
        if let (data, response) = try? await fetch(page), let html = String(data: data, encoding: .utf8) {
            let base = response.url ?? page        // after a redirect to a sign-in page, which has the icons too
            for tag in html.matches(of: /<link\b[^>]*>/.ignoresCase()).map({ String($0.0) }) {
                guard let rel = attribute("rel", in: tag)?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
                      let href = attribute("href", in: tag), !href.lowercased().contains(".svg"),
                      let url = URL(string: href, relativeTo: base) else { continue }
                if rel.contains("apple-touch-icon") { candidates.insert(url, at: 0) } else { candidates.append(url) }
            }
        }
        candidates += [URL(string: "/favicon.ico", relativeTo: page)].compactMap { $0 }
        for url in candidates {
            if let (data, response) = try? await fetch(url), (response as? HTTPURLResponse)?.statusCode == 200,
               let image = UIImage(data: data) { return image }
        }
        return nil
    }

    nonisolated private static func fetch(_ url: URL) async throws -> (Data, URLResponse) {
        try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 4))
    }

    nonisolated private static func attribute(_ name: String, in tag: String) -> String? {
        guard let regex = try? Regex("\(name)\\s*=\\s*[\"']([^\"']*)[\"']").ignoresCase(),
              let value = tag.firstMatch(of: regex)?.output[1].substring else { return nil }
        return String(value)
    }
}
