// A text file from a Mac, opened from Files: a sheet over the folder, as Quick Look's was, with the code in GitHub's
// colors (light or dark, as the phone is set) and line numbers. A swipe, or the names at the bottom, go to the
// folder's next or last text file. Find marks every match and steps through them. Markdown shows formatted, its source a
// tap away. A log opens at its end. Read only: the first 2 MB of a file shows (a log's last 2 MB), and Share, Save to
// Files or Quick Look take the whole of it. Pictures, PDFs, films, sound, archives and office documents still open in
// Quick Look, and a file that turns out not to be text says so and offers it.

import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Which files open here and which in Quick Look.
nonisolated enum Previewing {
    /// Kinds Quick Look shows as they look, which a page of text would not.
    private static let rich: [UTType] = [.image, .pdf, .audiovisualContent, .archive, .spreadsheet, .presentation, .rtf, .rtfd,
                                         .font, .threeDContent, .epub, .diskImage, .application, .executable]
    private static let richExtensions: Set<String> = ["doc", "docx", "pages", "numbers", "key", "xls", "ppt", "sqlite", "db", "heic", "dylib", "o", "a"]

    /// Whether a file opens here: not a folder, and not a kind Quick Look shows better. A file with no extension, or one
    /// the phone does not know, opens here and is looked at: text shows, anything else says so.
    static func inColor(_ file: RemoteFile) -> Bool {
        guard !file.folder else { return false }
        let ext = (file.name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, !richExtensions.contains(ext) else { return ext.isEmpty }
        guard let type = UTType(filenameExtension: ext) else { return true }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) || type.conforms(to: .script) { return true }
        return !rich.contains { type.conforms(to: $0) }
    }

    /// A log, which opens at its end: fleetd.log, wifi.log.1, out and err files.
    static func isLog(_ name: String) -> Bool {
        name.lowercased().wholeMatch(of: /.+\.(log|out|err)(\.[0-9]+)?/) != nil
    }
}

/// A file as the sheet shows it: read from the Mac when its page first shows, colored once it has shown plain.
@Observable
final class CodeDocument {
    enum State: Equatable { case waiting, loading, text, notText, failed(String) }
    /// Where only part of the file shows: its start (of a total, where the Mac told it), or a log's end.
    enum Cut: Equatable { case head(UInt64?), tail(UInt64) }

    let file: RemoteFile
    let log: Bool
    private(set) var state = State.waiting
    private(set) var lines: [CodeLine] = []
    private(set) var source = ""
    private(set) var language: String?          // as shown: "Swift", "systemd unit"; nil for plain text
    private(set) var languageID: String?        // highlight.js's
    private(set) var lineCount = 0
    private(set) var cut: Cut?
    private(set) var numbered = true            // a log's end has no line numbers: where it starts in the file is not known

    /// The most of a file read for its page: enough for any code file, and the latest of a long log.
    nonisolated static let cap = 2 << 20

    init(file: RemoteFile) {
        self.file = file
        log = Previewing.isLog(file.name)
    }

    var markdown: Bool { languageID == "markdown" }

    /// Under the name: "Swift · 339 lines · 16 KB", "Log · last 2 MB of 31 MB".
    var subtitle: String {
        let size = file.size.map(bytes)
        guard state == .text else { return size ?? "" }
        let kind = language ?? (log ? "Log" : "Text")
        switch cut {
        case .head(let total): return "\(kind) · first \(bytes(UInt64(Self.cap)))" + (total.map { " of \(bytes($0))" } ?? "")
        case .tail(let total): return "\(kind) · last \(bytes(UInt64(Self.cap))) of \(bytes(total))"
        case nil: return [kind, lineCount == 1 ? "1 line" : "\(lineCount.formatted()) lines", size].compactMap { $0 }.joined(separator: " · ")
        }
    }

