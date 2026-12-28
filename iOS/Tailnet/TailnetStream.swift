// The screen's connection across Fleet's own Tailscale: rootshell-vnc's byte stream (RFBConnection), on a socket the kit
// dialed. Reads block a thread of their own each, one at a time, and are asked for only as the screen needs bytes, so a
// screen that falls behind stops reading the Mac.

import Foundation
import RFBProtocol
import RFBTransport

/// rootshell-vnc's transportProvider while Fleet's own Tailscale carries the app's connections.
nonisolated func tailnetTransport(host: String, port: UInt16) async throws -> any RFBConnection {
    TailnetStream(host: host, port: port)
}

actor TailnetStream: RFBConnection {
    private let host: String
    private let port: UInt16
    private var socket: Int32 = -1
    private var buffer = Data()
    private var closing = false
    private var onDisconnect: (@Sendable (VNCProtocolError) -> Void)?
    private let reads = DispatchQueue(label: "tailnet.stream.read")
    private let writes = DispatchQueue(label: "tailnet.stream.write")

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func connect() async throws {
        guard socket < 0 else { return }
        do {
            socket = try await Tailnet.dial(host, Int(port))
        } catch {
            throw VNCProtocolError.ioError((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    func read(exactly count: Int) async throws -> Data {
        while buffer.count < count { try await fill(count - buffer.count) }
        let out = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(out)
    }

    func read(upTo maxCount: Int) async throws -> Data {
        if buffer.isEmpty { try await fill(maxCount) }
        let out = buffer.prefix(maxCount)
        buffer.removeFirst(out.count)
        return Data(out)
    }

    func send(_ data: Data) async throws {
        let socket = self.socket
        guard socket >= 0, !closing else { throw VNCProtocolError.connectionClosed }
        let failed: Bool = await withCheckedContinuation { done in
            writes.async {
                var failed = false
                data.withUnsafeBytes { raw in
                    var sent = 0
                    while sent < raw.count {
                        let wrote = Darwin.write(socket, raw.baseAddress! + sent, raw.count - sent)
                        if wrote < 0, errno == EINTR { continue }
                        if wrote <= 0 { failed = true; return }
                        sent += wrote
                    }
                }
                done.resume(returning: failed)
            }
        }
        if failed { throw lost() }
    }

    func close() async {
        guard !closing else { return }
        closing = true
        if socket >= 0 {
            shutdown(socket, SHUT_RDWR)             // wakes a read waiting on it
            let socket = self.socket
            reads.async { Darwin.close(socket) }    // after that read has returned
        }
    }

    func setDisconnectHandler(_ handler: (@Sendable (VNCProtocolError) -> Void)?) async {
        onDisconnect = handler
    }

    /// Reads what has arrived, at least a byte and at most `wanted` (64 KB at a time), into the buffer.
    private func fill(_ wanted: Int) async throws {
        let socket = self.socket
        guard socket >= 0, !closing else { throw VNCProtocolError.connectionClosed }
        let size = min(max(wanted, 1), 65536)
        let got: Data? = await withCheckedContinuation { done in
            reads.async {
                var bytes = [UInt8](repeating: 0, count: size)
                var count: Int
                repeat { count = Darwin.read(socket, &bytes, size) } while count < 0 && errno == EINTR
                done.resume(returning: count > 0 ? Data(bytes.prefix(count)) : nil)
            }
        }
        guard let got else { throw lost() }
        buffer.append(got)
    }

    private func lost() -> VNCProtocolError {
        let error = VNCProtocolError.connectionClosed
        if !closing {
            closing = true
            onDisconnect?(error)
        }
        return error
    }
}
