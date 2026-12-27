// A Mac's files, from its home folder down: folders first, then files, each with its size and when it changed. A file
// opens in Quick Look, which previews text, code, pictures, PDFs and films, and shares or saves it from there; Save to
// Files puts it where the iPhone's Files app chooses. Files from the iPhone upload into the folder showing. Rename,
// Copy Path and Delete are a long press away.

import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct FilesPage: View {
    var mac: String
    var name: String
    @State private var model = FilesModel()

    var body: some View {
        Group {
            switch model.state {
            case .connecting:
                ProgressView("Connecting to \(name)…")
            case .failed(let reason):
                ContentUnavailableView {
                    Label("Files Are Out of Reach", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(reason)
                } actions: {
                    Button("Try Again") { Task { await model.open(mac: mac, name: name) } }.buttonStyle(.bordered)
                }
            case .ready(let home):
                FolderView(model: model, path: home, title: name)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .trustAlert($model.question)
        .task { if case .connecting = model.state { await model.open(mac: mac, name: name) } }
    }
}

/// One folder's listing, and what can be done in it.
private struct FolderView: View {
    var model: FilesModel
    var path: String
    var title: String
    @State private var files: [RemoteFile]?
    @State private var failure: String?
    @State private var preview: URL?
    @State private var saving: URL?
    @State private var importing = false
    @State private var naming: Naming?
    @State private var typed = ""
    @State private var deleting: RemoteFile?
    @State private var going: Going?
    @State private var transfer: Transfer?
    @State private var problem: String?

    /// A name being typed: a new folder's, a file's new one, or a folder to go to.
    private enum Naming: Identifiable {
        case folder, rename(RemoteFile), goTo
        var id: String {
            switch self {
            case .folder: "folder"
            case .rename(let file): "rename " + file.path
            case .goTo: "go"
            }
        }
    }

    private struct Going: Identifiable, Hashable { var path: String; var id: String { path } }

    var body: some View {
        let shown = (files ?? []).filter { model.showHidden || !$0.name.hasPrefix(".") }
            .sorted { $0.folder != $1.folder ? $0.folder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        List {
            ForEach(shown) { file in
                Group {
                    if file.folder {
                        NavigationLink { FolderView(model: model, path: file.path, title: file.name) } label: { FileRow(file: file) }
                    } else {
                        Button { open(file) } label: { FileRow(file: file) }.tint(.primary)
                    }
                }
                .contextMenu { menu(for: file) }
                .swipeActions { Button("Delete", systemImage: "trash") { deleting = file }.tint(.red) }
            }
        }
        .overlay {
            if let failure {
                ContentUnavailableView {
                    Label("Can't Open \(title)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { Task { await load(again: true) } }.buttonStyle(.bordered)
                }
            } else if files == nil {
                ProgressView()
            } else if shown.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder", description: Text(files?.isEmpty == false ? "Only hidden files." : ""))
            }
        }
        .refreshable { await load() }
        .task { if files == nil { await load() } }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("Upload Files…", systemImage: "square.and.arrow.up") { importing = true }
                    Button("New Folder…", systemImage: "folder.badge.plus") { typed = ""; naming = .folder }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add")
                .disabled(transfer != nil)
                Menu {
                    Toggle("Show Hidden Files", systemImage: "eye", isOn: Bindable(model).showHidden)
                    Button("Go to Folder…", systemImage: "arrow.right.to.line") { typed = ""; naming = .goTo }
                    Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        .safeAreaInset(edge: .bottom) { if let transfer { TransferBar(transfer: transfer) { cancelTransfer() } } }
        .animation(.smooth(duration: 0.25), value: transfer?.name)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { upload(urls) }
        }
        .quickLookPreview($preview)
        .fileMover(isPresented: Binding(get: { saving != nil }, set: { if !$0 { saving = nil } }), file: saving) { _ in saving = nil }
        .navigationDestination(item: $going) { FolderView(model: model, path: $0.path, title: ($0.path as NSString).lastPathComponent) }
        .alert(namingTitle, isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField(goingTo ? "/Users/…" : "Name", text: $typed)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button(goingTo ? "Go" : "Save") { named() }
        }
        .alert("Couldn't Do That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { file in
            Button(file.folder ? "Delete Folder and Everything in It" : "Delete", role: .destructive) { delete(file) }
        } message: { file in
            Text("It is deleted on the Mac at once, not moved to its Trash.")
        }
    }

    @ViewBuilder private func menu(for file: RemoteFile) -> some View {
        if !file.folder {
            Button("Open", systemImage: "eye") { open(file) }
            Button("Save to Files…", systemImage: "square.and.arrow.down") { download(file) { saving = $0 } }
        }
        Button("Rename…", systemImage: "pencil") { typed = file.name; naming = .rename(file) }
        Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = file.path }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) { deleting = file }
    }

    private var goingTo: Bool {
        if case .goTo = naming { true } else { false }
    }

    private var namingTitle: String {
        switch naming {
        case .folder: "New Folder"
        case .rename(let file): "Rename \(file.name)"
        case .goTo: "Go to Folder"
        case nil: ""
        }
    }

    private func load(again: Bool = false) async {
        do {
            if again { try await model.reconnectIfClosed() }
            guard let client = model.client else { throw RemoteError.closed }
            files = try await client.list(path)
            failure = nil
        } catch {
            files = nil
            failure = describe(error)
        }
    }

    private func open(_ file: RemoteFile) {
        download(file) { preview = $0 }
    }

    /// Copies a file to this iPhone, into a folder of its own so it keeps its name, then hands it on.
    private func download(_ file: RemoteFile, then: @escaping (URL) -> Void) {
        guard transfer == nil, let client = model.client else { return }
        let local = model.scratch.appendingPathComponent(UUID().uuidString).appendingPathComponent(file.name)
        let progress = TransferProgress()
        let task = Task {
            do {
                try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await client.download(file.path, to: local, size: file.size) { done in progress.report(done) }
                transfer = nil
                then(local)
            } catch {
                transfer = nil
                if !(error is CancellationError) { problem = describe(error) }
            }
        }
        transfer = Transfer(name: file.name, total: file.size, progress: progress, task: task)
    }

    /// Copies files from this iPhone into this folder. A name already taken here gets a number, as Finder's Keep Both does.
    private func upload(_ urls: [URL]) {
        guard transfer == nil, let client = model.client else { return }
        let progress = TransferProgress()
        let names = Set((files ?? []).map(\.name))
        let task = Task {
            var taken = names
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let name = Self.free(url.lastPathComponent, among: taken)
                taken.insert(name)
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init)
                transfer = Transfer(name: name, total: size, progress: progress, task: transfer?.task)
                progress.report(0)
                do {
                    try await client.upload(url, to: SFTPClient.join(path, name)) { done in progress.report(done) }
                } catch {
                    if !(error is CancellationError) { problem = describe(error) }
                    break
                }
            }
            transfer = nil
            await load()
        }
        transfer = Transfer(name: urls.first?.lastPathComponent ?? "", total: nil, progress: progress, task: task)
    }

    static func free(_ name: String, among taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        let numbered = (2...).lazy.map { ext.isEmpty ? "\(base) \($0)" : "\(base) \($0).\(ext)" }
        return numbered.first { !taken.contains($0) } ?? name
    }

    private func cancelTransfer() {
        transfer?.task?.cancel()
        transfer = nil
    }

    private func named() {
        let name = typed.trimmingCharacters(in: .whitespaces)
        guard let naming, !name.isEmpty, let client = model.client else { return }
        if case .goTo = naming {
            going = Going(path: name.hasPrefix("/") || name.hasPrefix("~") ? name.replacingOccurrences(of: "~", with: model.home, options: .anchored) : SFTPClient.join(path, name))
            return
        }
        guard !name.contains("/") else { problem = "A name can't contain “/”."; return }
        Task {
            do {
                switch naming {
                case .folder: try await client.makeFolder(SFTPClient.join(path, name))
                case .rename(let file): try await client.rename(file.path, to: SFTPClient.join(path, name))
                case .goTo: break
                }
                await load()
            } catch {
                problem = describe(error)
            }
        }
    }

    private func delete(_ file: RemoteFile) {
        guard let client = model.client else { return }
        Task {
            do {
                try await client.remove(file)
                withAnimation { files?.removeAll { $0.path == file.path } }
            } catch {
                problem = describe(error)
                await load()
            }
        }
    }
}

