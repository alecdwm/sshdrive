import AgentCore
import AgentRuntime
import Config
import Foundation
import SFTP
import XPCProtocols
import SSHProcess
import Secrets

/// A point every caller waits at until the scenario releases it, once. After `release()`
/// it is open for good, so a hold shared by several connections stops only the first
/// caller that reaches it while it is closed, and every one after the release passes.
public final class AsyncHold: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// How many callers are parked here now.
    public var waiters: Int { lock.withLock { waiting.count } }

    public func wait() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock { () -> Bool in
                if released { return true }
                waiting.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }

    public func release() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { waiting = [] }
            return waiting
        }
        for continuation in parked { continuation.resume() }
    }
}

/// One location's connection, without an `ssh` (the `TransportLauncher` seam,
/// docs/design/testing.md).
///
/// It is an `SFTPTransport` forwarding to whatever double the scenario handed it - the
/// existing `SFTP.FakeTransport` by default, or `ServerModel.FakeSFTPServer` over a real
/// wire once that exists - plus the three things the layers above a transport ask a *live
/// connection* for: the channel budget, the probe, and the master an exec channel would be
/// opened on.
///
/// `execMaster` is nil, and that is not a gap: "no exec channel" is a real state of a real
/// location (a `MaxSessions` of 1, a `ForceCommand internal-sftp` account), and every tier
/// above 0 already refuses itself when there is none. A scenario that needs a shell needs
/// `ServerModel.FakeExecChannel`, an exec channel whose far end is a real POSIX shell.
public final class FakeLiveConnection: LiveConnection, @unchecked Sendable {
    private let inner: any SFTPTransport
    public let budget: ChannelBudget
    public let probe: ServerProbe.Result
    public let transfersShareMetadataChannel: Bool
    public let uploadTag: String
    private let lock = NSLock()
    private var _alive = true
    private var _shutdowns = 0
    private var _statvfs = 0
    private var _aliveChecks = 0
    private var _readlinks = 0
    private var _readlinksInFlight = 0
    private var _peakReadlinksInFlight = 0
    private var _calls = 0

    /// Links whose `readlink` this connection refuses, by path. A link whose target
    /// cannot be read is omitted from enumeration (docs/design/symlinks.md); what a
    /// scenario needs from this is the other half - that one refusal cannot fail the
    /// listing it was found in.
    public var readlinkFailures: Set<String> = []
    /// Held inside every `readlink` before it is answered.
    ///
    /// A listing reads its links through the SFTP window rather than one at a time,
    /// and a fake that answers without ever suspending cannot show the difference: the
    /// calls would be serialised by the executor whatever the caller did. A delay is what
    /// makes the high-water mark below mean something.
    public var readlinkDelay: Duration?
    /// Held inside `shutdown()` before it is counted. A real `-O exit` takes a moment,
    /// and anything that awaits a drop is suspended for that moment; this is how a
    /// scenario holds it open while something else runs.
    public var shutdownHold: AsyncHold?

    public init(
        transport: any SFTPTransport,
        budget: ChannelBudget = .unrestricted,
        probe: ServerProbe.Result = ServerProbe.Result(),
        transfersShareMetadataChannel: Bool = false,
        uploadTag: String = "00000000"
    ) {
        self.inner = transport
        self.budget = budget
        self.probe = probe
        self.transfersShareMetadataChannel = transfersShareMetadataChannel
        self.uploadTag = uploadTag
    }

    /// How many times `-O exit` was run on this connection.
    /// `sleepDropsAndWakeRestoresEveryMaster` counts it: the will-sleep drop takes every
    /// master, and the wake brings up new ones.
    public var shutdownCount: Int { lock.lock(); defer { lock.unlock() }; return _shutdowns }

    /// How many `statvfs` calls reached this connection. The free-space figure `status`
    /// prints is taken at probe time and read from `capabilities.json` afterwards, so
    /// `status` must never move this number.
    public var statvfsCount: Int { lock.lock(); defer { lock.unlock() }; return _statvfs }

    /// How many liveness checks reached this connection. On a real one this is
    /// `SSHBackedTransport.isMasterAlive()` -> `SSHMaster.check()`, which spawns
    /// `ssh -O check` and waits up to ten seconds for it; `status` answers online/offline
    /// from the gate instead and must never move this number.
    public var aliveCheckCount: Int { lock.lock(); defer { lock.unlock() }; return _aliveChecks }

