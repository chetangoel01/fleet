// The Mac's files over SFTP, version 3, the one macOS's sftp-server speaks: list a folder, read and write a file,
// make, rename and remove. Requests go out as packets with an id each, and many can be out at once: a download keeps
// sixteen reads in flight, which is what makes it fast over a tailnet's round trips.

import Foundation
import NIOCore
import NIOSSH

/// A file or folder on the Mac, as a folder's listing gives it.
nonisolated struct RemoteFile: Hashable, Identifiable, Sendable {
    var name: String
    var path: String
    var folder: Bool
    var link: Bool
    var size: UInt64?
    var modified: Date?
    var id: String { path }
}

nonisolated enum SFTPError: LocalizedError {
    case status(UInt32, String)
    case malformed

    var errorDescription: String? {
        switch self {
        case .status(2, _): "It is no longer there."
        case .status(3, _): "The Mac does not allow that here."
        case .status(_, let message) where !message.isEmpty: message
        case .status(let code, _): "The Mac refused (SFTP status \(code))."
        case .malformed: "The Mac's answer could not be read."
        }
    }
}

nonisolated final class SFTPClient: @unchecked Sendable {
    private let channel: Channel
    private let handler: SFTPHandler
    private static let chunk = 32 * 1024
    private static let inFlight = 16

    private init(channel: Channel, handler: SFTPHandler) {
        self.channel = channel
        self.handler = handler
    }

    /// Opens the Mac's sftp subsystem on the connection and agrees on version 3.
    static func open(on connection: SSHConnection) async throws -> SFTPClient {
        let handler = SFTPHandler()
        let channel = try await connection.session { handler }
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true)).get()
        let client = SFTPClient(channel: channel, handler: handler)
        var greeting = channel.allocator.buffer(capacity: 9)
        greeting.writeInteger(UInt32(5))
        greeting.writeInteger(Packet.initialize)
        greeting.writeInteger(UInt32(3))
        let hello = greeting
        _ = try await channel.eventLoop.flatSubmit { [channel] in
            let promise = channel.eventLoop.makePromise(of: Reply.self)
            handler.version = promise
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(hello)), promise: nil)
            return promise.futureResult
        }.get()
        return client
    }

    func close() {
        channel.close(promise: nil)
    }

    /// Calls `closed` once the channel has closed, whichever side closed it.
    func onClose(_ closed: @escaping @Sendable () -> Void) {
        channel.closeFuture.whenComplete { _ in closed() }
    }

    /// The full path of `path`: "." is the account's home folder.
    func realPath(_ path: String) async throws -> String {
        var reply = try await request(Packet.realPath) { $0.writeSSHString(path) }
        guard reply.type == Packet.name, let count = reply.body.readInteger(as: UInt32.self), count > 0,
              let name = reply.body.readSSHString() else { throw SFTPError.malformed }
        return name
    }

    /// A folder's files and folders, without "." and "..". A link is listed as what it points to: a link to a folder opens.
    func list(_ path: String) async throws -> [RemoteFile] {
        var reply = try await request(Packet.openFolder) { $0.writeSSHString(path) }
        let handle = try reply.handle()
        defer { Task { try? await self.closeHandle(handle) } }
        var files: [RemoteFile] = []
        while true {
            var reply = try await request(Packet.readFolder) { $0.writeSSHBytes(handle) }
            if reply.type == Packet.status, reply.code == 1 { break }       // end of the listing
            guard reply.type == Packet.name else { throw reply.failure }
            guard let count = reply.body.readInteger(as: UInt32.self) else { throw SFTPError.malformed }
            for _ in 0..<count {
                guard let name = reply.body.readSSHString(), reply.body.readSSHString() != nil,
                      let attributes = Attributes(&reply.body) else { throw SFTPError.malformed }
                if name == "." || name == ".." { continue }
                files.append(RemoteFile(name: name, path: Self.join(path, name), folder: attributes.folder, link: attributes.link,
                                        size: attributes.size, modified: attributes.modified))
            }
        }
        // What each link points to, so a link to a folder is a folder here, as it is in Finder.
        for index in files.indices where files[index].link {
            if let target = try? await attributes(files[index].path) {
                files[index].folder = target.folder
                files[index].size = target.size
            }
        }
        return files
    }

    /// What `path` is, following links.
    func attributes(_ path: String) async throws -> Attributes {
        var reply = try await request(Packet.stat) { $0.writeSSHString(path) }
        guard reply.type == Packet.attributes, let attributes = Attributes(&reply.body) else { throw reply.failure }
        return attributes
    }

    /// Copies the Mac's `path` to `file` on this iPhone, telling `progress` the bytes so far.
    func download(_ path: String, to file: URL, size: UInt64?, progress: @escaping @Sendable (UInt64) -> Void) async throws {
        var reply = try await request(Packet.open) {
            $0.writeSSHString(path)
            $0.writeInteger(UInt32(0x01))        // read
            $0.writeInteger(UInt32(0))           // no attributes
        }
        let handle = try reply.handle()
        defer { Task { try? await self.closeHandle(handle) } }
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }

        // Reads are asked for ahead, in order, and written where each belongs as it comes back. A short read is asked
        // again for its rest. A file whose size is not known (one the Mac makes up as it is read) is read one ask at a time.
        var pending: [(offset: UInt64, length: Int, reply: EventLoopFuture<Reply>)] = []
        var next: UInt64 = 0
        var done: UInt64 = 0
        var end = false
        func ask(_ offset: UInt64, _ length: Int) {
            pending.append((offset, length, send(Packet.read) {
                $0.writeSSHBytes(handle)
                $0.writeInteger(offset)
                $0.writeInteger(UInt32(length))
            }))
        }
        while true {
            while !end && pending.count < Self.inFlight && (size.map { next < $0 } ?? pending.isEmpty) {
                ask(next, Self.chunk)
                next += UInt64(Self.chunk)
            }
            guard !pending.isEmpty else { break }
            try Task.checkCancellation()
            let read = pending.removeFirst()
            var reply = try await read.reply.get()
            if reply.type == Packet.status, reply.code == 1 {           // past the end
                end = true
                continue
            }
            guard reply.type == Packet.data, let data = reply.body.readSSHBytes() else { throw reply.failure }
            try out.seek(toOffset: read.offset)
            try out.write(contentsOf: data)
            done += UInt64(data.count)
            progress(done)
            if data.isEmpty {
                end = true
            } else if data.count < read.length {
                if size != nil {
                    ask(read.offset + UInt64(data.count), read.length - data.count)
                } else {
                    next = read.offset + UInt64(data.count)
                }
            }
        }
    }

    /// Up to `length` bytes of the Mac's `path` from `offset`, fewer where the file ends first: what a preview shows,
    /// the start of a file or a log's end. Asked for in pieces, many at once, as a download is.
    func read(_ path: String, from offset: UInt64 = 0, length: Int) async throws -> Data {
        var reply = try await request(Packet.open) {
            $0.writeSSHString(path)
            $0.writeInteger(UInt32(0x01))        // read
            $0.writeInteger(UInt32(0))           // no attributes
        }
        let handle = try reply.handle()
        defer { Task { try? await self.closeHandle(handle) } }
        var buffer = Data(count: length)
        var limit = length          // where the file was found to end, from `offset`
        var pending: [(at: Int, length: Int, reply: EventLoopFuture<Reply>)] = []
        var next = 0
        func ask(_ at: Int, _ count: Int) {
            pending.append((at, count, send(Packet.read) {
                $0.writeSSHBytes(handle)
                $0.writeInteger(offset + UInt64(at))
                $0.writeInteger(UInt32(count))
            }))
        }
        while true {
            while pending.count < Self.inFlight && next < limit {
                let count = min(Self.chunk, limit - next)
                ask(next, count)
                next += count
            }
            guard !pending.isEmpty else { break }
            try Task.checkCancellation()
            let read = pending.removeFirst()
            var reply = try await read.reply.get()
            if reply.type == Packet.status, reply.code == 1 {           // past the end
                limit = min(limit, read.at)
                continue
            }
            guard reply.type == Packet.data, let data = reply.body.readSSHBytes() else { throw reply.failure }
            let count = min(data.count, max(0, limit - read.at))
            buffer.replaceSubrange(read.at ..< read.at + count, with: data.prefix(count))
            if data.isEmpty {
                limit = min(limit, read.at)
            } else if data.count < read.length && read.at + data.count < limit {
                ask(read.at + data.count, read.length - data.count)
            }
        }
        return buffer.prefix(limit)
    }

    /// Copies `file` from this iPhone to the Mac's `path`, replacing what is there, telling `progress` the bytes so far.
    func upload(_ file: URL, to path: String, progress: @escaping @Sendable (UInt64) -> Void) async throws {
        var reply = try await request(Packet.open) {
            $0.writeSSHString(path)
            $0.writeInteger(UInt32(0x02 | 0x08 | 0x10))       // write, create, truncate
            $0.writeInteger(UInt32(0x04))                     // with permissions: rw-r--r--, as Finder makes a file
            $0.writeInteger(UInt32(0o644))
        }
        let handle = try reply.handle()
        defer { Task { try? await self.closeHandle(handle) } }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var pending: [EventLoopFuture<Reply>] = []
        var offset: UInt64 = 0
        var done: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let data = try input.read(upToCount: Self.chunk) ?? Data()
            if !data.isEmpty {
                let at = offset
                pending.append(send(Packet.write) {
                    $0.writeSSHBytes(handle)
                    $0.writeInteger(at)
                    $0.writeSSHBytes(data)
                })
                offset += UInt64(data.count)
            }
            if pending.count >= Self.inFlight || (data.isEmpty && !pending.isEmpty) {
                let reply = try await pending.removeFirst().get()
                guard reply.type == Packet.status, reply.code == 0 else { throw reply.failure }
                done = min(done + UInt64(Self.chunk), offset)
                progress(done)
            }
            if data.isEmpty && pending.isEmpty { break }
        }
        progress(offset)
    }

    func makeFolder(_ path: String) async throws {
        try await expectOK(Packet.makeFolder) {
            $0.writeSSHString(path)
            $0.writeInteger(UInt32(0))
        }
    }

    func rename(_ path: String, to new: String) async throws {
        try await expectOK(Packet.rename) {
            $0.writeSSHString(path)
            $0.writeSSHString(new)
        }
    }

    /// Removes a file, or a folder with everything in it.
    func remove(_ file: RemoteFile) async throws {
        if file.folder && !file.link {
            for inside in try await list(file.path) { try await remove(inside) }
            try await expectOK(Packet.removeFolder) { $0.writeSSHString(file.path) }
        } else {
            try await expectOK(Packet.remove) { $0.writeSSHString(file.path) }
        }
    }

    static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    // MARK: - Packets

    private func closeHandle(_ handle: Data) async throws {
        try await expectOK(Packet.close) { $0.writeSSHBytes(handle) }
    }

    private func expectOK(_ type: UInt8, _ body: (inout ByteBuffer) -> Void) async throws {
        let reply = try await request(type, body)
        guard reply.type == Packet.status, reply.code == 0 else { throw reply.failure }
    }

    private func request(_ type: UInt8, _ body: (inout ByteBuffer) -> Void) async throws -> Reply {
        try await send(type, body).get()
    }

    /// Sends one request, framed with its length and an id of its own, and gives the future of its reply.
    private func send(_ type: UInt8, _ fill: (inout ByteBuffer) -> Void) -> EventLoopFuture<Reply> {
        var body = channel.allocator.buffer(capacity: 64)
        fill(&body)
        let payload = body, channel = channel, handler = handler
        return channel.eventLoop.flatSubmit {
            let id = handler.nextID()
            var packet = channel.allocator.buffer(capacity: payload.readableBytes + 9)
            packet.writeInteger(UInt32(payload.readableBytes + 5))
            packet.writeInteger(type)
            packet.writeInteger(id)
            packet.writeImmutableBuffer(payload)
            let promise = channel.eventLoop.makePromise(of: Reply.self)
            handler.pending[id] = promise
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(packet)), promise: nil)
            return promise.futureResult
        }
    }
}

