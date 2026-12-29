// One SSH connection to a Mac, over which a terminal or the files open a channel each: Apple's SwiftNIO SSH, on the
// Network framework (NIOTransportServices), which follows the iPhone from Wi-Fi to cellular and through Tailscale's tunnel.
//
// A connection is ready once the Mac has shown the identity this iPhone trusted for it and let the account in. Each
// page opens its own and closes it when it goes: an idle SSH connection costs the Mac nothing worth sharing one for.

import Foundation
import Network
import NIOCore
import NIOPosix
import NIOSSH
import NIOTransportServices

/// Why a terminal or the files could not be opened, or stopped, in words for the page.
nonisolated enum RemoteError: LocalizedError, Equatable {
    case refused(String, Int)           // nothing listens on the port: Remote Login (or Screen Sharing) is off
    case unreachable(String)            // no answer in time: asleep, off, or off Tailscale
    case rejected                       // the user name, password and key were all turned down
    case changedKey(String)             // the host key is not the one trusted for this address; its fingerprint
    case untrusted                      // the person did not trust a key shown for the first time
    case closed                         // the Mac ended the connection
    case other(String)

    var errorDescription: String? {
        switch self {
        case .refused(let host, 22):
            "\(host) does not take SSH connections. Turn on Remote Login on the Mac, in System Settings > General > Sharing."
        case .refused(let host, let port):
            "Nothing answers on port \(port) of \(host)."
        case .unreachable(let host):
            "\(host) did not answer. It may be asleep, off, or off Tailscale."
        case .rejected:
            "The Mac turned down the user name and password, and this iPhone's key."
        case .changedKey(let print):
            "This Mac's SSH identity is not the one it showed before (now \(print)). If the Mac was reinstalled or replaced, "
                + "forget the old identity in Sign In and connect again."
        case .untrusted:
            "Not connected: the Mac's identity was not trusted."
        case .closed:
            "The Mac closed the connection."
        case .other(let reason):
            reason
        }
    }

    /// A failure from the network, in the words above where it is one of theirs.
    static func from(_ error: Error, host: String, port: Int) -> RemoteError {
        if let error = error as? RemoteError { return error }
        if let error = error as? NWError {
            switch error {
            case .posix(.ECONNREFUSED): return .refused(host, port)
            case .posix(.ETIMEDOUT), .posix(.EHOSTUNREACH), .posix(.ENETUNREACH), .posix(.EHOSTDOWN), .posix(.ENETDOWN), .dns: return .unreachable(host)
            default: break
            }
        }
        if let error = error as? ChannelError {
            switch error {
            case .connectTimeout: return .unreachable(host)
            case .eof, .ioOnClosedChannel, .alreadyClosed, .outputClosed, .inputClosed: return .closed
            default: break
            }
        }
        if let error = error as? NIOSSHError, error.type == .tcpShutdown { return .closed }
        return .other(error.localizedDescription)
    }
}

/// What to make of the host key a Mac shows: go on, or the error to stop with.
typealias HostKeyCheck = @Sendable (NIOSSHPublicKey) async -> RemoteError?

nonisolated final class SSHConnection: @unchecked Sendable {
    let host: String
    private let channel: Channel

    private init(host: String, channel: Channel) {
        self.host = host
        self.channel = channel
    }

    /// Connects and signs in: with this iPhone's key where the Mac lists it, else with the password. Returns once the
    /// Mac has let the account in, so a wrong password or a changed identity is said here and not on the first keystroke.
    static func open(host: String, port: Int, user: String, password: String, key: NIOSSHPrivateKey?,
                     check: @escaping HostKeyCheck) async throws -> SSHConnection {
        // Across Fleet's own Tailscale, on a socket the kit dialed, which SwiftNIO's own sockets take over.
        let viaTailnet = Tailnet.carries(host)
        let loop = viaTailnet ? MultiThreadedEventLoopGroup.singleton.next() : NIOTSEventLoopGroup.singleton.next()
        let ready = loop.makePromise(of: Void.self)
        let auth = Authenticator(user: user, password: password, key: key)
        let hostKey = HostKeyVerifier(check: check)
        let initializer: @Sendable (Channel) -> EventLoopFuture<Void> = { channel in
            channel.eventLoop.makeCompletedFuture {
                let ssh = NIOSSHHandler(role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: hostKey)),
                                        allocator: channel.allocator, inboundChildChannelInitializer: nil)
                try channel.pipeline.syncOperations.addHandler(ssh)
                try channel.pipeline.syncOperations.addHandler(SignInWatcher(ready: ready))
            }
        }
        if viaTailnet {
            let channel: Channel
            do {
                let socket = try await Tailnet.dial(host, port)
                channel = try await ClientBootstrap(group: loop).channelInitializer(initializer).withConnectedSocket(socket).get()
            } catch {
                ready.fail(error)
                throw RemoteError.from(error, host: host, port: port)
            }
            do {
                try await ready.futureResult.get()
            } catch {
                channel.close(promise: nil)
                throw RemoteError.from(error, host: host, port: port)
            }
            return SSHConnection(host: host, channel: channel)
        }
        // Keepalives notice a Mac that went away (asleep, off the network) in about half a minute, rather than never.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let bootstrap = NIOTSConnectionBootstrap(group: loop)
            .tcpOptions(tcp)
            .connectTimeout(.seconds(10))
            // Fail at once on a refusal (Remote Login off) instead of waiting out the timeout, which would read as a
            // Mac that is asleep.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .channelInitializer(initializer)
        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            ready.fail(error)
            throw RemoteError.from(error, host: host, port: port)
        }
        do {
            try await ready.futureResult.get()
        } catch {
            channel.close(promise: nil)
            throw RemoteError.from(error, host: host, port: port)
        }
        return SSHConnection(host: host, channel: channel)
    }

    func close() {
        channel.close(promise: nil)
    }

    /// Opens a session channel with `handler` at its end, as the SSH handler alone may, on its own thread.
    func session(_ handler: @escaping @Sendable () -> ChannelHandler) async throws -> Channel {
        try await channel.eventLoop.flatSubmit { [channel] in
            let promise = channel.eventLoop.makePromise(of: Channel.self)
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: .session) { child, _ in
                    // A Mac that ends its side (a shell that exits) still gets the rest read: the channel closes after.
                    child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMapThrowing {
                        try child.pipeline.syncOperations.addHandler(handler())
                    }
                }
            } catch {
                promise.fail(error)
            }
            return promise.futureResult
        }.get()
    }
}

