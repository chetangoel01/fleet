// A Mac's shell, in a terminal that fills the page: SwiftTerm draws it and takes the typing, with a row of Esc, Ctrl,
// Tab and arrow keys over the keyboard; SSH carries it. Leaving the page ends the shell, as closing a Terminal window does.

import SwiftTerm
import SwiftUI

struct TerminalPage: View {
    var mac: String          // its address, which the login and the host key are kept by
    var name: String
    @State private var model = TerminalModel()

    var body: some View {
        TerminalSurface(model: model)
            .background(Color.black)
            .overlay { if model.state != .open { TerminalState(model: model, name: name) } }
            .navigationTitle(model.title.isEmpty ? name : model.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button("Larger Text", systemImage: "textformat.size.larger") { model.resizeText(by: 1) }
                        Button("Smaller Text", systemImage: "textformat.size.smaller") { model.resizeText(by: -1) }
                        Divider()
                        Button("Reconnect", systemImage: "arrow.clockwise") { Task { await model.open(mac: mac, name: name) } }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More")
                    Button { model.toggleKeyboard() } label: { Image(systemName: "keyboard") }
                        .accessibilityLabel("Keyboard")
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
    var question: TrustQuestion?
    @ObservationIgnored weak var view: TerminalView?
    @ObservationIgnored private var connection: SSHConnection?
    @ObservationIgnored private var shell: Shell?
    @ObservationIgnored private var opened: (mac: String, name: String)?
    @ObservationIgnored private var attempt = 0

    /// The text size, kept between terminals.
    static var textSize: CGFloat {
        get { UserDefaults.standard.object(forKey: "terminalTextSize") as? CGFloat ?? 12 }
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
            let shell = try await Shell.open(on: connection, columns: terminal?.cols ?? 80, rows: terminal?.rows ?? 24, output: { [weak self] bytes in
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

    func send(_ data: ArraySlice<UInt8>) { shell?.send(data) }

    func resize(columns: Int, rows: Int) { shell?.resize(columns: columns, rows: rows) }

    func toggleKeyboard() {
        guard let view else { return }
        _ = view.isFirstResponder ? view.resignFirstResponder() : view.becomeFirstResponder()
    }

    func resizeText(by step: CGFloat) {
        let size = min(max(Self.textSize + step, 8), 24)
        Self.textSize = size
        view?.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// SwiftTerm's terminal view, in its own colours: light text on black, as Terminal.app's Pro profile, whatever the
/// iPhone's appearance, since the Mac's programs colour their output for a dark terminal more often than not.
private struct TerminalSurface: UIViewRepresentable {
    var model: TerminalModel

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero, font: UIFont.monospacedSystemFont(ofSize: TerminalModel.textSize, weight: .regular))
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.9, alpha: 1)
        view.keyboardAppearance = .dark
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
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
