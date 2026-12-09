import Foundation
import Logging
import SSHProcess

/// An absolute path on the server, in server bytes.
///
/// It exists so that the path chokepoint (docs/design/security.md) holds at the type
/// level: the
/// initialiser is internal, so no module outside `SFTP` can make one, and inside `SFTP`
/// the only thing that makes one is `RealSFTPTransport`, by joining a validated
/// `RelativePath` to the canonical root. The wire client therefore has no API that takes
/// a string path, while still being a complete SFTP client underneath.
public struct SFTPServerPath: Sendable, Hashable, CustomStringConvertible {
    public let bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    /// A lossy display form, for logs. Never sent to a server.
    public var description: String { String(decoding: bytes, as: UTF8.self) }
}

/// An open file or directory handle. Opaque server bytes.
public struct SFTPFileHandle: Sendable, Hashable {
    let raw: Data
}

/// The reply to `limits@openssh.com`, which is what sizes the pipelining window
/// (docs/design/sftp.md).
public struct SFTPLimits: Sendable, Equatable {
    public var maxPacketLength: UInt64
    public var maxReadLength: UInt64
    public var maxWriteLength: UInt64
    public var maxOpenHandles: UInt64
}

/// The SFTP version 3 wire client (docs/design/sftp.md).
///
/// Owns one byte stream, one request-id space and one pipeline. Requests are matched to
/// replies by id, so several may be outstanding at once; the pipelining window is
/// bounded, every request carries a deadline, and a request that misses its deadline
/// takes the whole channel down with it, because a channel that missed one deadline has
/// nothing useful left to say (docs/design/sftp.md, and the exit classification in
/// docs/design/ssh.md).
public actor SFTPClient {

    public struct Configuration: Sendable {
        /// 20 s for metadata.
        public var metadataDeadline: Duration = .seconds(20)
        /// The fixed part of a transfer deadline, before the size scaling.
        public var transferBaseDeadline: Duration = .seconds(20)
        /// The size scaling: a request for N bytes gets `base + N / this` extra. Slow
        /// enough to survive a bad link, and re-armed by every chunk that lands, which is
        /// the deadline is "extended while bytes keep arriving".
        public var transferBytesPerSecond: Int = 32 * 1024
        /// The conservative window when the server offers no `limits@openssh.com`:
        /// 32 KB x 16.
        public var fallbackChunkSize = 32 * 1024
        public var windowRequests = 16
        /// A ceiling on everything outstanding on this channel at once, whatever the
        /// callers ask for. Soft: it is a gate on new requests, not a hard reservation.
        public var maxOutstandingRequests = 64
        /// How many `readdir` pages are asked for back to back: the same
        /// sixteen-request window a transfer uses, because `limits@openssh.com` sizes the
        /// *request* and says nothing at all about how many may be outstanding
        /// (`SQ-027`), and a directory handle is no different from a file handle in that
        /// respect. At the hundred names a page OpenSSH and `pkg/sftp` both send, a
        /// 10,000-entry directory is 101 requests: seven round trips at this depth,
        /// against fifty at a depth of two.
        public var readdirPipelineDepth = 16
        /// How often the deadline sweeper looks. Small enough that a 20 s deadline is
        /// accurate, large enough that a 1 GB transfer does not spend its time here.
        public var deadlineTick: Duration = .milliseconds(200)
        /// A packet larger than this is a desynchronised stream, not a big directory.
        public var maximumPacketLength = 64 * 1024 * 1024
        /// The clock every deadline above is measured on, by its `continuousTime()`, and the
        /// sweeper's tick sleeps on. Nil is `ContinuousClock` and `Task.sleep`, which is what
        /// the agent runs; a scenario passes its driven clock so a missed deadline happens in
        /// model time, and no step of its wall clock moves one.
        public var clock: (any TimeSource)?
        /// What every line the client logs starts with, followed by `: `. The agent sets
        /// the location's identifier, which is what `sshdrive logs <name>` looks for
        /// (docs/design/cli.md); nil logs the lines bare.
        public var label: String?

        public init() {}
    }

    // MARK: State

    private let stream: any ByteStream
    private let configuration: Configuration
    private let log = Log.sftp
    /// `configuration.label` as every logged line starts with it.
    private nonisolated var logPrefix: String { configuration.label.map { "\($0): " } ?? "" }

    private var nextRequestID: UInt32 = 1
    private var pending: [UInt32: PendingRequest] = [:]
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []

    /// The order requests were appended to the **outbox** in, recorded for the callers
    /// that ask for it.
    ///
    /// `readdir` is the only one, and it is not the same thing as the request id: an id is
    /// allocated before `acquireSlot`, so on a channel at its outstanding limit a request
    /// can carry a lower id than one that reached the wire ahead of it. A directory's
    /// pages are cut server-side and handed out in the order the questions arrive, so
    /// this is the only thing that can put them back together.
    private var wireSequence = 0
    private var wireOrder: [UInt32: Int] = [:]

    /// The most requests this channel has ever had outstanding at once.
    ///
    /// A pipeline's depth is invisible in its results - the same names come back either
    /// way - so this is what a test can assert on, and what a slow listing can be
    /// diagnosed with: a `readdir` window of one is a directory read one round trip per
    /// page.
    public private(set) var peakOutstandingRequests = 0

    private var inbound = [UInt8]()
    private var inboundStart = 0

    private var outbox: [Data] = []
    private var pumping = false

    private var readerTask: Task<Void, Never>?
    private var sweeperTask: Task<Void, Never>?

    private var versionWaiter: CheckedContinuation<UInt32, Error>?
    /// On `now()`'s scale, like every deadline here.
    private var versionDeadline: Double?
    /// SSH_FXP_VERSION carries no request id, so it cannot be registered before it is
    /// sent for the way every other reply is. It can therefore land while `connect` is
    /// still suspended inside the write of SSH_FXP_INIT, in which case there is no
    /// continuation to resume yet and the version has to be kept until there is. Losing
    /// it is indistinguishable from a server that never answers the handshake.
    private var receivedVersion: UInt32?

    private var deathError: SFTPError?
    private var handshakeDone = false

    public private(set) var serverVersion: UInt32 = 0
    /// Every extension name the server advertised, for the capability report
    /// (docs/design/cli.md).
    public private(set) var serverExtensionNames: [String] = []
    public private(set) var extensions: SFTPServerExtensions = []
    public private(set) var limits: SFTPLimits?

    private struct PendingRequest {
        let continuation: CheckedContinuation<SFTPReply, Error>
        let deadline: Double
    }

    /// Seconds on the deadline clock, which counts sleep: the configured one's
    /// `continuousTime()`, or `ContinuousClock` counted from the first reading in the
    /// process. Only differences are ever taken.
    private func now() -> Double {
        if let clock = configuration.clock { return clock.continuousTime() }
        return SFTPClient.seconds(ContinuousClock.now - SFTPClient.continuousOrigin)
    }

    private static let continuousOrigin = ContinuousClock.now

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
    }

    public init(stream: any ByteStream, configuration: Configuration = Configuration()) {
        self.stream = stream
        self.configuration = configuration
    }

    // MARK: Lifecycle

    /// Sends SSH_FXP_INIT, reads SSH_FXP_VERSION, records the extensions and, when the
    /// server offers it, asks for `limits@openssh.com`.
    public func connect() async throws {
        guard !handshakeDone else { return }
        startReader()
        startSweeper()

        var writer = SFTPPacketWriter(.initialize)
        writer.writeUInt32(3)
        versionDeadline = now() + SFTPClient.seconds(configuration.metadataDeadline)
        let version: UInt32
        do {
            try await stream.write(writer.finish())
            version = try await withCheckedThrowingContinuation { continuation in
                if let deathError {
                    continuation.resume(throwing: deathError)
                } else if let receivedVersion {
                    continuation.resume(returning: receivedVersion)
                } else {
                    versionWaiter = continuation
                }
            }
        } catch {
            die(with: (error as? SFTPError) ?? .connectionLost)
            throw error
        }
        versionDeadline = nil
        guard version >= 3 else {
            die(with: .badMessage)
            throw SFTPError.badMessage
        }
        serverVersion = version
        handshakeDone = true

        if extensions.contains(.limits) {
            // A server may advertise it and still refuse it; that is not fatal.
            limits = try? await requestLimits()
        }
        let names = serverExtensionNames.joined(separator: " ")
        log.info(
            "\(self.logPrefix, privacy: .public)SFTP v\(version, privacy: .public) ready; extensions: \(names, privacy: .public)"
        )
    }

    /// True until the channel dies.
    public var isAlive: Bool { deathError == nil }

    /// Reads `peakOutstandingRequests` and sets it back to what is outstanding now, so
    /// the next measurement is of the next thing the caller does and not of the
    /// handshake before it.
    @discardableResult
    public func takePeakOutstandingRequests() -> Int {
        let peak = peakOutstandingRequests
        peakOutstandingRequests = pending.count
        return peak
    }

    /// Closes the channel and fails everything outstanding.
    public func shutdown() async {
        die(with: .connectionLost)
        stream.close()
    }

    private func startReader() {
        guard readerTask == nil else { return }
        let stream = self.stream
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let chunk = try await stream.read(upTo: 256 * 1024)
                    guard let self else { return }
                    if chunk.isEmpty {
                        await self.die(with: .connectionLost)
                        return
                    }
                    await self.ingest(chunk)
                } catch {
                    await self?.die(with: (error as? SFTPError) ?? .connectionLost)
                    return
                }
            }
        }
    }

    private func startSweeper() {
        guard sweeperTask == nil else { return }
        let tick = configuration.deadlineTick
        let clock = configuration.clock
        sweeperTask = Task { [weak self] in
            while !Task.isCancelled {
                if let clock {
                    await clock.sleep(seconds: SFTPClient.seconds(tick))
                } else {
                    try? await Task.sleep(for: tick)
                }
                guard let self else { return }
                await self.expireOverdueRequests()
            }
        }
    }

    /// A request that misses its deadline fails and reports its channel dead. The agent
    /// maps that to `.serverUnreachable` and drops the master (docs/design/ssh.md);
    /// nothing here knows about masters.
    private func expireOverdueRequests() {
        let current = now()
        if let versionDeadline, current >= versionDeadline {
            self.versionDeadline = nil
            let waiter = versionWaiter
            versionWaiter = nil
            waiter?.resume(throwing: SFTPError.deadlineExceeded)
            die(with: .connectionLost)
            return
        }
        guard pending.values.contains(where: { current >= $0.deadline }) else { return }
        let overdue = pending.filter { current >= $0.value.deadline }
        for (id, request) in overdue {
            pending.removeValue(forKey: id)
            request.continuation.resume(throwing: SFTPError.deadlineExceeded)
        }
        log.error(
            "\(self.logPrefix, privacy: .public)SFTP request deadline missed; the channel is dead")
        // The request that missed reports `.deadlineExceeded` to its own caller, which
        // the agent turns into `.serverUnreachable`; everything after it sees a dead
        // channel.
        die(with: .connectionLost)
    }

    private func die(with error: SFTPError) {
        guard deathError == nil else { return }
        deathError = error
        readerTask?.cancel()
        sweeperTask?.cancel()
        // The reader thread is parked in read(2) until the stream goes; closing it is
        // what actually ends the loop, cancellation only stops the next iteration.
        stream.close()
        let waiter = versionWaiter
        versionWaiter = nil
        waiter?.resume(throwing: error)
        let outstanding = pending
        pending.removeAll()
        for (_, request) in outstanding {
            request.continuation.resume(throwing: SFTPError.connectionLost)
        }
        wireOrder.removeAll()
        let waiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    // MARK: Inbound

    private func ingest(_ chunk: Data) {
        inbound.append(contentsOf: chunk)
        while true {
            let available = inbound.count - inboundStart
            guard available >= 4 else { break }
            let length =
                Int(inbound[inboundStart]) << 24 | Int(inbound[inboundStart + 1]) << 16
                | Int(inbound[inboundStart + 2]) << 8 | Int(inbound[inboundStart + 3])
            guard length > 0, length <= configuration.maximumPacketLength else {
                log.error(
                    "\(self.logPrefix, privacy: .public)SFTP packet length \(length, privacy: .public) is out of range")
                die(with: .badMessage)
                return
            }
            guard available >= 4 + length else { break }
            let body = Array(inbound[(inboundStart + 4)..<(inboundStart + 4 + length)])
            inboundStart += 4 + length
            dispatch(body)
            if deathError != nil { return }
        }
        if inboundStart == inbound.count {
            inbound.removeAll(keepingCapacity: true)
            inboundStart = 0
        } else if inboundStart > 1024 * 1024 {
            inbound.removeFirst(inboundStart)
            inboundStart = 0
        }
    }

    private func dispatch(_ body: [UInt8]) {
        var reader = SFTPPacketReader(body)
        do {
            let rawType = try reader.readByte()
            guard let type = SFTPPacketType(rawValue: rawType) else {
                // An unknown reply type we cannot attribute to a request would desync the
                // pipeline, so it is fatal rather than ignored.
                throw SFTPError.badMessage
            }
            if type == .version {
                let version = try reader.readUInt32()
                var names: [String] = []
                var set: SFTPServerExtensions = []
                while reader.remaining > 0 {
                    let name = try reader.readText()
                    _ = try reader.readString()
                    names.append(name)
                    switch name {
                    case SFTPExtensionName.posixRename: set.insert(.posixRename)
                    case SFTPExtensionName.statvfs: set.insert(.statvfs)
                    case SFTPExtensionName.fsync: set.insert(.fsync)
                    case SFTPExtensionName.limits: set.insert(.limits)
                    case SFTPExtensionName.lsetstat: set.insert(.lsetstat)
                    default: break
                    }
                }
                serverExtensionNames = names
                extensions = set
                receivedVersion = version
                let waiter = versionWaiter
                versionWaiter = nil
                waiter?.resume(returning: version)
                return
            }

            let id = try reader.readUInt32()
            let reply: SFTPReply
            switch type {
            case .status:
                let rawCode = try reader.readUInt32()
                // Some servers stop after the code; both shapes are legal in the wild.
                let message = reader.remaining > 0 ? ((try? reader.readText()) ?? "") : ""
                let code = SFTPStatusCode(rawValue: rawCode) ?? .failure
                reply = .status(code, message)
            case .handle:
                reply = .handle(try reader.readString())
            case .data:
                reply = .data(try reader.readString())
            case .attrs:
                reply = .attributes(try reader.readAttributes())
            case .name:
                let count = try reader.readUInt32()
                var entries: [SFTPNameReplyEntry] = []
                entries.reserveCapacity(Int(min(count, 4096)))
                for _ in 0..<count {
                    let filename = try reader.readString()
                    let longname = try reader.readString()
                    let attributes = try reader.readAttributes()
                    entries.append(
                        SFTPNameReplyEntry(
                            filename: filename, longname: longname, attributes: attributes))
                }
                reply = .name(entries)
            case .extendedReply:
                reply = .extendedReply(Data(body[reader.consumedCount...]))
            default:
                throw SFTPError.badMessage
            }
            complete(id: id, with: .success(reply))
        } catch {
            log.error(
                "\(self.logPrefix, privacy: .public)SFTP reply could not be parsed; the channel is dead")
            die(with: .badMessage)
        }
    }

    private func complete(id: UInt32, with result: Result<SFTPReply, Error>) {
        guard let request = pending.removeValue(forKey: id) else {
            // A reply to a request that already failed its deadline. Dropping it is safe:
            // the channel is dead by then anyway.
            return
        }
        request.continuation.resume(with: result)
        releaseSlots()
    }

    private func releaseSlots() {
        while !slotWaiters.isEmpty && pending.count < configuration.maxOutstandingRequests {
            slotWaiters.removeFirst().resume()
        }
    }

    // MARK: Outbound

    private func allocateRequestID() -> UInt32 {
        let id = nextRequestID
        // 0 is reserved by nothing in particular, but skipping it keeps logs readable.
        nextRequestID = nextRequestID == UInt32.max ? 1 : nextRequestID + 1
        return id
    }

    private func acquireSlot() async {
        guard pending.count >= configuration.maxOutstandingRequests else { return }
        await withCheckedContinuation { continuation in
            slotWaiters.append(continuation)
        }
    }

    /// Enqueues a finished packet. The outbox preserves the order requests were made in
    /// and coalesces whatever piled up during one write into a single `write`, which is
    /// most of the difference between a pipelined transfer and a slow one.
    private func enqueue(_ packet: Data) {
        outbox.append(packet)
        guard !pumping else { return }
        pumping = true
        Task { await self.pump() }
    }

    private func pump() async {
        while !outbox.isEmpty {
            let batch = outbox
            outbox.removeAll(keepingCapacity: true)
            var joined = Data()
            joined.reserveCapacity(batch.reduce(0) { $0 + $1.count })
            for packet in batch { joined.append(packet) }
            do {
                try await stream.write(joined)
            } catch {
                pumping = false
                die(with: .connectionLost)
                return
            }
        }
        pumping = false
    }

    /// The one place a request goes out and a reply comes back.
    private func send(
        _ writer: SFTPPacketWriter, id: UInt32, deadline: Duration,
        recordingWireOrder: Bool = false
    ) async throws -> SFTPReply {
        if let deathError { throw deathError }
        // Cancelling the extension's `Progress` cancels the transfer's Task,
        // and the agent abandons the SFTP requests in flight. A request already on the
        // wire is answered and dropped - the channel is shared and the wire has no
        // cancel - but nothing new is sent, which for a pipelined transfer means the
        // cancel takes effect within one chunk.
        if Task.isCancelled { throw SFTPError.cancelled }
        await acquireSlot()
        if let deathError { throw deathError }
        if Task.isCancelled { throw SFTPError.cancelled }
        let packet = writer.finish()
        let instant = now() + SFTPClient.seconds(deadline)
        return try await withCheckedThrowingContinuation { continuation in
            // Registering before the packet reaches the outbox is what makes a reply
            // that arrives during the write impossible to lose.
            pending[id] = PendingRequest(continuation: continuation, deadline: instant)
            peakOutstandingRequests = max(peakOutstandingRequests, pending.count)
            if recordingWireOrder {
                wireSequence += 1
                wireOrder[id] = wireSequence
            }
            enqueue(packet)
        }
    }

    private func metadataRequest(_ type: SFTPPacketType, _ build: (inout SFTPPacketWriter) -> Void)
        async throws -> SFTPReply
    {
        let id = allocateRequestID()
        var writer = SFTPPacketWriter(type, requestID: id)
        build(&writer)
        return try await send(writer, id: id, deadline: configuration.metadataDeadline)
    }

    private func transferDeadline(forBytes bytes: Int) -> Duration {
        configuration.transferBaseDeadline
            + .seconds(Double(bytes) / Double(max(1, configuration.transferBytesPerSecond)))
    }

    // MARK: Metadata operations

    public func realpath(_ path: SFTPServerPath) async throws -> Data {
        let reply = try await metadataRequest(.realpath) { $0.writeString(path.bytes) }
        guard let first = try reply.expectNames().first else { throw SFTPError.badMessage }
        return first.filename
    }

    public func lstat(_ path: SFTPServerPath) async throws -> SFTPFileAttributes {
        let reply = try await metadataRequest(.lstat) { $0.writeString(path.bytes) }
        return try reply.expectAttributes().fileAttributes()
    }

    public func stat(_ path: SFTPServerPath) async throws -> SFTPFileAttributes {
        let reply = try await metadataRequest(.stat) { $0.writeString(path.bytes) }
        return try reply.expectAttributes().fileAttributes()
    }

    public func fstat(_ handle: SFTPFileHandle) async throws -> SFTPFileAttributes {
        let reply = try await metadataRequest(.fstat) { $0.writeString(handle.raw) }
        return try reply.expectAttributes().fileAttributes()
    }

    public func setstat(_ path: SFTPServerPath, _ attributes: SFTPSettableAttributes) async throws {
        let reply = try await metadataRequest(.setstat) {
            $0.writeString(path.bytes)
            $0.writeAttributes(attributes)
        }
        try reply.expectOK()
    }

    public func fsetstat(_ handle: SFTPFileHandle, _ attributes: SFTPSettableAttributes) async throws
    {
        let reply = try await metadataRequest(.fsetstat) {
            $0.writeString(handle.raw)
            $0.writeAttributes(attributes)
        }
        try reply.expectOK()
    }

    /// `lsetstat@openssh.com`: setstat that does not follow a symlink. Falls back to
    /// nothing: the caller decides whether a plain setstat is acceptable.
    public func lsetstat(_ path: SFTPServerPath, _ attributes: SFTPSettableAttributes) async throws {
        guard extensions.contains(.lsetstat) else { throw SFTPError.operationUnsupported }
        let reply = try await metadataRequest(.extended) {
            $0.writeString(SFTPExtensionName.lsetstat)
            $0.writeString(path.bytes)
            $0.writeAttributes(attributes)
        }
        try reply.expectOK()
    }

    public func mkdir(_ path: SFTPServerPath, mode: UInt32) async throws {
        let reply = try await metadataRequest(.mkdir) {
            $0.writeString(path.bytes)
            $0.writeAttributes(SFTPSettableAttributes(permissions: mode))
        }
        try reply.expectOK()
    }

    public func rmdir(_ path: SFTPServerPath) async throws {
        let reply = try await metadataRequest(.rmdir) { $0.writeString(path.bytes) }
        try reply.expectOK()
    }

    public func remove(_ path: SFTPServerPath) async throws {
        let reply = try await metadataRequest(.remove) { $0.writeString(path.bytes) }
        try reply.expectOK()
    }

    /// The plain, non-overwriting rename (docs/design/writes.md).
    public func rename(_ source: SFTPServerPath, to destination: SFTPServerPath) async throws {
        let reply = try await metadataRequest(.rename) {
            $0.writeString(source.bytes)
            $0.writeString(destination.bytes)
        }
        try reply.expectOK()
    }

    /// `posix-rename@openssh.com`: overwrites the destination atomically.
    public func posixRename(_ source: SFTPServerPath, to destination: SFTPServerPath) async throws {
        guard extensions.contains(.posixRename) else { throw SFTPError.operationUnsupported }
        let reply = try await metadataRequest(.extended) {
            $0.writeString(SFTPExtensionName.posixRename)
            $0.writeString(source.bytes)
            $0.writeString(destination.bytes)
        }
        try reply.expectOK()
    }

    public func readlink(_ path: SFTPServerPath) async throws -> Data {
        let reply = try await metadataRequest(.readlink) { $0.writeString(path.bytes) }
        guard let first = try reply.expectNames().first else { throw SFTPError.badMessage }
        return first.filename
    }

    /// OpenSSH's SSH2_FXP_SYMLINK takes `targetpath` first and `linkpath`
    /// second, the opposite order from the draft that defines it. A client that talks to
    /// `sftp-server` has to match OpenSSH, so that is what goes on the wire here, and it
    /// is the one place in this file where the draft is deliberately disobeyed.
    public func symlink(target: Data, at linkPath: SFTPServerPath) async throws {
        let reply = try await metadataRequest(.symlink) {
            $0.writeString(target)
            $0.writeString(linkPath.bytes)
        }
        try reply.expectOK()
    }

    /// `statvfs@openssh.com`. This is the second question to ask when a bare FAILURE
    /// might have been ENOSPC or EDQUOT (docs/design/sftp.md).
    public func statvfs(_ path: SFTPServerPath) async throws -> SFTPFilesystemStats {
        guard extensions.contains(.statvfs) else { throw SFTPError.operationUnsupported }
        let reply = try await metadataRequest(.extended) {
            $0.writeString(SFTPExtensionName.statvfs)
            $0.writeString(path.bytes)
        }
        var reader = SFTPPacketReader(try reply.expectExtendedReply())
        let preferredIOSize = try reader.readUInt64()  // f_bsize
        let fragmentSize = try reader.readUInt64()  // f_frsize
        // POSIX counts `f_blocks` and `f_bavail` in `f_frsize` units. `f_bsize` is only the
        // preferred I/O size: equal on most Linux filesystems, 4161536 against 4096 on APFS,
        // which multiplied out is a thousand times the disk. Zero means a server that left
        // the field unset.
        let blockSize = fragmentSize != 0 ? fragmentSize : preferredIOSize
        let totalBlocks = try reader.readUInt64()
        _ = try reader.readUInt64()  // f_bfree
        let availableBlocks = try reader.readUInt64()
        let totalInodes = try reader.readUInt64()
        _ = try reader.readUInt64()  // f_ffree
        let availableInodes = try reader.readUInt64()
        return SFTPFilesystemStats(
            blockSize: blockSize, totalBlocks: totalBlocks, availableBlocks: availableBlocks,
            totalInodes: totalInodes, availableInodes: availableInodes)
    }

    /// `fsync@openssh.com`, on an open handle. Used at the end of an upload so the
    /// rename that follows cannot promote a half-written file (docs/design/writes.md).
    public func fsync(_ handle: SFTPFileHandle) async throws {
        guard extensions.contains(.fsync) else { throw SFTPError.operationUnsupported }
        let reply = try await metadataRequest(.extended) {
            $0.writeString(SFTPExtensionName.fsync)
            $0.writeString(handle.raw)
        }
        try reply.expectOK()
    }

    private func requestLimits() async throws -> SFTPLimits {
        let reply = try await metadataRequest(.extended) {
            $0.writeString(SFTPExtensionName.limits)
        }
        var reader = SFTPPacketReader(try reply.expectExtendedReply())
        return SFTPLimits(
            maxPacketLength: try reader.readUInt64(),
            maxReadLength: try reader.readUInt64(),
            maxWriteLength: try reader.readUInt64(),
            maxOpenHandles: try reader.readUInt64())
    }

    // MARK: Handles

    public func open(
        _ path: SFTPServerPath, flags: SFTPOpenFlags,
        attributes: SFTPSettableAttributes = .none
    ) async throws -> SFTPFileHandle {
        let reply = try await metadataRequest(.open) {
            $0.writeString(path.bytes)
            $0.writeUInt32(flags.rawValue)
            $0.writeAttributes(attributes)
        }
        return SFTPFileHandle(raw: try reply.expectHandle())
    }

    public func opendir(_ path: SFTPServerPath) async throws -> SFTPFileHandle {
        let reply = try await metadataRequest(.opendir) { $0.writeString(path.bytes) }
        return SFTPFileHandle(raw: try reply.expectHandle())
    }

    public func close(_ handle: SFTPFileHandle) async throws {
        let reply = try await metadataRequest(.close) { $0.writeString(handle.raw) }
        try reply.expectOK()
    }

    // MARK: Directory listing

    /// One `readdir` page, with the place in the wire order the question went out at.
    /// A `nil` page means the server said EOF.
    private func readdirPage(_ handle: SFTPFileHandle) async throws
        -> (order: Int, page: [SFTPNameReplyEntry]?)
    {
        let id = allocateRequestID()
        var writer = SFTPPacketWriter(.readdir, requestID: id)
        writer.writeString(handle.raw)
        let reply: SFTPReply
        do {
            reply = try await send(
                writer, id: id, deadline: configuration.metadataDeadline, recordingWireOrder: true)
        } catch {
            // The map is keyed by request id and read after the reply, so it is the one
            // thing here that has to be swept on the way out as well.
            wireOrder.removeValue(forKey: id)
            throw error
        }
        let order = wireOrder.removeValue(forKey: id) ?? Int(id)
        if case .status(let code, let message) = reply {
            if code == .endOfFile { return (order, nil) }
            if let error = code.asError(message: message) { throw error }
        }
        return (order, try reply.expectNames())
    }

    /// The whole of a directory. Pages are asked for back to back, and
    /// `.` and `..` are dropped here rather than by every caller.
    public func listDirectory(_ path: SFTPServerPath) async throws -> [SFTPDirectoryEntry] {
        let handle = try await opendir(path)
        do {
            let entries = try await pagedReaddir(handle)
            try? await close(handle)
            return entries
        } catch {
            try? await close(handle)
            throw error
        }
    }

    /// The pipelined page loop: a window of `readdirPipelineDepth` `SSH_FXP_READDIR`s on
    /// the one handle, drained, and asked again until the server says EOF.
    ///
    /// Three details are load-bearing.
    ///
    /// - **A window, not a fan-out per page.** The whole window goes out before anything
    ///   comes back, so a directory of `depth` pages or fewer - which is nearly every
    ///   directory anyone opens - is *one* round trip, and a directory of a hundred pages
    ///   is seven rather than fifty.
    /// - **Pages are reassembled in the order the questions went out, not the order the
    ///   answers arrive.** A directory's pages are cut server-side and handed out in
    ///   arrival order, and nothing about a pipelined channel promises the client will
    ///   process the replies in that order: the window is filled by concurrent child
    ///   tasks, and which of them reaches the outbox first is the scheduler's business.
    ///   Merging in completion order really does shuffle a listing (measured against
    ///   `FakeSFTPServer`), and a listing's order is not ours to shuffle:
    ///   a collision between two *new* names is broken by the order the listing reported
    ///   them (docs/design/names-and-attributes.md), so the shown name would flip between
    ///   two listings of a directory nothing has touched.
    /// - **The over-issue past EOF is the price of the window and is bounded by it.** The
    ///   last batch of a directory is answered with EOF - a status, not a failure, and
    ///   dropped here - at most `depth - 1` times.
    private func pagedReaddir(_ handle: SFTPFileHandle) async throws -> [SFTPDirectoryEntry] {
        let depth = max(
            1, min(configuration.readdirPipelineDepth, configuration.maxOutstandingRequests))
        var pages: [(order: Int, page: [SFTPNameReplyEntry])] = []
        var finished = false
        while !finished {
            try await withThrowingTaskGroup(of: (Int, [SFTPNameReplyEntry]?).self) { group in
                for _ in 0..<depth {
                    group.addTask { try await self.readdirPage(handle) }
                }
                while let (order, page) = try await group.next() {
                    guard let page else {
                        finished = true
                        continue
                    }
                    pages.append((order, page))
                }
            }
        }

        pages.sort { $0.order < $1.order }
        var out: [SFTPDirectoryEntry] = []
        out.reserveCapacity(pages.reduce(0) { $0 + $1.page.count })
        for (_, page) in pages {
            for entry in page {
                if entry.filename == Data(".".utf8) || entry.filename == Data("..".utf8) {
                    continue
                }
                out.append(
                    SFTPDirectoryEntry(
                        name: entry.filename,
                        attributes: entry.attributes.fileAttributes(
                            fallbackType: entry.typeFromLongname)))
            }
        }
        return out
    }

    // MARK: Transfers

    private struct ChunkResult: Sendable {
        let offset: UInt64
        let requested: Int
        let data: Data
        let atEnd: Bool
    }

    private var readChunkSize: Int {
        guard let limits, limits.maxReadLength > 0 else { return configuration.fallbackChunkSize }
        return Int(min(limits.maxReadLength, 255 * 1024))
    }

    private var writeChunkSize: Int {
        guard let limits, limits.maxWriteLength > 0 else { return configuration.fallbackChunkSize }
        var size = Int(min(limits.maxWriteLength, 255 * 1024))
        if limits.maxPacketLength > 1024 {
            size = min(size, Int(limits.maxPacketLength) - 1024)
        }
        return max(1024, size)
    }

    private func readChunk(handle: SFTPFileHandle, offset: UInt64, length: Int) async throws
        -> ChunkResult
    {
        let id = allocateRequestID()
        var writer = SFTPPacketWriter(.read, requestID: id)
        writer.writeString(handle.raw)
        writer.writeUInt64(offset)
        writer.writeUInt32(UInt32(length))
        let reply = try await send(writer, id: id, deadline: transferDeadline(forBytes: length))
        switch reply {
        case .data(let data):
            return ChunkResult(offset: offset, requested: length, data: data, atEnd: false)
        case .status(let code, let message):
            if code == .endOfFile {
                return ChunkResult(offset: offset, requested: length, data: Data(), atEnd: true)
            }
            throw code.asError(message: message) ?? SFTPError.badMessage
        default:
            throw SFTPError.badMessage
        }
    }

    /// Pipelined read. `length` of nil means "to end of file".
    ///
    /// `receiver` is called with the absolute offset of each chunk, in whatever order the
    /// chunks land: the window is what bounds memory, so a caller streaming to disk never
    /// holds the whole file. Returns the number of bytes delivered.
    @discardableResult
    public func read(
        handle: SFTPFileHandle,
        offset: UInt64,
        length: UInt64?,
        window requestedWindow: Int? = nil,
        receiver: (UInt64, Data) async -> Void
    ) async throws -> UInt64 {
        let chunk = readChunkSize
        // Transfers interleave on the bulk channel and the scheduler splits
        // the pipelined window between them, so a running transfer is told its share
        // rather than taking all sixteen.
        let window = max(1, min(requestedWindow ?? configuration.windowRequests, configuration.windowRequests))
        let end: UInt64? = length.map { offset + $0 }
        var nextOffset = offset
        var endOfFileAt: UInt64?
        var delivered: UInt64 = 0

        func nextRequest() -> (UInt64, Int)? {
            if let end, nextOffset >= end { return nil }
            if let endOfFileAt, nextOffset >= endOfFileAt { return nil }
            var size = chunk
            if let end { size = Int(min(UInt64(size), end - nextOffset)) }
            guard size > 0 else { return nil }
            let start = nextOffset
            nextOffset += UInt64(size)
            return (start, size)
        }

        try await withThrowingTaskGroup(of: ChunkResult.self) { group in
            var inFlight = 0
            while inFlight < window, let request = nextRequest() {
                group.addTask {
                    try await self.readChunk(
                        handle: handle, offset: request.0, length: request.1)
                }
                inFlight += 1
            }
            while inFlight > 0 {
                guard let result = try await group.next() else { break }
                inFlight -= 1
                if Task.isCancelled { throw SFTPError.cancelled }
                if result.atEnd {
                    endOfFileAt = min(endOfFileAt ?? UInt64.max, result.offset)
                }
                if !result.data.isEmpty {
                    delivered += UInt64(result.data.count)
                    await receiver(result.offset, result.data)
                    // A short read is legal before EOF; ask for the rest before anything
                    // new, so the gap cannot be mistaken for the end of the file.
                    if result.data.count < result.requested {
                        let resumeOffset = result.offset + UInt64(result.data.count)
                        let resumeLength = result.requested - result.data.count
                        group.addTask {
                            try await self.readChunk(
                                handle: handle, offset: resumeOffset, length: resumeLength)
                        }
                        inFlight += 1
                        continue
                    }
                }
                while inFlight < window, let request = nextRequest() {
                    group.addTask {
                        try await self.readChunk(
                            handle: handle, offset: request.0, length: request.1)
                    }
                    inFlight += 1
                }
            }
        }
        return delivered
    }

    /// Pipelined read into one `Data`, in offset order.
    public func readAll(
        handle: SFTPFileHandle, offset: UInt64, length: UInt64?, window: Int? = nil
    ) async throws -> Data {
        let box = ChunkBox()
        try await read(handle: handle, offset: offset, length: length, window: window) {
            chunkOffset, data in
            box.add(offset: chunkOffset, data: data)
        }
        return box.assembled()
    }

    private func writeChunk(handle: SFTPFileHandle, offset: UInt64, data: Data) async throws {
        let id = allocateRequestID()
        var writer = SFTPPacketWriter(.write, requestID: id)
        writer.writeString(handle.raw)
        writer.writeUInt64(offset)
        writer.writeString(data)
        let reply = try await send(
            writer, id: id, deadline: transferDeadline(forBytes: data.count))
        try reply.expectOK()
    }

    /// Pipelined write, `windowRequests` chunks in flight, or the scheduler's share of
    /// them.
    public func write(
        handle: SFTPFileHandle, offset: UInt64, data: Data, window requestedWindow: Int? = nil
    ) async throws {
        let chunk = writeChunkSize
        let window = max(1, min(requestedWindow ?? configuration.windowRequests, configuration.windowRequests))
        var cursor = 0

        func nextRequest() -> (UInt64, Data)? {
            guard cursor < data.count else { return nil }
            let size = min(chunk, data.count - cursor)
            let start = data.index(data.startIndex, offsetBy: cursor)
            let piece = Data(data[start..<data.index(start, offsetBy: size)])
            let at = offset + UInt64(cursor)
            cursor += size
            return (at, piece)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var inFlight = 0
            while inFlight < window, let request = nextRequest() {
                group.addTask {
                    try await self.writeChunk(
                        handle: handle, offset: request.0, data: request.1)
                }
                inFlight += 1
            }
            while inFlight > 0 {
                _ = try await group.next()
                inFlight -= 1
                if Task.isCancelled { throw SFTPError.cancelled }
                while inFlight < window, let request = nextRequest() {
                    group.addTask {
                        try await self.writeChunk(
                            handle: handle, offset: request.0, data: request.1)
                    }
                    inFlight += 1
                }
            }
        }
    }

    // MARK: Test seams

    /// How many requests are outstanding right now. The pipelining tests assert on this.
    var outstandingRequestCount: Int { pending.count }
}

/// Collects out-of-order chunks and puts them back in offset order.
private final class ChunkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pieces: [(UInt64, Data)] = []

    func add(offset: UInt64, data: Data) {
        lock.lock()
        pieces.append((offset, data))
        lock.unlock()
    }

    func assembled() -> Data {
        lock.lock()
        let sorted = pieces.sorted { $0.0 < $1.0 }
        lock.unlock()
        var out = Data()
        out.reserveCapacity(sorted.reduce(0) { $0 + $1.1.count })
        for (_, data) in sorted { out.append(data) }
        return out
    }
}
