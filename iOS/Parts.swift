// The pieces the screens are built from: a Mac's picture, a line of history, grouped panels and rows, and
// each service's icon.
//
// The screens are the system's own: its grouped backgrounds, text styles and colours, light and dark. What
// is drawn is the Mac itself, as Apple pictures it, and its history. Colour has one meaning each: the tint
// for a reading, orange for worth a look, red for wrong. A Mac that is well shows neither.

import Charts
import SwiftUI

/// The corner of every card and panel.
let cardRadius: CGFloat = 26

extension View {
    /// What every card and panel sits on, cut to its corners so a chart can run to its edges.
    func surface() -> some View {
        background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
    }
}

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

/// A small spinner beside a machine's name while it has been asked again and has not answered, shown only after half a
/// second, so an answer that comes straight back changes the numbers and nothing else. In place of the card at half
/// strength, which turned its orange and red warnings grey (2026-12-23).
struct Asking: View {
    var asking: Bool
    @State private var shown = false

    var body: some View {
        ProgressView().controlSize(.mini)
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: shown)
            .task(id: asking) {
                guard asking else { shown = false; return }
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { shown = true }
            }
            .accessibilityHidden(true)
    }
}

/// A Mac's picture: the one macOS draws for its model and case colour, which its helper sends and the phone
/// keeps, so a Mac that is off still has it. Until it arrives, and from a helper before 0.3.3, the symbol for
/// its kind. A Mac that does not answer is grey and faint.
struct Picture: View {
    var mac: Mac
    var width: CGFloat
    var off = false
    @State private var loaded: UIImage?
    @State private var attempt = 0
    /// The pictures loaded since the app opened, so a Mac that stops answering keeps its own.
    private static var kept: [URL: UIImage] = [:]
    private var image: UIImage? { loaded ?? mac.picture.flatMap { Self.kept[$0] } }

    var body: some View {
        // Asked through helperSession, as the Mac's status is, so it comes across Fleet's own Tailscale too. A Linux machine
        // has Fleet's own drawing: a Pi's board, or a rack server (iOS/icon/server.svg), and nothing to ask for.
        Group {
            if !mac.isMac {
                Image(mac.isPi ? "RaspberryPi" : mac.isWindows ? "Desktop" : "Server").resizable().interpolation(.high).scaledToFit()
            } else if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: symbol(mac.model)).font(.system(size: width * 0.44, weight: .light)).foregroundStyle(.tertiary)
            }
        }
        .task(id: "\(mac.picture?.absoluteString ?? "")#\(attempt)") {
            guard mac.isMac, image == nil, let url = mac.picture,
                  let (data, response) = try? await helperSession(for: url).data(for: URLRequest(url: url, timeoutInterval: 6)),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            loaded = UIImage(data: data)
            if let loaded { Self.kept[url] = loaded }
        }
        // A picture that did not load is asked for again when its Mac next answers.
        .onChange(of: mac.status?.time) { if image == nil { attempt += 1 } }
        // The picture is square with the Mac across its middle: the frame leaves out the empty top and bottom.
        .frame(width: width, height: width * 0.72)
        .clipped()
        .grayscale(off ? 1 : 0)
        .opacity(off ? 0.5 : 1)
        .accessibilityHidden(true)
    }
}

/// One reading over the helper's last three hours, a point a minute, as a line with no axes: its shape. A share
/// is on a fixed 0 to 100%, so a quiet Mac draws a low line, lifted off the bottom edge so zero is not cut.
struct Trend: View {
    var points: [[Double]]
    var column = 1
    var top: Double = 100
    var hot = false

