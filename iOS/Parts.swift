// The pieces the screens are built from: dots, rings, grouped panels and rows.

import SwiftUI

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
    var body: some View { Circle().fill(level.color).frame(width: 8, height: 8) }
}

/// Cards and buttons give slightly when pressed, so a tap is felt to land. With Reduce Motion they dim instead.
struct Pressable: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
            .animation(.spring(duration: 0.2, bounce: 0), value: configuration.isPressed)
    }
}

/// A share of something as a ring with its percentage inside. It moves to a new value, which explains the change.
struct Gauge: View {
    var title: String
    var percent: Double
    var tint: Color = .accentColor
    var size: CGFloat = 52

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: size / 9)
                Circle()
                    .trim(from: 0, to: min(max(percent / 100, 0), 1))
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 9, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(percent.rounded()))%")
                    .font(.system(size: size * 0.26, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: percent))
            }
            .frame(width: size, height: size)
            .animation(.snappy(duration: 0.3), value: percent)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(Int(percent.rounded())) percent")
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

/// A titled group of rows on a rounded panel, as in Settings.
struct Panel<Content: View>: View {
    var title: String
    var value: String = ""
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text(value)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 16)
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider().padding(.leading, 16) }
                        row
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }
}

/// One line of a panel: a title and its value, coloured when it is worth a look.
struct Line: View {
    var title: String
    var value: String = ""
    var level: Level? = nil
    var dot: Level? = nil

    var body: some View {
        HStack(spacing: 10) {
            if let dot { Dot(level: dot) }
            Text(title).lineLimit(1)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(level == .warn || level == .bad ? level!.color : .secondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
    }
}

extension Line {
    init(_ row: Row) {
        self.init(title: row.title, value: row.value, level: row.level, dot: row.dot)
    }
}
