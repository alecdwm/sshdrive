import Foundation
import Logging

/// Accumulates a child's stderr on a thread of its own. `ssh` writes little of it and the
/// agent keeps all of it: stderr is what `sshdrive status` shows in every case
/// (docs/design/ssh.md).
///
/// `text` reads what the pipe holds before it answers, so once the child has exited it is
/// everything the child wrote, however far the thread has got. An exit is classified on
/// the stderr read as soon as the exit is seen, and the thread need not have run by then:
/// the line that makes an exit a refused key rather than a transient failure, or a
/// channel that did not open a refused session or a dead master, can be in the pipe and
/// nowhere else. End of file comes only once every holder of the write end has closed
/// it, and a master shares its stderr with the `ProxyCommand` hops and askpass it starts.
///
/// The thread and `text` both read under the lock and never wait inside it, so the bytes
/// land in the order the child wrote them. Only the thread closes the descriptor.
final class StderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var chunk = [UInt8](repeating: 0, count: 8 * 1024)
    private let fd: Int32
    /// A read found end of file, or failed. Set before the thread closes the descriptor.
    private var atEnd = false
    private let limit: Int

    /// - Parameter beforeEachPoll: a test seam, run on the thread before each wait for
    ///   the pipe; `StderrCollectorTests` holds the thread back with it. Nothing in the
    ///   product passes it.
    init(fd: Int32, limit: Int = 64 * 1024, beforeEachPoll: (@Sendable () -> Void)? = nil) {
        self.limit = limit
        self.fd = fd
        guard fd >= 0 else { atEnd = true; return }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        let thread = Thread { [self] in
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            repeat {
                beforeEachPoll?()
                descriptor.revents = 0
                guard poll(&descriptor, 1, -1) >= 0 || errno == EINTR else { break }
            } while readAvailable()
            finish()
        }
        thread.name = "org.shirls.sshdrive.ssh.stderr"
        thread.start()
    }

    /// Everything the child has written so far, up to `limit` bytes.
    var text: String {
        lock.lock(); defer { lock.unlock() }
        readAvailableLocked()
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readAvailable() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return readAvailableLocked()
    }

    /// Reads what the pipe holds now, without waiting for more, and keeps reading past
    /// `limit` so that the child never blocks on a full pipe. False once the pipe is at
    /// end of file or a read has failed.
    @discardableResult
    private func readAvailableLocked() -> Bool {
        while !atEnd {
            let n = chunk.withUnsafeMutableBytes { sshRead(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                if bytes.count < limit {
                    bytes.append(contentsOf: chunk[0 ..< min(n, limit - bytes.count)])
                }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { return true }
            atEnd = true
        }
        return false
    }

    private func finish() {
        lock.lock(); defer { lock.unlock() }
        atEnd = true
        sshClose(fd)
    }
}

/// The read that opens an exec channel (docs/design/security.md): everything up to and
/// including the opening sentinel is the account's rc noise, and everything after it
/// belongs to whoever reads the channel next.
///
/// `SSHMaster` and the server model's `FakeSSHD` both open their channels with it, so a
/// scenario exercises the read that ships.
///
/// The opening marker is the only marker this read looks for, and it consumes nothing
/// after it. The closing marker is the same bytes, and the reader that wants it - the
/// sweep's - is the only one that may consume it. When the whole output of a short script
/// arrives in the read that carries the opening marker, as it does whenever the agent is
/// slow to get to the channel, the rest of that read goes back to the stream byte for
/// byte, closing marker included.
public struct ExecChannelOpening: Sendable {

    public enum Ending: Sendable, Equatable {
        /// The opening marker arrived.
        case opened
        /// The stream ended before it.
        case endOfStream
        /// The deadline passed before it.
        case deadline
        /// The read failed.
        case readFailed(String)
    }

    public let ending: Ending
    /// What the account printed before the sentinel, capped as `SentinelParser` caps it.
    public let prefix: Data
    /// The bytes that followed the marker in the read that carried it, already handed
    /// back to the stream. Empty unless the channel opened.
    public let remainder: Data
    /// SFTP framing or the `ForceCommand` sentence where the sentinel should have been.
    public let looksLikeForceCommandRefusal: Bool

    public var opened: Bool { ending == .opened }

    /// The error a channel that did not open reports: no shell access for a
    /// `ForceCommand internal-sftp` account, shell output unusable for anything else.
    /// A caller that can tell a channel that never opened at all uses its own error.
    public var failure: SSHProcessError {
        looksLikeForceCommandRefusal
            ? .noShellAccess(prefix: prefix) : .shellOutputUnusable(prefix: prefix)
    }

    /// Reads up to and including the opening marker, and returns whatever followed it in
    /// the same read to the front of `stream`. The wait is `drain`'s.
    public static func read(
        from stream: PipeByteStream, sentinel: Sentinel, deadline: ReadDeadline
    ) async -> ExecChannelOpening {
        var parser = SentinelParser(sentinel: sentinel)
        var ending = Ending.endOfStream
        do {
            try await stream.drain(until: deadline) { chunk in
                parser.append(chunk)
                return parser.sawOpeningSentinel
            }
            if parser.sawOpeningSentinel { ending = .opened }
        } catch ByteStreamError.readTimedOut {
            ending = .deadline
        } catch {
            ending = .readFailed(error.localizedDescription)
        }
        guard ending == .opened else {
            parser.finish()
            return ExecChannelOpening(
                ending: ending, prefix: parser.prefix, remainder: Data(),
                looksLikeForceCommandRefusal: parser.looksLikeForceCommandRefusal)
        }
        let remainder = parser.payload
        stream.pushBack(remainder)
        return ExecChannelOpening(
            ending: .opened, prefix: parser.prefix, remainder: remainder,
            looksLikeForceCommandRefusal: false)
    }
}

/// An exec channel: a mux client running `ssh $MUX <host> sh -s` with a script on stdin
/// (docs/design/security.md).
///
/// By the time one of these exists the opening sentinel has arrived and everything the
/// account's rc files printed is in `prefix`. `stream` is the script's own output from
/// there on, and the agent's heartbeat lines go back over `sendHeartbeat`.
public final class ExecChannel: @unchecked Sendable {
    public let stream: PipeByteStream
    /// What the account printed before the sentinel; `status` shows it
    /// (docs/design/security.md).
    public let prefix: Data
    public let sentinel: Sentinel
    private let process: SpawnedProcess
    private let stderrCollector: StderrCollector

    init(stream: PipeByteStream, prefix: Data, sentinel: Sentinel,
         process: SpawnedProcess, stderrCollector: StderrCollector) {
        self.stream = stream
        self.prefix = prefix
        self.sentinel = sentinel
        self.process = process
        self.stderrCollector = stderrCollector
    }

    public var pid: pid_t { process.pid }
    public var stderrText: String { stderrCollector.text }

    /// One heartbeat line. The agent writes one every 15 s; 60 s of silence, or EOF, and
    /// the wrapper on the server kills its child (docs/design/change-detection.md).
    public func sendHeartbeat() async throws {
        try await stream.write(RemoteScript.heartbeatLine)
    }

    /// Closes stdin, which the wrapper reads as EOF and treats exactly as a dead agent.
    public func endInput() { stream.closeWrite() }

    public func close() {
        stream.close()
        Spawn.terminate(process, grace: 1)
    }

    /// Nil while still running.
    public func exitStatus() -> ProcessExit? { process.poll() }

    public func waitForExit() -> ProcessExit { process.wait() }
}

/// An SFTP channel: `ssh $MUX -s <host> sftp`. Handed to the SFTP client as a byte stream
/// and nothing more; the wire protocol belongs to the SFTP client
/// (docs/design/sftp.md).
public final class SFTPChannel: @unchecked Sendable {
    public let stream: PipeByteStream
    private let process: SpawnedProcess
    private let stderrCollector: StderrCollector

    init(stream: PipeByteStream, process: SpawnedProcess, stderrCollector: StderrCollector) {
        self.stream = stream
        self.process = process
        self.stderrCollector = stderrCollector
    }

    public var pid: pid_t { process.pid }
    public var stderrText: String { stderrCollector.text }

    /// A wedged SFTP channel is killed and reopened on its own without touching the
    /// connection: the master outlives any one of them (docs/design/ssh.md).
    public func close() {
        stream.close()
        Spawn.terminate(process, grace: 1)
    }

    public func exitStatus() -> ProcessExit? { process.poll() }
}

/// What killed an exec channel, once it has an exit (docs/design/ssh.md,
/// docs/design/change-detection.md).
///
/// `ssh` answers **255** both for a failure of its own and for a remote command killed by
/// a signal, and in the second case it prints **nothing at all** on stderr (measured on
/// `ts-ssh`, 2026-09-08). The two mean opposite things to the agent. Its own failure is a
/// channel that never opened, which for a mux client is always master lost
/// (docs/design/ssh.md) and takes the connection down with it. A signal-killed remote
/// command is **the wrapper on the server** dying with the connection still perfectly
/// good, and the answer is to start the tier again, not to rebuild the master.
///
/// Nothing in the exit status tells them apart. The channel's own history does: this one
/// had opened, which is what `channelOpened: true` carries into the classifier, and it is
/// the whole of the rule.
///
/// The exit status and the stderr are carried and logged **whichever** it was: "an outage
/// that is silently swallowed" is the failure this defends. Without them a helper that
/// dies on a real server leaves one sentence in the log, "the helper exited", with no
/// status, no signal and no stderr to say why.
public struct ExecChannelDeath: Sendable, Equatable {
    /// What the caller noticed - an EOF, a read error, a `ready` that never came.
    public var reason: String
    /// Nil while the mux client has not been reaped at all.
    public var exit: ProcessExit?
    /// Everything `ssh` wrote, kept for `sshdrive status` (docs/design/ssh.md).
    public var stderr: String
    public var classification: SSHExitClassification
    /// The exact signature of a remote command killed by a signal: exit **255**,
    /// `ssh` itself not signalled, and **nothing** on stderr, on a channel that had
    /// opened - the remote command was killed by a signal and `ssh` is only
    /// relaying that.
    ///
    /// **Inferred** from the measurement rather than measured on its own: `ssh` writes a
    /// line of its own to stderr for every failure of its own, so an empty stderr on a
    /// channel that opened leaves the remote end as the only candidate. Confidence: high
    /// for OpenSSH, and the measurement itself, of a remote command killed by a signal,
    /// was made on the Tailscale node (2026-09-08).
    public var isSignalKilledRemoteCommand: Bool
    /// The sentence the log carries: the reason, the exit status or the signal, and the
    /// tail of stderr.
    public var summary: String

    /// The tail of stderr a log line carries. `ssh` writes little, and all of it is kept
    /// for `status`; the log gets the end of it.
    public static let stderrTailLimit = 500

    public init(reason: String, exit: ProcessExit?, stderr: String) {
        self.reason = reason
        self.exit = exit
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stderr = stderr
        var parts: [String] = []
        if let exit {
            if let signal = exit.signal {
                parts.append("the channel was killed by signal \(signal)")
            } else {
                parts.append("the channel exited \(exit.status)")
            }
        } else {
            parts.append("the channel is still running")
        }
        if trimmed.isEmpty {
            parts.append("nothing on stderr")
        } else {
            parts.append("stderr: \(String(trimmed.suffix(ExecChannelDeath.stderrTailLimit)))")
        }
        summary = "\(reason) (\(parts.joined(separator: "; ")))"
        guard let exit else {
            classification = .transient
            isSignalKilledRemoteCommand = false
            return
        }
        // The channel had opened: `channelOpened: true` is the difference between "the
        // remote command died" and "the mux client could not get a channel", which is the
        // one thing the exit status cannot say.
        classification = SSHExitClassifier.classify(
            role: .muxClient, exitStatus: exit.status, terminationSignal: exit.signal,
            stderr: stderr, channelOpened: true)
        isSignalKilledRemoteCommand =
            exit.status == 255 && exit.signal == nil && trimmed.isEmpty
    }
}

extension ExecChannel {

    /// Reaps the mux client and reports what killed the channel, at `error`, **with the
    /// exit status and the stderr in the line**.
    ///
    /// The one grace sleep is not politeness: the mux client is usually a hair behind the
    /// EOF that brought the caller here, and a report written before it has exited says
    /// "still running" about a channel that is already dead.
    @discardableResult
    public func reportDeath(
        reason: String, grace: TimeInterval = 0.3
    ) async -> ExecChannelDeath {
        var exit = exitStatus()
        let deadline = ContinuousClock.now + .seconds(grace)
        while exit == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
            exit = exitStatus()
        }
        let death = ExecChannelDeath(reason: reason, exit: exit, stderr: stderrText)
        Log.ssh.error("the exec channel died: \(death.summary, privacy: .public)")
        return death
    }
}
