// A Markdown file as it reads, for the file previews: headings, paragraphs, lists, quotes, code blocks (in color) and
// tables. The system reads the Markdown (AttributedString's own parser, GitHub's flavour); each block it finds is
// drawn here in GitHub's light or dark look. Links open in Safari. Pictures show by their description.

import SwiftUI

/// A block of the file: what it is, and its text with the inline styles (bold, code, links) in it.
nonisolated struct MarkdownBlock: Identifiable, Sendable {
    enum Kind: Sendable {
        case paragraph
        case heading(Int)
        case code(language: String?, text: String)
        case rule
        case item(marker: String?, ordered: Bool)
        case table(rows: [[AttributedString]], header: Bool)
    }

    var id: Int
    var kind: Kind
    var text: AttributedString
    var depth = 0           // lists it is in
    var quoted = 0          // quotes it is in

    /// The file's blocks, in order. A paragraph in a list item, after its first, has no marker of its own; a table's
    /// cells are gathered into rows.
    @concurrent static func parse(_ source: String) async -> [MarkdownBlock] {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let document = try? AttributedString(markdown: source, options: options) else {
            return [MarkdownBlock(id: 0, kind: .paragraph, text: AttributedString(source))]
        }
        var blocks: [MarkdownBlock] = []
        var marked = Set<Int>()                     // list items whose marker is shown
        var table: (id: Int, rows: [Int: [Int: AttributedString]], header: Bool, depth: Int, quoted: Int)?
        func closeTable() {
            guard let open = table else { return }
            let rows = open.rows.keys.sorted().map { row in
                let cells = open.rows[row] ?? [:]
                return (0...(cells.keys.max() ?? 0)).map { cells[$0] ?? AttributedString() }
            }
            blocks.append(MarkdownBlock(id: blocks.count, kind: .table(rows: rows, header: open.header), text: AttributedString(),
                                        depth: open.depth, quoted: open.quoted))
            table = nil
        }
        for (intent, range) in document.runs[\.presentationIntent] {
            guard let intent else { continue }
            let text = AttributedString(document[range])
            // Innermost first.
            let components = intent.components
            let depth = components.filter { if case .orderedList = $0.kind { true } else if case .unorderedList = $0.kind { true } else { false } }.count
            let quoted = components.filter { if case .blockQuote = $0.kind { true } else { false } }.count
            if let tableComponent = components.first(where: { if case .table = $0.kind { true } else { false } }) {
                if table?.id != tableComponent.identity {
                    closeTable()
                    table = (tableComponent.identity, [:], false, depth, quoted)
                }
                var row = 0, column = 0
                for component in components {
                    switch component.kind {
                    case .tableHeaderRow: row = -1; table?.header = true
                    case .tableRow(let index): row = index
                    case .tableCell(let index): column = index
                    default: break
                    }
                }
                table?.rows[row, default: [:]][column] = text
                continue
            }
            closeTable()
            var kind = MarkdownBlock.Kind.paragraph
            for component in components {
                switch component.kind {
                case .header(let level): kind = .heading(level)
                case .codeBlock(let language): kind = .code(language: language, text: String(text.characters))
                case .thematicBreak: kind = .rule
                default: continue
                }
                break
            }
            if case .paragraph = kind, let item = components.first(where: { if case .listItem = $0.kind { true } else { false } }),
               case .listItem(let ordinal) = item.kind {
                let ordered = components.contains { if case .orderedList = $0.kind { true } else { false } }
                let first = marked.insert(item.identity).inserted
                let bullet = ["•", "◦", "▪"][min(max(depth - 1, 0), 2)]
                kind = .item(marker: first ? (ordered ? "\(ordinal)." : bullet) : nil, ordered: ordered)
            }
            blocks.append(MarkdownBlock(id: blocks.count, kind: kind, text: text, depth: depth, quoted: quoted))
        }
        closeTable()
        return blocks
    }
}