    func load(_ client: SFTPClient?) async {
        switch state {
        case .waiting, .failed: break
        default: return
        }
        guard let client else { state = .failed(RemoteError.closed.localizedDescription); return }
        state = .loading
        do {
            let size = file.size
            let offset: UInt64 = log ? size.map { $0 > UInt64(Self.cap) ? $0 - UInt64(Self.cap) : 0 } ?? 0 : 0
            let data = try await client.read(file.path, from: offset, length: Self.cap)
            let end = offset + UInt64(data.count)
            cut = offset > 0 ? Cut.tail(size ?? end) : (size.map { $0 > end } ?? (data.count == Self.cap)) ? Cut.head(size) : nil
            numbered = offset == 0
            guard let text = await Self.decode(data, cutStart: offset > 0, cutEnd: cut != nil && offset == 0) else {
                state = .notText
                return
            }
            let firstLine = String(text.prefix { $0 != "\n" }.prefix(200))
            var pick = CodeLanguage.pick(name: file.name, firstLine: firstLine)
            var shown = pick?.shown
            if let id = pick?.id, shown == nil {
                shown = await Highlighter.shared.name(of: id)
                if shown == nil { pick = nil }      // an extension highlight.js has no language for: plain text
            }
            if pick?.id == "plaintext" { pick = nil; shown = nil }
            let plain = await Self.rows(text, numbered: numbered)
            source = text
            lines = plain.rows
            lineCount = plain.count
            languageID = pick?.id
            language = shown
            state = .text
            if let id = pick?.id, data.count <= Highlighter.limit,
               let colored = await Highlighter.shared.lines(text, language: id) {
                let rows = await Self.rows(colored, numbered: numbered)
                if rows.count == lines.count { lines = rows }
            }
        } catch is CancellationError {
            state = .waiting        // the page went before it was read: it reads again when it shows
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Lets a page far from the one showing go, so a swipe through a big folder does not keep every file.
    func unload() {
        guard state == .text || state == .notText else { return }
        state = .waiting
        lines = []
        source = ""
    }

    /// The text of what was read: UTF-8, else Latin-1 where it reads as text, else nil (not text). A NUL in the first
    /// 8 KB says a file is not text, as git and grep take it. A piece cut out of a file may begin or end inside a
    /// character, and a log's end inside a line, which are left off.
    @concurrent nonisolated static func decode(_ data: Data, cutStart: Bool, cutEnd: Bool) async -> String? {
        var bytes = data[...]
        if bytes.prefix(8192).contains(0) { return nil }
        if cutStart {
            while let first = bytes.first, first & 0xC0 == 0x80 { bytes = bytes.dropFirst() }
            if let newline = bytes.prefix(64 * 1024).firstIndex(of: UInt8(ascii: "\n")) { bytes = bytes[(newline + 1)...] }
        }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        var text = String(validating: bytes, as: UTF8.self)
        if text == nil && cutEnd {
            for drop in 1...3 where text == nil { text = String(validating: bytes.dropLast(drop), as: UTF8.self) }
        }
        if text == nil {
            let head = bytes.prefix(8192)
            let controls = head.filter { $0 < 9 || ($0 > 13 && $0 < 32) }.count
            guard controls * 100 <= max(head.count, 1) else { return nil }
            text = String(data: Data(bytes), encoding: .isoLatin1)
        }
        return text?.replacingOccurrences(of: "\r\n", with: "\n")
    }

    @concurrent nonisolated static func rows(_ text: String, numbered: Bool) async -> (rows: [CodeLine], count: Int) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { [CodeSegment(text: String($0), scope: nil)] }
        return rows(of: lines, numbered: numbered)
    }

    @concurrent nonisolated static func rows(_ lines: [[CodeSegment]], numbered: Bool) async -> [CodeLine] {
        rows(of: lines, numbered: numbered).rows
    }

    /// Longest row shown: a line longer (a minified file's one line) is shown as more rows, since one Text of a whole
    /// megabyte takes seconds to lay out.
    nonisolated static let longest = 2000

    /// Lines as rows: numbered from 1, tabs as four spaces, the newline that ends a file not counted as a line.
    nonisolated static func rows(of lines: [[CodeSegment]], numbered: Bool) -> (rows: [CodeLine], count: Int) {
        var lines = lines
        if lines.count > 1, lines.last?.allSatisfy({ $0.text.isEmpty }) == true { lines.removeLast() }
        var rows: [CodeLine] = []
        rows.reserveCapacity(lines.count)
        for (index, segments) in lines.enumerated() {
            var chunk: [CodeSegment] = [], length = 0, first = true
            func close() {
                rows.append(CodeLine(id: rows.count, number: numbered && first ? index + 1 : nil, segments: chunk,
                                     plain: chunk.map(\.text).joined()))
                chunk = []
                length = 0
                first = false
            }
            for segment in segments {
                var text = segment.text.contains("\t") ? segment.text.replacingOccurrences(of: "\t", with: "    ") : segment.text
                while length + text.count > longest {
                    let room = longest - length
                    chunk.append(CodeSegment(text: String(text.prefix(room)), scope: segment.scope))
                    text = String(text.dropFirst(room))
                    length = longest
                    close()
                }
                if !text.isEmpty {
                    chunk.append(CodeSegment(text: text, scope: segment.scope))
                    length += text.count
                }
            }
            if first || !chunk.isEmpty { close() }
        }
        return (rows, lines.count)
    }
}

/// A match of find: its row, and where in the row's text, counted in characters.
nonisolated struct CodeMatch: Equatable, Sendable {
    var row: Int
    var range: Range<Int>
}

/// Find, shared by the sheet's bar and the page showing.
@Observable
final class FindState {
    var on = false
    var query = ""
    var index = 0
    var matches: [CodeMatch] = []