private func describe(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}

/// A file or folder in a listing: its kind's symbol, its name, and its size and when it last changed.
private struct FileRow: View {
    var file: RemoteFile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(file.folder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let when = file.modified.map {
            $0.formatted(date: Calendar.current.isDateInToday($0) ? .omitted : .abbreviated, time: .shortened)
        }
        let size = file.folder ? nil : file.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        return [size, when].compactMap { $0 }.joined(separator: " · ")
    }

    private var icon: String {
        if file.folder { return file.link ? "folder.badge.gearshape" : "folder.fill" }
        guard let type = UTType(filenameExtension: (file.name as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) || type.conforms(to: .json) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .text) { return "doc.plaintext" }
        if type.conforms(to: .application) || type.conforms(to: .executable) { return "app" }
        return "doc"
    }
}

/// A file on its way, and how far it has got.
private struct Transfer {
    var name: String
    var total: UInt64?
    var progress: TransferProgress
    var task: Task<Void, Never>?
}

/// The bytes moved so far, told from the network's thread and read on the page's.
@Observable
final class TransferProgress: @unchecked Sendable {
    var done: UInt64 = 0

    nonisolated func report(_ done: UInt64) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.done = done } }
    }
}

/// Along the bottom while a file goes either way: its name, a bar where its size is known, and Cancel.
private struct TransferBar: View {
    var transfer: Transfer
    var cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(transfer.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(transfer.progress.done), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                if let total = transfer.total, total > 0 {
                    ProgressView(value: min(Double(transfer.progress.done) / Double(total), 1))
                } else {
                    ProgressView(value: 0).opacity(0.3)
                }
            }
            Button("Cancel", action: cancel).buttonStyle(.bordered)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

@Observable
final class FilesModel {
    enum State { case connecting, ready(String), failed(String) }
    var state = State.connecting
    var showHidden = false
    var question: TrustQuestion?
    @ObservationIgnored private let line = FilesLine()
    @ObservationIgnored private var opened: (mac: String, name: String)?
    /// Where downloads wait to be previewed or saved, emptied when the page goes.
    @ObservationIgnored let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("Files").appendingPathComponent(UUID().uuidString)

