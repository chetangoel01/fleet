// A Mac's shell, in a terminal that fills the page in Fleet's own dark colours: SwiftTerm draws it and takes the typing,
// with a glass row over the keyboard of the keys a phone's keyboard lacks; SSH carries it. The title is the folder the
// shell is in, with the Mac and the folder above it under it. Leaving the page ends the shell, as closing a Terminal
// window does.

import SwiftTerm
import SwiftUI

struct TerminalPage: View {
    var mac: String          // its address, which the login and the host key are kept by
    var name: String
    @State private var model = TerminalModel()

    var body: some View {
        TerminalSurface(model: model)
            .padding(.leading, 6)
            .background(TerminalTheme.background.ignoresSafeArea())
            .overlay { if model.state != .open { TerminalState(model: model, name: name) } }
            .navigationTitle(model.place?.title ?? (model.title.isEmpty ? name : model.title))
            .navigationSubtitle(model.place.map { place in [name, place.above].compactMap { $0 }.joined(separator: " · ") } ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(TerminalTheme.background, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Larger Text", systemImage: "textformat.size.larger") { model.resizeText(by: 1) }
                        Button("Smaller Text", systemImage: "textformat.size.smaller") { model.resizeText(by: -1) }
                        Button("Show Keyboard", systemImage: "keyboard") { model.showKeyboard(true) }
                        Divider()
                        Button("Reconnect", systemImage: "arrow.clockwise") { Task { await model.open(mac: mac, name: name) } }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More")
                }
            }
            .trustAlert($model.question)
            .task { await model.open(mac: mac, name: name) }
            .onAppear { Turning.allow(true) }
            .onDisappear {
                model.close()
                Turning.allow(false)
            }
    }
}

/// Over the terminal while it has no shell: connecting, or why not, with what to do.
private struct TerminalState: View {
    var model: TerminalModel
    var name: String

    var body: some View {
        switch model.state {
        case .connecting:
            ProgressView("Connecting to \(name)…").tint(.white).foregroundStyle(.white)
        case .ended(let reason):
            VStack(spacing: 12) {
                Text(reason).foregroundStyle(.white).multilineTextAlignment(.center)
                Button("Reconnect") { Task { await model.reopen() } }.buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial.opacity(0.9), in: RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
            .environment(\.colorScheme, .dark)
            .padding(24)
        case .open:
            EmptyView()
        }
    }
}

@Observable
final class TerminalModel {
    enum State: Equatable { case connecting, open, ended(String) }
    var state = State.connecting
    var title = ""
    var place: Place?               // the folder the shell is in, once the Mac has said
    var control = false             // Control or Option held for the next key, from the row over the keyboard
    var option = false
    var question: TrustQuestion?
    @ObservationIgnored weak var view: TerminalView?
    @ObservationIgnored private var connection: SSHConnection?
    @ObservationIgnored private var shell: Shell?
    @ObservationIgnored private var opened: (mac: String, name: String)?
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var shellID: Int?          // the shell's process on the Mac, which it says as it starts
    @ObservationIgnored private var looking = false
    @ObservationIgnored private var lookAgain = false

    /// The text size, kept between terminals.
    static var textSize: CGFloat {
        get { UserDefaults.standard.object(forKey: "terminalTextSize") as? CGFloat ?? 14 }
        set { UserDefaults.standard.set(newValue, forKey: "terminalTextSize") }
    }

    func open(mac: String, name: String) async {
        close()
        opened = (mac, name)
        attempt += 1
        let this = attempt
        state = .connecting
        do {
            let connection = try await openSSH(to: mac, name: name) { [weak self] print in
                await TrustQuestion.ask(name, print) { self?.question = $0 }
            }
            guard this == attempt else { return connection.close() }
            self.connection = connection
            let terminal = view?.getTerminal()
            shellID = nil
            place = nil
            let shell = try await Shell.open(on: connection, columns: terminal?.cols ?? 80, rows: terminal?.rows ?? 24, command: Self.startShell, output: { [weak self] bytes in
                // In the order it came: one queue, not a task each.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.view?.feed(byteArray: bytes[...]) } }
            }, ended: { [weak self] status in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(this, status: status) } }
            })
            guard this == attempt else { return shell.close() }
            self.shell = shell
            state = .open
            _ = view?.becomeFirstResponder()
        } catch {
            guard this == attempt else { return }
            state = .ended((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            connection?.close()
            connection = nil
        }
    }

    func reopen() async {
        if let opened { await open(mac: opened.mac, name: opened.name) }
    }

    /// The shell exited or the connection dropped: said over the terminal, which keeps what it showed.
    private func ended(_ attempt: Int, status: Int?) {
        guard attempt == self.attempt, state == .open else { return }
        state = .ended(status.map { $0 == 0 ? "The shell ended." : "The shell ended (exit status \($0))." } ?? "The connection to the Mac was lost.")
        _ = view?.resignFirstResponder()
        connection?.close()
        connection = nil
        shell = nil
    }

    func close() {
        attempt += 1
        question?.answer.give(false)
        question = nil
        shell?.close()
        connection?.close()
        shell = nil
        connection = nil
    }

    func send(_ data: ArraySlice<UInt8>) {
        shell?.send(data)
        // SwiftTerm lets go of Control and Option once a key has had them.
        control = view?.controlModifier ?? false
        option = view?.metaModifier ?? false
        // A command may have changed the folder: look once it has had a moment to run.
        if data.contains(13) {
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                lookAround()
            }
        }
    }