    /// Every match of `query` in `lines`, case and accents aside, up to 10,000.
    @concurrent nonisolated static func search(_ query: String, in lines: [CodeLine]) async -> [CodeMatch] {
        guard !query.isEmpty else { return [] }
        var found: [CodeMatch] = []
        for line in lines {
            let text = line.plain
            var from = text.startIndex
            while from < text.endIndex, let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                let start = text.distance(from: text.startIndex, to: range.lowerBound)
                found.append(CodeMatch(row: line.id, range: start ..< start + text.distance(from: range.lowerBound, to: range.upperBound)))
                if found.count >= 10_000 { return found }
                from = range.upperBound > range.lowerBound ? range.upperBound : text.index(after: range.lowerBound)
            }
        }
        return found
    }
}

/// The sheet: the file tapped, and the folder's other text files a swipe away.
struct CodePreview: View {
    var model: FilesModel
    var files: [RemoteFile]
    @State private var showing: String
    @State private var documents: [String: CodeDocument]
    @State private var find = FindState()
    @State private var quickLook: URL?
    @State private var fetching: Task<Void, Never>?
    @State private var problem: String?
    @State private var formatted = true
    @AppStorage("codeWrap") private var wrap = true
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    init(model: FilesModel, files: [RemoteFile], showing: RemoteFile) {
        self.model = model
        self.files = files.contains(showing) ? files : [showing]
        _showing = State(initialValue: showing.path)
        _documents = State(initialValue: Dictionary(uniqueKeysWithValues: self.files.map { ($0.path, CodeDocument(file: $0)) }))
    }

    private var index: Int { files.firstIndex { $0.path == showing } ?? 0 }
    private var file: RemoteFile { files[index] }
    private var document: CodeDocument? { documents[showing] }