extension SSHConnection {
    /// Runs `command` on the Mac, as `ssh mac command` does, and returns what it printed; what it printed as errors is left
    /// out. Given up on after five seconds, or `seconds`.
    func run(_ command: String, within seconds: Int64 = 5) async throws -> String {
        let printed = Printed()
        let channel = try await session { RunHandler(printed: printed) }
        _ = channel.eventLoop.scheduleTask(in: .seconds(seconds)) { channel.close(promise: nil) }
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)).get()
        try? await channel.closeFuture.get()
        return printed.text
    }
}

/// What a command printed, gathered on the network thread and read once it is over.
private nonisolated final class Printed: @unchecked Sendable {
    private var bytes: [UInt8] = []
    private let lock = NSLock()

    func add(_ more: some Sequence<UInt8>) {
        lock.lock()
        bytes.append(contentsOf: more)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private nonisolated final class RunHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    private let printed: Printed

    init(printed: Printed) { self.printed = printed }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard data.type == .channel, case .byteBuffer(let buffer) = data.data else { return }
        printed.add(buffer.readableBytesView)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed { context.close(promise: nil) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Offers this iPhone's key first, where the Mac takes keys, then the password, where it takes passwords. Once both
/// have been turned down the sign-in fails with `.rejected`, which closes the connection.
private nonisolated final class Authenticator: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let user: String
    private var offers: [NIOSSHUserAuthenticationOffer.Offer]

    init(user: String, password: String, key: NIOSSHPrivateKey?) {
        self.user = user
        offers = (key.map { [.privateKey(.init(privateKey: $0))] } ?? []) + (password.isEmpty ? [] : [.password(.init(password: password))])
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        while !offers.isEmpty {
            let offer = offers.removeFirst()
            switch offer {
            case .privateKey where availableMethods.contains(.publicKey), .password where availableMethods.contains(.password):
                nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: user, serviceName: "", offer: offer))
                return
            default:
                continue
            }
        }
        nextChallengePromise.fail(RemoteError.rejected)
    }
}

/// Puts the Mac's host key to the check, which may ask the person, and goes on or stops with its answer.
private nonisolated final class HostKeyVerifier: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let check: HostKeyCheck

    init(check: @escaping HostKeyCheck) { self.check = check }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        Task {
            if let error = await check(hostKey) { validationCompletePromise.fail(error) } else { validationCompletePromise.succeed() }
        }
    }
}

/// Says when the sign-in is over: the Mac let the account in, or the connection failed or closed first.
private nonisolated final class SignInWatcher: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    private let ready: EventLoopPromise<Void>

    init(ready: EventLoopPromise<Void>) { self.ready = ready }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { ready.succeed() }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        ready.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        ready.fail(RemoteError.closed)
        context.fireChannelInactive()
    }
}

// MARK: - A terminal

/// A shell with a terminal on the Mac: what is typed goes in, what it prints comes out, and its size follows the screen's.
nonisolated final class Shell: @unchecked Sendable {
    private let channel: Channel

    private init(channel: Channel) { self.channel = channel }

    /// Opens a login shell in a terminal `columns` wide and `rows` high, or `command` in it where one is given. `output`
    /// gets what it prints, on a network thread; `ended` is called once when it is over, with its exit status where the Mac
    /// gave one.
    static func open(on connection: SSHConnection, columns: Int, rows: Int, command: String? = nil,
                     output: @escaping @Sendable ([UInt8]) -> Void, ended: @escaping @Sendable (Int?) -> Void) async throws -> Shell {
        let channel = try await connection.session { ShellHandler(output: output, ended: ended) }
        // xterm-256color, as Terminal.app says: what the Mac's programs know best. The language, so zsh takes UTF-8;
        // macOS's sshd accepts LANG.
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm-256color", terminalCharacterWidth: columns, terminalRowHeight: rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:]))).get()
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "LANG", value: "en_US.UTF-8")).get()
        if let command {
            try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)).get()
        } else {
            try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true)).get()
        }
        return Shell(channel: channel)
    }

    func send(_ bytes: ArraySlice<UInt8>) {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    func resize(columns: Int, rows: Int) {
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: columns, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0), promise: nil)
    }

    func close() {
        channel.close(promise: nil)
    }
}

/// Hands on what the shell prints, its errors with it as a terminal shows them, and says when it ended.
private nonisolated final class ShellHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    private let output: @Sendable ([UInt8]) -> Void
    private let ended: @Sendable (Int?) -> Void
    private var status: Int?

    init(output: @escaping @Sendable ([UInt8]) -> Void, ended: @escaping @Sendable (Int?) -> Void) {
        self.output = output
        self.ended = ended
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(let buffer) = unwrapInboundIn(data).data else { return }
        output(Array(buffer.readableBytesView))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exit = event as? SSHChannelRequestEvent.ExitStatus { status = exit.exitStatus }
        if let event = event as? ChannelEvent, event == .inputClosed { context.close(promise: nil) }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        ended(status)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