struct MarkdownView: View {
    var source: String
    @State private var blocks: [MarkdownBlock]?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ScrollView {
            if let blocks {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(blocks) { block in
                        MarkdownBlockView(block: block, dark: dark)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            } else {
                ProgressView().padding(.top, 60)
            }
        }
        .task(id: source) { blocks = await MarkdownBlock.parse(source) }
        .accessibilityIdentifier("markdown")
    }
}

private struct MarkdownBlockView: View {
    var block: MarkdownBlock
    var dark: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(0..<block.quoted, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5).fill(Self.line(dark)).frame(width: 3)
            }
            content
                .foregroundStyle(block.quoted > 0 ? AnyShapeStyle(Color(hex: dark ? 0x8b949e : 0x59636e)) : AnyShapeStyle(CodeColors.text(dark: dark)))
        }
        .padding(.leading, CGFloat(max(block.depth - 1, 0)) * 18)
    }

    @ViewBuilder private var content: some View {
        switch block.kind {
        case .heading(let level):
            VStack(alignment: .leading, spacing: 6) {
                Text(inline).font(Self.heading(level)).fontWeight(.semibold)
                if level <= 2 { Rectangle().fill(Self.line(dark)).frame(height: 1) }
            }
            .padding(.top, level <= 2 ? 10 : 4)
            .accessibilityAddTraits(.isHeader)
        case .paragraph:
            Text(inline).font(.callout)
        case .item(let marker, let ordered):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker ?? "").font(ordered ? .callout.monospacedDigit() : .callout)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 14, alignment: .trailing)
                Text(inline).font(.callout)
            }
        case .code(let language, let text):
            MarkdownCode(language: language, text: text, dark: dark)
        case .rule:
            Rectangle().fill(Self.line(dark)).frame(height: 2).padding(.vertical, 4)
        case .table(let rows, let header):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(styled(cell)).font(.footnote).fontWeight(header && index == 0 ? .semibold : .regular)
                            }
                        }
                        if header && index == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .padding(10)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Self.line(dark)))
            }
            .scrollIndicators(.hidden)
        }
    }

    private var inline: AttributedString { styled(block.text) }

    /// Inline code on its own grey, as GitHub shows it; bold, italics and links Text draws itself.
    private func styled(_ text: AttributedString) -> AttributedString {
        var text = text
        for (intent, range) in text.runs[\.inlinePresentationIntent] where intent?.contains(.code) == true {
            text[range].backgroundColor = dark ? Color(hex: 0x6e7681).opacity(0.4) : Color(hex: 0xafb8c1).opacity(0.3)
            text[range].font = .system(.footnote, design: .monospaced)
        }
        return text
    }

    static func line(_ dark: Bool) -> Color { Color(hex: dark ? 0x30363d : 0xd1d9e0) }

    static func heading(_ level: Int) -> Font {
        switch level {
        case 1: .title2
        case 2: .title3
        case 3: .headline
        default: .subheadline
        }
    }
}

/// A fenced code block: in color where it names its language, on GitHub's grey, scrolling sideways.
private struct MarkdownCode: View {
    var language: String?
    var text: String
    var dark: Bool
    @State private var lines: [CodeLine]?

    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines ?? plain) { line in
                    CodeRow(line: line, digits: 0, digit: 0, wrap: false, dark: dark)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .background(Color(hex: dark ? 0x151b23 : 0xf6f8fa), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: text) {
            guard let language = language?.split(separator: " ").first.map(String.init), !language.isEmpty,
                  let colored = await Highlighter.shared.lines(trimmed, language: language.lowercased()) else { return }
            lines = await CodeDocument.rows(colored, numbered: false)
        }
    }

    private var trimmed: String { text.hasSuffix("\n") ? String(text.dropLast()) : text }
    private var plain: [CodeLine] { CodeDocument.rows(of: trimmed.split(separator: "\n", omittingEmptySubsequences: false).map { [CodeSegment(text: String($0))] }, numbered: false).rows }
}