    // MARK: The folder in the title

    /// The login shell, started by a plain sh that first says its process, which the shell keeps (exec), in an iTerm2
    /// escape the terminal hands on and does not show. Fleet asks the Mac for that process's folder after each command.
    static let startShell = #"/bin/sh -c 'printf "\033]1337;FleetShell=%s\007" $$; exec "$SHELL" -l'"#

    /// An iTerm2 escape the shell printed: the one that says its process.
    func shellSaid(_ content: ArraySlice<UInt8>) {
        let text = String(decoding: content, as: UTF8.self)
        guard text.hasPrefix("FleetShell="), let id = Int(text.dropFirst("FleetShell=".count)) else { return }
        shellID = id
        lookAround()
    }

    /// Asks the Mac which folder the shell is in, and its home folder: the Pi's Linux has it under /proc, macOS from lsof.
    private func lookAround() {
        guard let id = shellID, let connection, state == .open else { return }
        guard !looking else { return lookAgain = true }
        looking = true
        let this = attempt
        let ask = #"/bin/sh -c 'readlink /proc/\#(id)/cwd 2>/dev/null || /usr/sbin/lsof -a -p \#(id) -d cwd -Fn 2>/dev/null | sed -n "s/^n//p"; printf "%s\n" "$HOME"'"#
        Task {
            let said = (try? await connection.run(ask)) ?? ""
            looking = false
            guard this == attempt else { return }
            let lines = said.split(separator: "\n").map(String.init)
            if lines.count >= 2, lines[0].hasPrefix("/") { place = Place(folder: lines[0], home: lines[lines.count - 1]) }
            if lookAgain {
                lookAgain = false
                lookAround()
            }
        }
    }

    // MARK: The row over the keyboard

    /// A key the row sends as it is.
    func press(_ bytes: [UInt8]) { view?.send(bytes) }

    /// An arrow, as the program running asked for them: its own (application) cursor keys, or the normal ones.
    func arrow(_ letter: Character) {
        let application = view?.getTerminal().applicationCursor ?? false
        press([0x1b, application ? UInt8(ascii: "O") : UInt8(ascii: "["), UInt8(ascii: letter.unicodeScalars.first!)])
    }

    func toggleControl() {
        control.toggle()
        view?.controlModifier = control
    }

    func toggleOption() {
        option.toggle()
        view?.metaModifier = option
    }

    func resize(columns: Int, rows: Int) { shell?.resize(columns: columns, rows: rows) }

    func showKeyboard(_ shown: Bool) {
        guard let view else { return }
        _ = shown ? view.becomeFirstResponder() : view.resignFirstResponder()
    }