/// SFTP's packet types, as version 3 numbers them.
private nonisolated enum Packet {
    static let initialize: UInt8 = 1, version: UInt8 = 2, open: UInt8 = 3, close: UInt8 = 4, read: UInt8 = 5, write: UInt8 = 6
    static let openFolder: UInt8 = 11, readFolder: UInt8 = 12, remove: UInt8 = 13, makeFolder: UInt8 = 14, removeFolder: UInt8 = 15
    static let realPath: UInt8 = 16, stat: UInt8 = 17, rename: UInt8 = 18
    static let status: UInt8 = 101, handle: UInt8 = 102, data: UInt8 = 103, name: UInt8 = 104, attributes: UInt8 = 105
}

/// A reply: its type, and what follows its id.
nonisolated struct Reply: Sendable {
    var type: UInt8
    var body: ByteBuffer

    /// A status reply's code: 0 for done, 1 for the end of a file or listing.
    var code: UInt32? {
        type == Packet.status ? body.getInteger(at: body.readerIndex, as: UInt32.self) : nil
    }

    /// The error a reply that is not the one hoped for stands for.
    var failure: Error {
        var body = body
        guard type == Packet.status, let code = body.readInteger(as: UInt32.self) else { return SFTPError.malformed }
        return SFTPError.status(code, body.readSSHString() ?? "")
    }

    mutating func handle() throws -> Data {
        guard type == Packet.handle, let handle = body.readSSHBytes() else { throw failure }
        return handle
    }
}

