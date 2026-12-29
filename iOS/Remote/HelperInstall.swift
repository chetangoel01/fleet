// Fleet's helper put on a Linux machine from its page, over the SSH its Terminal and Files use: the helper this app carries
// for the machine's processor (helper/build.sh puts it in the app as helper/), its installer and its systemd service, and
// this iPhone's key for its commands. The installer runs as root (sudo where the account is not root, with the password
// asked here when sudo wants one) and leaves nothing behind in the account's home. The same button updates a helper this
// app carries a newer version of, and gives a helper this iPhone's key, which Restart and the containers' buttons need.

import SwiftUI

/// The helper this app carries for Linux, as helper/build.sh left it in build/helper, which project.yml copies into the app.
enum CarriedHelper {
    static var folder: URL? { Bundle.main.url(forResource: "helper", withExtension: nil) }
    static var version: String? { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String }

    /// The helper for a processor as `uname -m` names it, or nil for one it is not built for, or a build made without Go.
    static func binary(for processor: String) -> URL? {
        let arch: String? = switch processor {
        case "x86_64", "amd64": "amd64"
        case "aarch64", "arm64", "armv8l": "arm64"
        default: nil
        }
        guard let arch, let url = folder?.appendingPathComponent("fleetd-linux-\(arch).gz"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func file(_ name: String) -> URL? {
        folder.map { $0.appendingPathComponent(name) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }
}

/// The version a Linux machine's or Windows PC's helper can update itself to, at a tap (helper/update.go, from 0.4.11):
/// this app's, where the helper offers `update` and is older. Nil where it cannot, or need not.
func helperUpdate(_ status: Status) -> String? {
    guard status.offers("update"), let carried = CarriedHelper.version, let build = status.build, status.helper(atLeast: "0"),
          build.compare(carried, options: .numeric) == .orderedAscending else { return nil }
    return carried
}

/// Why a Linux machine's page offers its helper, and what the button says: one that does not answer gets it installed,
/// one whose helper lacks this iPhone's key or is older than the one this app carries gets it updated: by the helper
/// itself where it can (`update`, the version to ask for), else over SSH. Nil for a Mac, whose helper comes with Fleet
/// on it, and for a Linux machine whose helper is as it should be.
func helperOffer(_ mac: Mac, key: String?) -> (title: String, why: String, update: String?)? {
    guard !mac.isMac, mac.changing == nil, mac.saved.sample == nil else { return nil }
    let name = mac.machine.name
    if mac.isWindows { return windowsOffer(mac, key: key) }
    guard let status = mac.status else {
        guard mac.failure != nil else { return nil }
        if mac.failure == keyNeeded {
            return ("Give the Helper This iPhone's Key", "\(name)'s helper answers over Tailscale only with its key, which this iPhone doesn't have. Putting the helper on again over SSH gives it this iPhone's key.", nil)
        }
        return mac.saved.seen == nil
            ? ("Install Fleet's Helper", "Fleet's helper tells this iPhone how \(name) is doing, and lets it restart \(name). It goes on over SSH, as a service that starts with \(name).", nil)
            : ("Install Fleet's Helper Again", "If \(name) is on, its helper may have stopped. Putting it on again over SSH starts it.", nil)
    }
    if !status.takes(key) {
        return ("Update Fleet's Helper", "Restart and the containers' buttons need \(name)'s helper to have this iPhone's key. Updating it over SSH puts the key there.", nil)
    }
    if let update = helperUpdate(status), let build = status.build {
        return ("Update Fleet's Helper", "\(name)'s helper is \(build); this app is \(update). It fetches \(update) itself and checks Fleet's signature first.", update)
    }
    if let carried = CarriedHelper.version, let build = status.build, status.helper(atLeast: "0"),
       build.compare(carried, options: .numeric) == .orderedAscending {
        return ("Update Fleet's Helper", "\(name)'s helper is \(build); this app carries \(carried).", nil)
    }
    return nil
}

/// A Windows PC's offer: the same three reasons, though the helper goes on from the PC itself (`WindowsHelperSteps`).
private func windowsOffer(_ mac: Mac, key: String?) -> (title: String, why: String, update: String?)? {
    let name = mac.machine.name
    guard let status = mac.status else {
        guard mac.failure != nil else { return nil }
        if mac.failure == keyNeeded {
            return ("Give the Helper This iPhone's Key", "\(name)'s helper answers over Tailscale only with its key, which this iPhone doesn't have. Running the installer again on \(name) gives it this iPhone's key.", nil)
        }
        return mac.saved.seen == nil
            ? ("Install Fleet's Helper", "Fleet's helper tells this iPhone how \(name) is doing, and lets it restart \(name). It goes on from \(name) itself, in a minute.", nil)
            : ("Install Fleet's Helper Again", "If \(name) is on, its helper may have stopped. Running its installer again on \(name) starts it.", nil)
    }
    if !status.takes(key) {
        return ("Give the Helper This iPhone's Key", "Restart needs \(name)'s helper to have this iPhone's key. Running the installer again on \(name) puts it there.", nil)
    }
    if let update = helperUpdate(status), let build = status.build {
        return ("Update Fleet's Helper", "\(name)'s helper is \(build); this app is \(update). It fetches \(update) itself and checks Fleet's signature first.", update)
    }
    if let carried = CarriedHelper.version, let build = status.build, status.helper(atLeast: "0"),
       build.compare(carried, options: .numeric) == .orderedAscending {
        return ("Update Fleet's Helper", "\(name)'s helper is \(build); this app is \(carried).", nil)
    }
    return nil
}

/// The button on a Linux machine's or Windows PC's page, with why, while `helperOffer` has one. A helper that can update
/// itself does, once its owner has said yes to the question; any other offer opens the steps over SSH or on the PC.
struct HelperButton: View {
    var mac: Mac
    var prominent = false
    @Environment(Store.self) private var store
    @State private var installing = false
    @State private var asking: String?          // the version the question asks about
    @State private var updating = false
    @State private var refusal: String?

    /// The offer, kept while an update is under way and while its refusal is shown: the helper may not answer meanwhile.
    private var shown: (title: String, why: String, update: String?)? {
        if let offer = helperOffer(mac, key: store.key) { return offer }
        return updating || refusal != nil ? (title: "Update Fleet's Helper", why: "", update: nil) : nil
    }

    var body: some View {
        if let offer = shown {
            VStack(spacing: 8) {
                Group {
                    if updating {
                        Button {} label: { Label { Text("Updating…") } icon: { ProgressView() } }.buttonStyle(.bordered).disabled(true)
                    } else if prominent {
                        Button(offer.title) { tapped(offer.update) }.buttonStyle(.borderedProminent)
                    } else {
                        Button(offer.title) { tapped(offer.update) }.buttonStyle(.bordered)
                    }
                }
                .accessibilityIdentifier("install-helper")
                if !updating && !offer.why.isEmpty {
                    Text(offer.why).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: 340)
            .frame(maxWidth: .infinity)
            .sheet(isPresented: $installing) {
                if mac.isWindows { WindowsHelperSteps(mac: mac, title: offer.title) } else { HelperInstall(mac: mac, title: offer.title) }
            }
            .confirmationDialog(asking.map { "Update \(mac.machine.name)'s helper to \($0)?" } ?? "",
                                isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }, titleVisibility: .visible,
                                presenting: asking) { version in
                Button("Update") { update(to: version) }
            } message: { version in
                Text("It downloads Fleet \(version) from GitHub, checks Fleet's signature, and starts again as \(version). Its readings pause for a few seconds.")
            }
            .alert("The helper was not updated", isPresented: Binding { refusal != nil } set: { if !$0 { refusal = nil } },
                   presenting: refusal) { _ in
                Button("OK") {}
            } message: { Text($0) }
        }
    }

    private func tapped(_ update: String?) {
        if let update { asking = update } else { installing = true }
    }

    private func update(to version: String) {
        updating = true
        Task {
            let why = await store.updateHelper(mac, to: version)
            refusal = why       // before updating ends, so the button stays to show it
            updating = false
        }
    }
}

/// The sheet that puts the helper on: what it will do, then each step as it goes, and what came of it.
struct HelperInstall: View {
    var mac: Mac
    var title: String
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var installer = HelperInstaller()
    @State private var password = ""
    @State private var signingIn = false

    private var name: String { mac.machine.name }

    var body: some View {
        @Bindable var installer = installer
        let step = installer.step
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        Picture(mac: mac, width: 170)
                        Text(name).font(.title3.weight(.semibold))
                        Text(mac.status?.hardware?.os ?? (mac.status == nil ? "Not answering Fleet" : "Linux"))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                switch step {
                case .ready:
                    Section {
                        Label("Puts the helper in /usr/local/lib/fleetd and starts it with systemd, as root", systemImage: "shippingbox")
                        Label("Answers only on the tailnet, at port 4791, and only reads", systemImage: "lock.shield")
                        Label("Takes Restart and the containers' buttons only with this iPhone's key", systemImage: "key")
                    } footer: {
                        Text("Over SSH, signed in as \(Logins.load(mac.id)?.user ?? "the account you give"). An account that is not root needs sudo. To take the helper off later: sudo sh install.sh --remove, from helper/ in Fleet's repository.")
                    }
                case .working(let doing):
                    Section { Label { Text(doing) } icon: { ProgressView() } }
                case .password(let refused):
                    Section {
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .submitLabel(.go)
                            .onSubmit { start() }
                            .accessibilityIdentifier("sudo-password")
                    } header: {
                        Text("sudo on \(name)")
                    } footer: {
                        Text(refused ?? "\(Logins.load(mac.id)?.user ?? "The account") is not root, and sudo asks for its password. It is sent over SSH once and not kept.")
                    }
                case .done(let said):
                    Section { Label(said, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                case .failed(let why):
                    Section { Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !step.isDone { Button("Cancel") { installer.work?.cancel(); dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    switch step {
                    case .done: Button("Done") { dismiss() }
                    case .working: ProgressView()
                    case .password: Button("Install") { start() }.disabled(password.isEmpty)
                    case .ready, .failed: Button(step == .ready ? "Install" : "Try Again") { start() }.accessibilityIdentifier("install-start")
                    }
                }
            }
            .sheet(isPresented: $signingIn) { SignIn(host: mac.remote(key: store.key)) { start() } }
            .trustAlert($installer.trust)
        }
        .interactiveDismissDisabled(step.isWorking)
    }

    private func start() {
        guard Logins.load(mac.id) != nil else {
            signingIn = true
            return
        }
        let given = password.isEmpty ? nil : password
        password = ""
        installer.start(on: mac.id, name: name, store: store, sudoPassword: given)
    }
}

/// The work the sheet shows: its step, and the question SSH asks of a machine it meets for the first time.
@Observable
final class HelperInstaller {
    enum Step: Equatable {
        case ready
        case working(String)
        case password(String?)      // sudo wants the account's password; why the last one did not do, if one was given
        case done(String)
        case failed(String)

        var isDone: Bool { if case .done = self { true } else { false } }
        var isWorking: Bool { if case .working = self { true } else { false } }
    }

    var step = Step.ready
    var trust: TrustQuestion?
    @ObservationIgnored var work: Task<Void, Never>?

    private struct Problem: Error {
        var text: String
        init(_ text: String) { self.text = text }
    }

    func start(on address: String, name: String, store: Store, sudoPassword: String?) {
        work?.cancel()
        work = Task { await install(on: address, name: name, store: store, sudoPassword: sudoPassword) }
    }

    /// Signs in, finds the machine's processor and whether the account is root or may use sudo without a password, copies
    /// the helper, its installer, its service and the key into a folder only the account can read, runs the installer
    /// there, and waits for the helper to answer this iPhone.
    private func install(on address: String, name: String, store: Store, sudoPassword: String?) async {
        step = .working("Signing in to \(name)…")
        let connection: SSHConnection
        do {
            connection = try await openSSH(to: address, name: name) { [weak self] print in
                await TrustQuestion.ask(name, print) { self?.trust = $0 }
            }
        } catch {
            step = .failed("Could not sign in to \(name): \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return
        }
        defer { connection.close() }
        do {
            let found = try await connection.run("uname -s; uname -m; id -u; (sudo -n true) >/dev/null 2>&1 && echo sudo; echo \"$HOME\"")
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard found.count >= 4 else { throw Problem("\(name) did not say what it is.") }
            guard found[0] == "Linux" else { throw Problem("\(name) runs \(found[0]), not Linux. On a Mac, Fleet's helper comes with Fleet.") }
            guard let binary = CarriedHelper.binary(for: found[1]), let script = CarriedHelper.file("install.sh"),
                  let service = CarriedHelper.file("fleetd.service") else {
                throw Problem(CarriedHelper.binary(for: "x86_64") == nil
                    ? "This build of Fleet carries no helper for Linux: it was built without Go."
                    : "Fleet carries the helper for 64-bit Intel, AMD and ARM machines, and \(name) is \(found[1]).")
            }
            let root = found[2] == "0", sudoFree = found.contains("sudo"), home = found.last ?? "~"
            if !root && !sudoFree && sudoPassword == nil {
                step = .password(nil)
                return
            }
            try Task.checkCancellation()

            step = .working("Copying the helper to \(name)…")
            let folder = home + "/.fleet-install"
            _ = try await connection.run("umask 077; rm -rf \(quoted(folder)); mkdir -m 700 \(quoted(folder))")
            let files = try await SFTPClient.open(on: connection)
            defer { files.close() }
            let key = store.key ?? newKey()
            let keyFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data((key + "\n").utf8).write(to: keyFile, options: .completeFileProtection)
            defer { try? FileManager.default.removeItem(at: keyFile) }
            for (file, named) in [(binary, "fleetd.gz"), (script, "install.sh"), (service, "fleetd.service"), (keyFile, "key")] {
                try await files.upload(file, to: folder + "/" + named) { _ in }
            }
            if store.key == nil { store.key = key }
            try Task.checkCancellation()

            step = .working("Installing on \(name)…")
            let run = "sh \(quoted(folder + "/install.sh"))"
            let asRoot = root ? run : sudoPassword.map { "printf '%s\\n' \(quoted($0)) | sudo -S -p '' \(run)" } ?? "sudo -n \(run)"
            let said = try await connection.run("\(asRoot) 2>&1; ended=$?; rm -rf \(quoted(folder)); echo \"fleet-ended:$ended\"", within: 60)
            let lines = said.split(separator: "\n").map(String.init)
            guard lines.last == "fleet-ended:0" else {
                let why = lines.dropLast().last { !$0.isEmpty } ?? "The installer stopped."
                if !root, sudoPassword != nil, why.lowercased().contains("password") || why.lowercased().contains("sorry") {
                    step = .password("sudo did not take that password.")
                    return
                }
                throw Problem(why.hasPrefix("Fleet: ") ? String(why.dropFirst(7)) : why)
            }

            step = .working("Waiting for its helper to answer…")
            let until = Date().addingTimeInterval(30)
            while Date() < until {
                await store.refresh(named: address)
                if let status = store.macs.first(where: { $0.id == address })?.status, status.takes(store.key) {
                    step = .done("Fleet's helper \(status.build ?? "") answers on \(name).")
                    return
                }
                try await Task.sleep(for: .seconds(2))
            }
            throw Problem("It is installed, but its helper does not answer this iPhone yet. Is Tailscale up on \(name)?")
        } catch is CancellationError {
            return
        } catch let problem as Problem {
            step = .failed(problem.text)
        } catch {
            step = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}

/// A word for a shell, in single quotes, as it was given.
private func quoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// A key for the helpers' commands, made on this iPhone when it has none: 32 random bytes as 64 hexadecimal characters,
/// as Fleet on a Mac makes one.
func newKey() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
}

/// How the helper goes on a Windows PC, which this iPhone does not reach the way it reaches a Linux machine: from the PC
/// itself, with the installer from Fleet's releases (helper/install.ps1 and the helper, as Fleet-helper-windows.zip),
/// run with `-AskKey`, where this iPhone's key is typed or pasted without showing, so the PC needs no pairing.
struct WindowsHelperSteps: View {
    var mac: Mac
    var title: String
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var copied: String?

    static let releases = URL(string: "https://github.com/chetangoel01/fleet/releases/latest")!

    /// The installer's command. It asks for the key without showing it: a key in the command itself would stay in
    /// PowerShell's history.
    static let command = "powershell -ExecutionPolicy Bypass -File install.ps1 -AskKey"

    private var name: String { mac.machine.name }

    var body: some View {
        let key = store.key ?? ""
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        Picture(mac: mac, width: 170)
                        Text(name).font(.title3.weight(.semibold))
                        Text(mac.status?.hardware?.os ?? (mac.status == nil ? "Not answering Fleet" : "Windows"))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section {
                    Step(number: 1, title: "Download the helper for Windows",
                         detail: "On \(name), get Fleet-helper-windows.zip from Fleet's releases on GitHub, and unzip it.") {
                        ShareLink(item: Self.releases) { Label("Send the Link to \(name)", systemImage: "square.and.arrow.up") }
                    }
                    Step(number: 2, title: "Run its installer as administrator",
                         detail: "Open PowerShell as administrator in the unzipped folder, and run this.") {
                        Text(Self.command).font(.footnote.monospaced()).textSelection(.enabled).accessibilityIdentifier("windows-command")
                        HStack(spacing: 16) {
                            copyButton(Self.command, what: "command")
                            ShareLink(item: Self.command) { Label("Send", systemImage: "square.and.arrow.up") }.buttonStyle(.borderless)
                        }
                    }
                    Step(number: 3, title: "Give it this iPhone\u{2019}s key",
                         detail: "When it asks for Fleet\u{2019}s key, type or paste this; it doesn\u{2019}t show as you type. With it, \(name) takes Restart from this iPhone alone.") {
                        let shown = Self.grouped(key)
                        Text(shown).font(.footnote.monospaced()).textSelection(.enabled).accessibilityIdentifier("windows-key")
                        HStack(spacing: 16) {
                            copyButton(shown, what: "key")
                            ShareLink(item: shown) { Label("Send", systemImage: "square.and.arrow.up") }.buttonStyle(.borderless)
                        }
                    }
                } footer: {
                    Text("The helper starts with Windows and answers on the tailnet at port 4791. It reads how \(name) is doing, and does something only when this iPhone asks: restart, or update itself. To take it off: install.ps1 -Remove.")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { if store.key == nil { store.key = newKey() } }
        }
    }

    private func copyButton(_ text: String, what: String) -> some View {
        Button {
            UIPasteboard.general.string = text
            copied = what
        } label: {
            Label(copied == what ? "Copied" : "Copy", systemImage: copied == what ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless)
    }

    /// A key in groups of four, easier to type across: "3f2a 91c0 …".
    private static func grouped(_ key: String) -> String {
        stride(from: 0, to: key.count, by: 4).map { start in
            let from = key.index(key.startIndex, offsetBy: start)
            return String(key[from..<(key.index(from, offsetBy: 4, limitedBy: key.endIndex) ?? key.endIndex)])
        }.joined(separator: " ")
    }
}

/// One numbered step: what to do, a line on how, and what helps with it.
private struct Step<Extra: View>: View {
    var number: Int
    var title: String
    var detail: String
    @ViewBuilder var extra: Extra

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)").font(.headline.monospacedDigit()).foregroundStyle(.tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                extra
            }
        }
        .padding(.vertical, 4)
    }
}