    /// Synchronous on purpose: an `NSLock` may not be taken in an `async` function.
    private func noteReadlink(started: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard started else {
            _readlinksInFlight -= 1
            return
        }
        _readlinks += 1
        _readlinksInFlight += 1
        _peakReadlinksInFlight = max(_peakReadlinksInFlight, _readlinksInFlight)
    }

    /// How many `readlink`s reached this connection, and the most that were in flight at
    /// once. SFTP v3's `readdir` carries no link target, so a listing's links are one
    /// request each; the second number is the one that says whether they went through
    /// the SFTP window or one at a time.
    public var readlinkCount: Int { lock.lock(); defer { lock.unlock() }; return _readlinks }
    public var peakReadlinksInFlight: Int {
        lock.lock(); defer { lock.unlock() }; return _peakReadlinksInFlight
    }

    /// Every transport call this connection has answered.
    ///
    /// What `AgentHarness.quiesceConnects` watches, and the launcher's attempt count is
    /// not enough on its own: a connection that is up carries the whole of the reconnect
    /// sequence - the identity, the rename-semantics probe with its two temp files, the
    /// root row - and none of it reaches the launcher. A scenario that starts measuring
    /// while that is still running finds the probe's temp files in its listing, and its
    /// next drop meets a call that connects a gate it has just put into a backoff.
    public var callCount: Int { lock.lock(); defer { lock.unlock() }; return _calls }

    /// Synchronous on purpose, like `noteReadlink`: an `NSLock` may not be taken in an
    /// `async` function.
    private func noteCall() { lock.lock(); _calls += 1; lock.unlock() }

    /// The master dying under us without a call noticing - a `kill -9`, a link that went.
    public func killMaster() { lock.lock(); _alive = false; lock.unlock() }

    public var extensionNames: [String] { get async { [] } }
    public var execMaster: (any RemoteMaster)? { nil }
    /// The transport itself when it is a real SFTP wire, as a scenario that runs one over
    /// `FakeSFTPServer` hands in, so the helper's files can be reached outside the root.
    public var metadataTransport: RealSFTPTransport? { inner as? RealSFTPTransport }

    public func shutdown() async {
        if let shutdownHold { await shutdownHold.wait() }
        lock.withLock {
            _shutdowns += 1
            _alive = false
        }
    }

    public func isMasterAlive() async -> Bool {
        lock.withLock {
            _aliveChecks += 1
            return _alive
        }
    }

    // MARK: SFTPTransport, forwarded

    public var extensions: SFTPServerExtensions { get async { await inner.extensions } }

    public func realpath(_ path: RelativePath) async throws -> String {
        noteCall()
        return try await inner.realpath(path)
    }
    public func lstat(_ path: RelativePath) async throws -> SFTPFileAttributes {
        noteCall()
        return try await inner.lstat(path)
    }
    public func readdir(_ path: RelativePath) async throws -> [SFTPDirectoryEntry] {
        noteCall()
        return try await inner.readdir(path)
    }
    public func read(_ path: RelativePath, offset: UInt64, length: Int?) async throws -> Data {
        noteCall()
        return try await inner.read(path, offset: offset, length: length)
    }
    public func readStreaming(
        _ path: RelativePath, offset: UInt64, length: UInt64?, window: Int,
        receiver: @escaping @Sendable (UInt64, Data) async -> Void
    ) async throws -> UInt64 {
        noteCall()
        return try await inner.readStreaming(
            path, offset: offset, length: length, window: window, receiver: receiver)
    }
    public func write(_ path: RelativePath, contents: Data, mode: UInt32) async throws {
        noteCall()
        try await inner.write(path, contents: contents, mode: mode)
    }
    public func writeStreaming(
        _ path: RelativePath, mode: UInt32, window: Int,
        source: @Sendable @escaping () throws -> Data,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        noteCall()
        try await inner.writeStreaming(
            path, mode: mode, window: window, source: source, progress: progress)
    }
    public func writeExclusive(
        _ path: RelativePath, mode: UInt32, window: Int,
        source: @Sendable @escaping () throws -> Data,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        noteCall()
        try await inner.writeExclusive(
            path, mode: mode, window: window, source: source, progress: progress)
    }
    public func mkdir(_ path: RelativePath, mode: UInt32) async throws {
        noteCall()
        try await inner.mkdir(path, mode: mode)
    }
    public func remove(_ path: RelativePath) async throws {
        noteCall()
        try await inner.remove(path)
    }
    public func rmdir(_ path: RelativePath) async throws {
        noteCall()
        try await inner.rmdir(path)
    }
    public func rename(_ source: RelativePath, to destination: RelativePath) async throws {
        noteCall()
        try await inner.rename(source, to: destination)
    }
    public func posixRename(_ source: RelativePath, to destination: RelativePath) async throws {
        noteCall()
        try await inner.posixRename(source, to: destination)
    }
    public func setstat(_ path: RelativePath, mode: UInt32?, mtime: Int64?) async throws {
        noteCall()
        try await inner.setstat(path, mode: mode, mtime: mtime)
    }
    public func symlink(target: String, at path: RelativePath) async throws {
        noteCall()
        try await inner.symlink(target: target, at: path)
    }
    public func readlink(_ path: RelativePath) async throws -> String {
        // Both hooks are staged before the location is ever used, like every other field
        // of the fakes here, so they are read straight rather than through the lock the
        // counters need.
        let delay = readlinkDelay
        let refuses = readlinkFailures.contains(path.description)
        noteCall()
        noteReadlink(started: true)
        defer { noteReadlink(started: false) }
        if let delay { try? await Task.sleep(for: delay) }
        if refuses { throw SFTPError.noSuchFile }
        return try await inner.readlink(path)
    }
    public func statvfs(_ path: RelativePath) async throws -> SFTPFilesystemStats {
        noteCall()
        lock.withLock { _statvfs += 1 }
        return try await inner.statvfs(path)
    }
}