/// What a listing or a stat says of a file. Only what the pages show is kept.
nonisolated struct Attributes: Sendable {
    var size: UInt64?
    var permissions: UInt32?
    var modified: Date?

    var folder: Bool { (permissions ?? 0) & 0o170000 == 0o040000 }
    var link: Bool { (permissions ?? 0) & 0o170000 == 0o120000 }

    init?(_ buffer: inout ByteBuffer) {
        guard let flags = buffer.readInteger(as: UInt32.self) else { return nil }
        if flags & 0x01 != 0 { guard let size = buffer.readInteger(as: UInt64.self) else { return nil }; self.size = size }
        if flags & 0x02 != 0 { guard buffer.readInteger(as: UInt32.self) != nil, buffer.readInteger(as: UInt32.self) != nil else { return nil } }
        if flags & 0x04 != 0 { guard let permissions = buffer.readInteger(as: UInt32.self) else { return nil }; self.permissions = permissions }
        if flags & 0x08 != 0 {
            guard buffer.readInteger(as: UInt32.self) != nil, let modified = buffer.readInteger(as: UInt32.self) else { return nil }
            self.modified = Date(timeIntervalSince1970: TimeInterval(modified))
        }
        if flags & 0x8000_0000 != 0 {
            guard let count = buffer.readInteger(as: UInt32.self) else { return nil }
            for _ in 0..<count { guard buffer.readSSHString() != nil, buffer.readSSHString() != nil else { return nil } }
        }
    }
}