    func resizeText(by step: CGFloat) {
        let size = min(max(Self.textSize + step, 8), 24)
        Self.textSize = size
        view?.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// SwiftTerm's terminal view, in Fleet's terminal colours whatever the iPhone's appearance, since the Mac's programs
/// colour their output for a dark terminal more often than not; Fleet's own row over the keyboard in place of SwiftTerm's.
private struct TerminalSurface: UIViewRepresentable {
    var model: TerminalModel

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero, font: UIFont.monospacedSystemFont(ofSize: TerminalModel.textSize, weight: .regular))
        view.nativeBackgroundColor = TerminalTheme.uiBackground
        view.nativeForegroundColor = TerminalTheme.uiForeground
        view.caretColor = TerminalTheme.uiCaret
        view.selectedTextBackgroundColor = TerminalTheme.uiSelection
        view.installColors(TerminalTheme.ansi)
        view.keyboardAppearance = .dark
        view.inputAccessoryView = KeyRow(model: model)
        view.terminalDelegate = context.coordinator
        view.accessibilityIdentifier = "terminal"
        model.view = view
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    /// What SwiftTerm asks of its host: send what is typed, follow the size, take a title, open a link. SwiftTerm calls it
    /// on the main thread, where the model is.
    nonisolated final class Coordinator: NSObject, TerminalViewDelegate, @unchecked Sendable {
        let model: TerminalModel

        init(model: TerminalModel) { self.model = model }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { model.send(data) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated { model.resize(columns: newCols, rows: newRows) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            MainActor.assumeIsolated { model.title = title }
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            MainActor.assumeIsolated {
                if let url = URL(string: link), ["http", "https"].contains(url.scheme) { UIApplication.shared.open(url) }
            }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            MainActor.assumeIsolated { UIPasteboard.general.string = String(decoding: content, as: UTF8.self) }
        }

        func bell(source: TerminalView) {
            MainActor.assumeIsolated { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { model.shellSaid(content) }
        }
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// The folder the shell is in, as the title shows it: its name, and the folders above it from the home folder (~).
struct Place: Equatable {
    var title: String
    var above: String?

    init(folder: String, home: String) {
        let shown = folder == home ? "~" : folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
        guard shown != "~", shown != "/" else {
            title = shown
            above = nil
            return
        }
        title = (shown as NSString).lastPathComponent
        let parent = (shown as NSString).deletingLastPathComponent
        above = parent.isEmpty ? nil : parent
    }
}

/// Fleet's terminal colours: near-black with a little blue in it, soft white text, and the sixteen colours programs pick
/// from, bright enough to read on it.
enum TerminalTheme {
    static let background = SwiftUI.Color(red: 13 / 255, green: 17 / 255, blue: 23 / 255)
    static let uiBackground = UIColor(red: 13 / 255, green: 17 / 255, blue: 23 / 255, alpha: 1)
    static let uiForeground = UIColor(red: 201 / 255, green: 209 / 255, blue: 217 / 255, alpha: 1)
    static let uiCaret = UIColor(red: 88 / 255, green: 166 / 255, blue: 255 / 255, alpha: 1)
    static let uiSelection = UIColor(red: 56 / 255, green: 139 / 255, blue: 253 / 255, alpha: 0.35)

    /// Black, red, green, yellow, blue, magenta, cyan and white, then their bright forms.
    static let ansi: [SwiftTerm.Color] = [
        0x484f58, 0xff7b72, 0x3fb950, 0xd29922, 0x58a6ff, 0xbc8cff, 0x39c5cf, 0xb1bac4,
        0x6e7681, 0xffa198, 0x56d364, 0xe3b341, 0x79c0ff, 0xd2a8ff, 0x56d4dd, 0xf0f6fc,
    ].map { (rgb: Int) in
        SwiftTerm.Color(red: UInt16((rgb >> 16) & 0xff) * 257, green: UInt16((rgb >> 8) & 0xff) * 257, blue: UInt16(rgb & 0xff) * 257)
    }
}

/// The row over the keyboard, on glass: Esc, Tab, Control and Option (held for the next key), the arrows, and the
/// symbols a phone keyboard keeps a page away; at its end, a key that puts the keyboard away.
private final class KeyRow: UIView {
    init(model: TerminalModel) {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 54))
        autoresizingMask = .flexibleWidth
        backgroundColor = .clear
        let host = UIHostingController(rootView: KeyRowContent(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 54) }
}

private struct KeyRowContent: View {
    var model: TerminalModel

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    key("esc") { model.press([0x1b]) }
                    key("tab") { model.press([0x09]) }
                    key("ctrl", held: model.control) { model.toggleControl() }
                    key("⌥", held: model.option) { model.toggleOption() }
                    key(symbol: "arrow.up") { model.arrow("A") }
                    key(symbol: "arrow.down") { model.arrow("B") }
                    key(symbol: "arrow.left") { model.arrow("D") }
                    key(symbol: "arrow.right") { model.arrow("C") }
                    ForEach(["~", "/", "|", "-", "_", "*", "$"], id: \.self) { typed in
                        key(typed) { model.press(Array(typed.utf8)) }
                    }
                }
                .padding(.horizontal, 8)
            }
            .scrollClipDisabled(false)
            key(symbol: "keyboard.chevron.compact.down") { model.showKeyboard(false) }
                .accessibilityLabel("Hide Keyboard")
                .padding(.trailing, 8)
        }
        .frame(height: 46)
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .environment(\.colorScheme, .dark)
    }

    private func key(_ title: String = "", symbol: String? = nil, held: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let symbol { Image(systemName: symbol).font(.system(size: 14, weight: .semibold)) } else { Text(title).font(.system(size: 15, weight: .medium)) }
            }
            .frame(minWidth: 34, minHeight: 32)
            .padding(.horizontal, title.count > 1 ? 4 : 0)
            .foregroundStyle(.white)
            .background(held ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.12)), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(Pressable(scale: 0.9))
        .accessibilityAddTraits(held ? .isSelected : [])
    }
}