/// What stands in for spawning `/usr/bin/ssh` (docs/design/ssh.md).
///
/// A scenario stages the outcome of the *next* attempt - a connection, or a failure with a
/// named `SSHExitClassification`, which is what the breaker branches on - and
/// reads back how many attempts were made and what each one produced. `connectionFactory`
/// is the hook `ServerModel` fills in: hand out a connection over its fake channels and
/// nothing above this changes.
public final class FakeTransportLauncher: TransportLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var _attempts = 0
    private var _connections: [FakeLiveConnection] = []
    private var _failure: Error?
    private var _budget: ChannelBudget = .unrestricted
    private var _probe = ServerProbe.Result()
    /// Makes the transport each connection forwards to. One `FakeTransport` per attempt by
    /// default, so a reconnect really is a new connection.
    public var transportFactory: @Sendable (Location) -> any SFTPTransport = { location in
        FakeTransport(root: location.remotePath ?? "/srv/fake")
    }

    public init() {}

    public var attempts: Int { lock.lock(); defer { lock.unlock() }; return _attempts }
    /// Every connection handed out, oldest first.
    /// `sleepDropsAndWakeRestoresEveryMaster` asserts each of the old ones was shut
    /// down and that a new one exists after the wake.
    public var connections: [FakeLiveConnection] {
        lock.lock(); defer { lock.unlock() }
        return _connections
    }
    public var live: FakeLiveConnection? {
        lock.lock(); defer { lock.unlock() }
        return _connections.last
    }

    /// Every attempt fails this way until `succeed()`. `classification` is what the
    /// breaker reads: `.transient` retries, `.authenticationDeadline` stops and waits for
    /// the deadline re-arm, `.authentication` waits for the user. `unstoredSecrets` are
    /// the accounts the master's askpass found nothing stored under, and `refusedSecret`
    /// the stored item a `passwordRefused` master's last password prompt was answered
    /// from, as a real master carries them out of the broker.
    public func fail(
        classification: SSHExitClassification = .transient, stderr: String = "fake",
        unstoredSecrets: [String] = [], refusedSecret: String? = nil
    ) {
        lock.lock()
        _failure = SSHProcessError.connectionFailed(
            classification: classification, stderr: stderr, unstoredSecrets: unstoredSecrets,
            refusedSecret: refusedSecret)
        lock.unlock()
    }

    public func succeed(budget: ChannelBudget? = nil, probe: ServerProbe.Result? = nil) {
        lock.lock()
        _failure = nil
        if let budget { _budget = budget }
        if let probe { _probe = probe }
        lock.unlock()
    }

    public func connect(
        location: Location, askpassPath: String?, askpass: (any AskpassTokenProviding)?,
        uploadTag: String, reprobeChannels: Bool, capabilityCache: CapabilityCache
    ) async throws -> any LiveConnection {
        let scripted = lock.withLock {
            _attempts += 1
            return (failure: _failure, budget: _budget, probe: _probe, factory: transportFactory)
        }
        if let failure = scripted.failure { throw failure }
        let connection = FakeLiveConnection(
            transport: scripted.factory(location), budget: scripted.budget, probe: scripted.probe,
            uploadTag: uploadTag)
        lock.withLock { _connections.append(connection) }
        return connection
    }
}