    var body: some View {
        Chart(points, id: \.[0]) { point in
            LineMark(x: .value("Time", Date(timeIntervalSince1970: point[0])), y: .value("Reading", point[column]))
                .foregroundStyle(hot ? Color.orange : .accentColor)
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
        .chartYScale(domain: -max(top, 1) * 0.04...max(top, 1))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .accessibilityHidden(true)
    }
}

/// A reading with its unit after the last space set smaller and quieter, so the number reads first: "663 GB".
/// One with no unit ("25%") stays whole.
func reading(_ value: String, unit: Font, hot: Bool = false) -> Text {
    guard let space = value.lastIndex(of: " ") else { return Text(value) }
    let quiet = hot ? Color.orange : .secondary
    // A network figure leads with its direction, as quiet as its unit.
    let lead = value.hasPrefix("↓ ") ? "↓ " : ""
    let number = value[..<space].dropFirst(lead.count)
    return Text("\(Text(lead).foregroundStyle(quiet))\(Text(number))\(Text(value[space...]).font(unit).foregroundStyle(quiet))")
}

/// The helper's history as the charts take it: points with all five readings (time, CPU, memory, down, up), from the
/// three hours up to its status. A helper before 0.4.7 keeps its last 180 points whatever their age, so after a sleep it
/// sends points from before it too: drawn as the last three hours, an old peak set the scale and flattened them.
func history(_ status: Status) -> [[Double]] {
    let points = status.history?.points?.filter { $0.count == 5 } ?? []
    guard let until = status.time?.timeIntervalSince1970 ?? points.last?[0] else { return [] }
    return points.filter { $0[0] >= until - 3 * 3600 && $0[0] <= until }
}

/// An item of a list with an id of its own, for a list whose items can say the same (two downloads of one name, two
/// warnings alike): keyed by what they say alone they shared a row, and keyed by place a row that went handed its
/// place to the next, whose words then changed in it.
struct Keyed<Item>: Identifiable {
    var id: String
    var item: Item
}

/// Each item with an id from what it says, numbered from the second that says the same ("name #2").
func keyed<Item>(_ items: [Item], by name: (Item) -> String) -> [Keyed<Item>] {
    var seen: [String: Int] = [:]
    return items.map { item in
        let said = name(item)
        seen[said, default: 0] += 1
        let count = seen[said] ?? 1
        return Keyed(id: count == 1 ? said : "\(said) #\(count)", item: item)
    }
}

/// Cards give slightly when pressed, so a tap is felt to land. With Reduce Motion they dim instead.
struct Pressable: ButtonStyle {
    var scale = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
            .animation(.spring(duration: 0.18, bounce: 0), value: configuration.isPressed)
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

/// The fullest drive that is not a backup drive, which fills up by design.
func tightest(_ status: Status) -> Status.Disk? {
    (status.disks.items ?? [])
        .filter { status.timeMachine.destinations?.contains($0.name) != true }
        .min { $0.freeGb / max($0.totalGb, 1) < $1.freeGb / max($1.totalGb, 1) }
}

/// A group's title above its panel.
struct PanelTitle: View {
    var title: String
    var value = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title2.bold())
            Spacer()
            Text(value).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

/// A group of rows on a rounded panel, as in Settings, under its title when it has one. Each row keeps the id it came
/// with, so a row that goes takes its own place with it, where its rows come with ids of their own.
struct Panel<Content: View>: View {
    var title: String? = nil
    var value: String = ""
    var inset: CGFloat = 16        // where the lines between rows start: under the text, past a row's icon
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title { PanelTitle(title: title, value: value) }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().padding(.leading, inset) }
                        row
                    }
                }
            }
            .surface()
        }
    }
}

/// One line of a panel: a title and its value, coloured when it is worth a look.
struct Line: View {
    var title: String
    var value: String = ""
    var level: Level? = nil
    var note: String? = nil        // a second line under the title, such as which Mac a container is on
    var service: String? = nil     // the container it names, for its icon

    var body: some View {
        HStack(spacing: 12) {
            if let service { ServiceIcon(name: service, size: 28) }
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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

extension Line {
    init(_ row: Row) { self.init(title: row.title, value: row.value, level: row.level) }
}

/// A Mac's own warning, in its colour, as a sentence; with `noted`, where there is room, why under it, where that is known
/// (the Pi's notifications not going out).
struct ProblemLabel: View {
    var problem: Problem
    var noted = false

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(problem.whole.prefix(1).uppercased() + problem.whole.dropFirst())
                if noted, let note = problem.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        } icon: {
            Image(systemName: problem.level == .bad ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(problem.level.color)
    }
}

/// A service's own icon, as its web page declares it, or a symbol for what it is until then and when it has none.
/// A logo big enough fills its tile, as an app's icon does; a small one (a 32-pixel favicon) sits on a white tile
/// at a size it stays sharp at; a symbol sits on a grey one.
struct ServiceIcon: View {
    var name: String
    var url: URL?
    var size: CGFloat = 22
    var symbol: String? = nil       // in place of the one its name suggests, for what is not a service (a shelf of downloads)
    @State private var image: UIImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        let image = self.image ?? url.flatMap(Favicons.shared.known)
        Group {
            if let image {
                if image.size.width * image.scale >= size * displayScale * 0.75 {
                    Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
                } else {
                    Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                        .frame(width: size * 0.62, height: size * 0.62)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.white)
                }
            } else {
                Image(systemName: symbol ?? serviceSymbol(name))
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.tertiarySystemFill))
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: url) { if let url { self.image = await Favicons.shared.icon(for: url) } }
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

    /// The icon already found for a page, so a view can draw it from its first frame.
    func known(_ page: URL) -> UIImage? { found[page] ?? nil }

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
        try await helperSession(for: url).data(for: URLRequest(url: url, timeoutInterval: 4))
    }

    nonisolated private static func attribute(_ name: String, in tag: String) -> String? {
        guard let regex = try? Regex("\(name)\\s*=\\s*[\"']([^\"']*)[\"']").ignoresCase(),
              let value = tag.firstMatch(of: regex)?.output[1].substring else { return nil }
        return String(value)
    }
}