    var body: some View {
        NavigationStack {
            TabView(selection: $showing) {
                ForEach(files) { file in
                    if let document = documents[file.path] {
                        CodePage(document: document, model: model, wrap: wrap, find: find, active: file.path == showing,
                                 formatted: formatted) { openInQuickLook(file) }
                            .tag(file.path)
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(CodeColors.background(dark: scheme == .dark).ignoresSafeArea())
            .navigationTitle(file.name)
            .navigationSubtitle(document?.subtitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let client = model.client {
                        ShareLink(item: RemoteDownload(file: file, client: client, scratch: model.scratch),
                                  preview: SharePreview(file.name)) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share")
                    }
                }
            }
            .safeAreaBar(edge: .top) {
                // Here, not on the page: under the title bar a page's own top bar comes out blurred, as the swipe's
                // scroll edge, and it shouldn't slide with the swipe anyway.
                if let document, document.markdown, document.state == .text {
                    Picker("Show", selection: $formatted) {
                        Text("Formatted").tag(true)
                        Text("Source").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    .padding(.vertical, 6)
                    .disabled(find.on)
                }
            }
            .safeAreaBar(edge: .bottom) { bar }
            .quickLookPreview($quickLook)
            .alert("Couldn't Do That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
            .onChange(of: showing) { old, new in
                find.index = 0
                // Pages two or more away let their text go.
                guard let at = files.firstIndex(where: { $0.path == new }) else { return }
                for (offset, far) in files.enumerated() where abs(offset - at) > 2 { documents[far.path]?.unload() }
            }
            .onDisappear { fetching?.cancel() }
        }
        .accessibilityIdentifier("code-preview")
    }

    /// Along the bottom: find, the folder's last and next text files, and more. While find is on: what is looked for,
    /// which match of how many, and the way between them.
    @ViewBuilder private var bar: some View {
        Group {
            if find.on {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find", text: Bindable(find).query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .focused($typing)
                            .onSubmit { step(1) }
                            .accessibilityIdentifier("find-field")
                        if !find.query.isEmpty {
                            Text(find.matches.isEmpty ? "None" : "\(find.index + 1) of \(find.matches.count)")
                                .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                                .accessibilityIdentifier("find-count")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .glassEffect(in: Capsule())
                    Button { step(-1) } label: { Image(systemName: "chevron.up").frame(width: 22, height: 30) }
                        .buttonStyle(.glass).disabled(find.matches.isEmpty).accessibilityLabel("Previous Match")
                    Button { step(1) } label: { Image(systemName: "chevron.down").frame(width: 22, height: 30) }
                        .buttonStyle(.glass).disabled(find.matches.isEmpty).accessibilityLabel("Next Match")
                    Button("Done") {
                        find.on = false
                        find.query = ""
                    }
                    .buttonStyle(.glass)
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        find.on = true
                        typing = true
                    } label: {
                        Image(systemName: "magnifyingglass").frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .disabled(document?.state != .text)
                    .accessibilityLabel("Find")
                    Spacer(minLength: 0)
                    if files.count > 1 { pager }
                    Spacer(minLength: 0)
                    Menu {
                        Toggle("Wrap Lines", systemImage: "arrow.turn.down.left", isOn: $wrap)
                        Button("Copy All", systemImage: "doc.on.doc") { UIPasteboard.general.string = document?.source }
                            .disabled(document?.state != .text)
                        Button("Copy Path", systemImage: "link") { UIPasteboard.general.string = file.path }
                        Divider()
                        Button("Open in Quick Look", systemImage: "eye") { openInQuickLook(file) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("More")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .overlay(alignment: .top) {
            if fetching != nil {
                Label("Getting \(file.name)…", systemImage: "arrow.down.circle")
                    .font(.footnote).padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(in: Capsule())
                    .offset(y: -44)
            }
        }
        .onChange(of: find.on) { if find.on { typing = true } }
    }

    /// The last and next text files in the folder, by name: only the one there is at either end.
    private var pager: some View {
        let before = index > 0 ? files[index - 1] : nil
        let after = index + 1 < files.count ? files[index + 1] : nil
        return HStack(spacing: 0) {
            if let before {
                Button { withAnimation { showing = before.path } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.footnote.weight(.semibold))
                        Text(before.name).lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: 130, alignment: .leading)
                }
                .accessibilityLabel("Previous File, \(before.name)")
                .accessibilityIdentifier("previous-file")
            }
            if before != nil && after != nil { Divider().frame(height: 18).padding(.horizontal, 8) }
            if let after {
                Button { withAnimation { showing = after.path } } label: {
                    HStack(spacing: 4) {
                        Text(after.name).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    }
                    .frame(maxWidth: 130, alignment: .trailing)
                }
                .accessibilityLabel("Next File, \(after.name)")
                .accessibilityIdentifier("next-file")
            }
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 14)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private func step(_ by: Int) {
        let count = find.matches.count
        guard count > 0 else { return }
        find.index = (find.index + by + count) % count
    }

    /// The whole file, copied to this iPhone, in Quick Look.
    private func openInQuickLook(_ file: RemoteFile) {
        guard fetching == nil, let client = model.client else { return }
        let local = model.scratch.appendingPathComponent(UUID().uuidString).appendingPathComponent(file.name)
        fetching = Task {
            do {
                try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await client.download(file.path, to: local, size: file.size) { _ in }
                quickLook = local
            } catch {
                if !(error is CancellationError) { problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            }
            fetching = nil
        }
    }
}

/// One file's page: its text in color, or Markdown formatted, or why it can't show.
private struct CodePage: View {
    var document: CodeDocument
    var model: FilesModel
    var wrap: Bool
    var find: FindState
    var active: Bool
    var formatted: Bool
    var openInQuickLook: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            switch document.state {
            case .waiting, .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                ContentUnavailableView {
                    Label("Can't Show \(document.file.name)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(reason)
                } actions: {
                    Button("Try Again") { Task { await document.load(model.client) } }.buttonStyle(.bordered)
                }
            case .notText:
                ContentUnavailableView {
                    Label("Not a Text File", systemImage: "doc.questionmark")
                } description: {
                    Text("Fleet shows text and code here. Quick Look may know this file.")
                } actions: {
                    Button("Open in Quick Look", action: openInQuickLook).buttonStyle(.bordered)
                }
            case .text:
                if document.markdown && formatted && !find.on {
                    MarkdownView(source: document.source)
                } else {
                    CodeView(document: document, wrap: wrap, find: active && find.on ? find : nil)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CodeColors.background(dark: scheme == .dark))
        .task { await document.load(model.client) }
        .task(id: active && find.on ? "\(find.query)\u{0}\(document.lines.count)\u{0}\(document.state == .text)" : nil) {
            guard active, find.on else { return }
            let matches = await FindState.search(find.query, in: document.lines)
            guard !Task.isCancelled else { return }
            find.matches = matches
            if find.index >= matches.count { find.index = 0 }
        }
    }
}

/// The text, row by row: a line number, then the line in color, wrapped under itself or running on to the right.
private struct CodeView: View {
    var document: CodeDocument
    var wrap: Bool
    var find: FindState?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let lines = document.lines
        let digits = document.numbered ? max(2, String(lines.last?.number ?? lines.count).count) : 0
        let marks = Dictionary(grouping: (find?.matches ?? []).enumerated(), by: { $0.element.row })
        let current = find.flatMap { $0.matches.indices.contains($0.index) ? $0.matches[$0.index] : nil }
        ScrollViewReader { proxy in
            ScrollView(wrap ? Axis.Set.vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if case .tail = document.cut { note }
                    ForEach(lines) { line in
                        CodeRow(line: line, digits: digits, wrap: wrap, dark: dark,
                                marks: marks[line.id]?.map { ($0.element.range, $0.element == current) } ?? [])
                            .id(line.id)
                    }
                    if case .head = document.cut { note }
                }
                .padding(.vertical, 10)
            }
            .defaultScrollAnchor(document.log ? .bottom : .top)
            .onChange(of: current) { _, match in
                if let match { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(match.row, anchor: .center) } }
            }
        }
        .accessibilityIdentifier("code-text")
    }

    /// Where only part of the file shows.
    private var note: some View {
        let text = switch document.cut {
        case .tail(let total): "The last \(bytes(UInt64(CodeDocument.cap))) of \(bytes(total)). Share or Save to Files gets the whole log."
        case .head(let total): "The first \(bytes(UInt64(CodeDocument.cap)))" + (total.map { " of \(bytes($0))" } ?? "") + ". Share or Save to Files gets the whole file."
        case nil: ""
        }
        return Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.quaternary, in: Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }
}

/// One row: a line, or the rest of a very long one.
struct CodeRow: View {
    var line: CodeLine
    var digits: Int
    var wrap: Bool
    var dark: Bool
    var marks: [(range: Range<Int>, current: Bool)] = []

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if digits > 0 {
                // As wide as the longest number, measured in the font itself, so 10 and 100 never shrink to "…".
                ZStack(alignment: .trailing) {
                    Text(String(repeating: "0", count: digits)).hidden()
                    Text(line.number.map(String.init) ?? "")
                }
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(CodeColors.number(dark: dark))
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
            }
            Text(attributed)
                .font(.system(.footnote, design: .monospaced))
                .fixedSize(horizontal: !wrap, vertical: true)
                .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 1.5)
    }

    private var attributed: AttributedString {
        var text = AttributedString()
        for segment in line.segments {
            var piece = AttributedString(segment.text)
            piece.foregroundColor = segment.scope?.color(dark: dark) ?? CodeColors.text(dark: dark)
            if let background = segment.scope?.background(dark: dark) { piece.backgroundColor = background }
            switch segment.scope {
            case .section, .strong: piece.inlinePresentationIntent = .stronglyEmphasized
            case .emphasis: piece.inlinePresentationIntent = .emphasized
            default: break
            }
            text += piece
        }
        if text.characters.isEmpty { return AttributedString(" ") }
        for mark in marks {
            let count = text.characters.count
            guard mark.range.lowerBound < count else { continue }
            let start = text.characters.index(text.startIndex, offsetBy: mark.range.lowerBound)
            let end = text.characters.index(text.startIndex, offsetBy: min(mark.range.upperBound, count))
            text[start..<end].backgroundColor = mark.current ? CodeColors.current(dark: dark) : CodeColors.match(dark: dark)
            if mark.current && !dark { text[start..<end].foregroundColor = Color(hex: 0x24292e) }
        }
        return text
    }
}

/// A long press on a text file: its first lines in color, over the menu.
struct CodePeek: View {
    var file: RemoteFile
    var model: FilesModel
    @State private var lines: [CodeLine]?
    @State private var notText = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        VStack(alignment: .leading, spacing: 0) {
            if let lines {
                ForEach(lines) { line in
                    CodeRow(line: line, digits: 2, wrap: false, dark: dark)
                }
                Spacer(minLength: 0)
            } else if notText {
                ContentUnavailableView("Not a Text File", systemImage: "doc.questionmark")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.vertical, 10)
        .frame(width: 360, height: 400, alignment: .topLeading)
        .clipped()
        .background(CodeColors.background(dark: dark))
        .task {
            guard let client = model.client, let data = try? await client.read(file.path, length: 6 * 1024),
                  let text = await CodeDocument.decode(data, cutStart: false, cutEnd: true) else { notText = true; return }
            let head = text.split(separator: "\n", maxSplits: 30, omittingEmptySubsequences: false).prefix(30).joined(separator: "\n")
            let pick = CodeLanguage.pick(name: file.name, firstLine: String(head.prefix { $0 != "\n" }))
            if let id = pick?.id, let colored = await Highlighter.shared.lines(head, language: id) {
                lines = await CodeDocument.rows(colored, numbered: true)
            } else {
                lines = await CodeDocument.rows(head, numbered: true).rows
            }
        }
    }
}

/// A file to share: copied from the Mac when the share sheet asks for it, whole.
nonisolated struct RemoteDownload: Transferable {
    var file: RemoteFile
    var client: SFTPClient
    var scratch: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            let local = item.scratch.appendingPathComponent(UUID().uuidString).appendingPathComponent(item.file.name)
            try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await item.client.download(item.file.path, to: local, size: item.file.size) { _ in }
            return SentTransferredFile(local)
        }
    }
}

private nonisolated func bytes(_ count: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
}