/// Cuts what the channel brings into packets by their lengths, and hands each reply to the request with its id.
private nonisolated final class SFTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    var pending: [UInt32: EventLoopPromise<Reply>] = [:]
    var version: EventLoopPromise<Reply>?
    private var buffer = ByteBuffer()
    private var lastID: UInt32 = 0

    func nextID() -> UInt32 {
        lastID &+= 1
        return lastID
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard message.type == .channel, case .byteBuffer(var bytes) = message.data else { return }
        buffer.writeBuffer(&bytes)
        while let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self), buffer.readableBytes >= Int(length) + 4 {
            buffer.moveReaderIndex(forwardBy: 4)
            guard var packet = buffer.readSlice(length: Int(length)), let type = packet.readInteger(as: UInt8.self) else { break }
            if type == Packet.version {
                version?.succeed(Reply(type: type, body: packet))
                version = nil
            } else if let id = packet.readInteger(as: UInt32.self), let promise = pending.removeValue(forKey: id) {
                promise.succeed(Reply(type: type, body: packet))
            }
        }
        buffer.discardReadBytes()
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(RemoteError.closed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error)
        context.close(promise: nil)
    }

    private func fail(_ error: Error) {
        version?.fail(error)
        version = nil
        for promise in pending.values { promise.fail(error) }
        pending.removeAll()
    }
}

private nonisolated extension ByteBuffer {
    mutating func writeSSHString(_ string: String) {
        writeSSHBytes(Data(string.utf8))
    }

    mutating func writeSSHBytes(_ data: Data) {
        writeInteger(UInt32(data.count))
        writeBytes(data)
    }

    mutating func readSSHBytes() -> Data? {
        guard let length = getInteger(at: readerIndex, as: UInt32.self), readableBytes >= Int(length) + 4 else { return nil }
        moveReaderIndex(forwardBy: 4)
        return readBytes(length: Int(length)).map { Data($0) }
    }

    mutating func readSSHString() -> String? {
        readSSHBytes().map { String(decoding: $0, as: UTF8.self) }
    }
}