    var client: SFTPClient? { line.client }
    var home: String { if case .ready(let home) = state { home } else { "/" } }

    func open(mac: String, name: String) async {
        opened = (mac, name)
        line.close()
        state = .connecting
        do {
            let connection = try await openSSH(to: mac, name: name) { [weak self] print in
                await TrustQuestion.ask(name, print) { self?.question = $0 }
            }
            let client = try await SFTPClient.open(on: connection)
            line.set(connection, client)
            state = .ready(try await client.realPath("."))
        } catch {
            line.close()
            state = .failed(describe(error))
        }
    }

    /// After the Mac dropped the connection (asleep, out of reach a while), a new one, keeping the folder showing.
    func reconnectIfClosed() async throws {
        guard line.client == nil || line.closed, let opened else { return }
        let connection = try await openSSH(to: opened.mac, name: opened.name) { [weak self] print in
            await TrustQuestion.ask(opened.name, print) { self?.question = $0 }
        }
        line.set(connection, try await SFTPClient.open(on: connection))
    }

    deinit {
        line.close()
        try? FileManager.default.removeItem(at: scratch)
    }
}

/// The page's connection and its files channel, closed when the page goes: its model's deinit, which may run anywhere.
private nonisolated final class FilesLine: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: SSHConnection?
    private var _client: SFTPClient?
    private var _closed = false

    var client: SFTPClient? { lock.withLock { _client } }
    var closed: Bool { lock.withLock { _closed } }

    func set(_ connection: SSHConnection, _ client: SFTPClient) {
        lock.withLock {
            self.connection = connection
            _client = client
            _closed = false
        }
        // A dropped connection is noticed at the next request, which fails with .closed; this marks it for the retry.
        client.onClose { [weak self] in
            guard let self else { return }
            self.lock.withLock { self._closed = true }
        }
    }

    func close() {
        lock.withLock {
            _client?.close()
            connection?.close()
            _client = nil
            connection = nil
            _closed = true
        }
    }
}
