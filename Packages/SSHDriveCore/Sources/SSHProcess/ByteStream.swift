import Foundation

/// A bidirectional byte pipe with an async read and a write.
///
/// This is what an exec channel is, once the sentinel has been stripped: the child `ssh`
/// process's stdin and stdout, and it is also exactly what an SFTP channel is
/// (`ssh $MUX -s <host> sftp`), so the SFTP wire client (docs/design/sftp.md) sits on
/// this same protocol rather than a second one of its own: `SFTP` depends on
/// `SSHProcess`, which is the side that produces a channel.
///
/// `read` returning an empty `Data` means end of stream. Every read takes a deadline,
/// without exception: the `deb-shells` `bashbg` account leaves a background child holding
/// stdout, so EOF simply never arrives, and a read that waits for it hangs for ever
/// (testbed/README.md, docs/design/security.md).
public protocol ByteStream: AnyObject, Sendable {
    /// Up to `count` bytes, or fewer. Empty means EOF. Throws `.readTimedOut` once
    /// `deadline` has passed, which is at the wake when the machine slept through it.
    func read(upTo count: Int, deadline: ReadDeadline) async throws -> Data
    /// Writes all of `data`.
    func write(_ data: Data) async throws
    /// Closes our end of the child's stdin; the child sees EOF.
    func closeWrite()
    /// Tears both halves down.
    func close()
}

/// When a `ByteStream` read gives up: an instant on a `TimeSource`'s `continuousTime()`,
/// carried with the clock it is on, so a stream compares it against the clock the caller
/// built it from and never against one with another origin.
///
/// That clock counts the time the machine slept, so a read waiting when the machine
/// sleeps gives up at the wake if its deadline passed meanwhile. A timer on uptime would
/// owe the rest of its interval after the wake, and a deadline loop measured on the clock
/// that counts sleep - a sweep's timeout, a probe's - would wait that long past its own
/// bound for a read to come back (docs/design/change-detection.md). A loop bounded on
/// uptime reads again with what it has left.
public struct ReadDeadline: Sendable {
    /// `clock.continuousTime()` at which the read gives up. Infinite for `never`.
    public let continuousTime: Double
    public let clock: any TimeSource

    public init(continuousTime: Double, clock: any TimeSource) {
        self.continuousTime = continuousTime
        self.clock = clock
    }

    /// No deadline, and no timer: only the SFTP client's reader passes it
    /// (`read(upTo:)`).
    public static let never = ReadDeadline(continuousTime: .infinity, clock: SystemTimeSource())

    public var isNever: Bool { !continuousTime.isFinite }

    /// Seconds left on `clock`, never negative.
    public func remaining() -> Double {
        Swift.max(0, continuousTime - clock.continuousTime())
    }

    /// A task that runs `expire` once the deadline has passed, unless it is cancelled
    /// first; nil for `never`. A stream cancels it when the read it guards ends some
    /// other way.
    public func timer(_ expire: @escaping @Sendable () -> Void) -> Task<Void, Never>? {
        guard !isNever else { return nil }
        return Task {
            await clock.sleep(continuousSeconds: remaining())
            guard !Task.isCancelled else { return }
            expire()
        }
    }
}

public enum ByteStreamError: Error, LocalizedError, Equatable {
    case readTimedOut
    case closed
    case posix(Int32)

    public var errorDescription: String? {
        switch self {
        case .readTimedOut: return "Timed out reading from the ssh channel."
        case .closed: return "The ssh channel is closed."
        case let .posix(code): return "ssh channel I/O failed: \(String(cString: strerror(code)))."
        }
    }
}

/// `ByteStream` over a pair of file descriptors, which for us is always a child `ssh`
/// process's stdout and stdin.
///
/// A dedicated reader thread doing a blocking `read(2)` rather than `DispatchIO` or
/// `FileHandle.readabilityHandler`: the channel must keep draining while the agent is
/// blocked writing a script, and both alternatives run on a shared queue where one wedged
/// channel would stall the others.
public final class PipeByteStream: ByteStream, @unchecked Sendable {
    private let readFD: Int32
    private var writeFD: Int32
    /// A condition rather than a plain lock, because the reader thread has to be able to
    /// wait: the buffer is bounded, and the bound is the backpressure that stops a 1 GB
    /// SFTP transfer outrunning the parser into memory (docs/design/sftp.md).
    private let lock = NSCondition()
    private let bufferLimit: Int
    private var buffer: [UInt8] = []
    /// How far into `buffer` the consumer has read. A cursor rather than a
    /// `removeFirst` per read: on the bulk transfer path this buffer holds megabytes and
    /// shifting it down on every 256 KiB read would copy the whole window each time.
    private var bufferStart = 0
    private var atEOF = false
    private var failure: Int32?
    /// The parked read, the size it asked for, its id, and the timer its deadline armed.
    private var waiter: (
        continuation: CheckedContinuation<Data, Error>, max: Int, id: UInt64,
        timer: Task<Void, Never>?
    )?
    private var nextWaiterID: UInt64 = 0
    private var closedFlag = false
    private let writeQueue: DispatchQueue

    public init(
        readFD: Int32, writeFD: Int32, label: String = "ssh-channel",
        bufferLimit: Int = 4 * 1024 * 1024
    ) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.bufferLimit = bufferLimit
        self.writeQueue = DispatchQueue(label: "org.shirls.sshdrive.\(label).write")
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "org.shirls.sshdrive.\(label).read"
        thread.stackSize = 512 * 1024
        thread.start()
    }

    private func readLoop() {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            lock.lock()
            while !closedFlag && waiter == nil && (buffer.count - bufferStart) >= bufferLimit {
                lock.wait()
            }
            let stop = closedFlag
            lock.unlock()
            if stop { return }
            let n = chunk.withUnsafeMutableBytes { sshRead(readFD, $0.baseAddress, $0.count) }
            if n > 0 {
                deliver(bytes: Array(chunk[0 ..< n]), eof: false, error: nil)
                continue
            }
            if n == 0 { deliver(bytes: [], eof: true, error: nil); return }
            if errno == EINTR { continue }
            deliver(bytes: [], eof: true, error: errno)
            return
        }
    }

    private func deliver(bytes: [UInt8], eof: Bool, error: Int32?) {
        lock.lock()
        appendLocked(bytes)
        if eof { atEOF = true }
        if let error, error != 0, failure == nil { failure = error }
        guard let pending = waiter else { lock.unlock(); return }
        if let data = takeLocked(max: pending.max) {
            waiter = nil
            lock.broadcast()
            lock.unlock()
            pending.timer?.cancel()
            pending.continuation.resume(returning: data)
            return
        }
        if atEOF {
            waiter = nil
            let err = failure
            lock.broadcast()
            lock.unlock()
            pending.timer?.cancel()
            if let err, err != 0 {
                pending.continuation.resume(throwing: ByteStreamError.posix(err))
            } else {
                pending.continuation.resume(returning: Data())
            }
            return
        }
        lock.unlock()
    }

    /// Caller holds the lock. Returns nil when there is nothing to hand over yet.
    private func takeLocked(max: Int) -> Data? {
        let available = buffer.count - bufferStart
        guard available > 0 else { return nil }
        let n = Swift.min(max, available)
        let out = Data(buffer[bufferStart ..< bufferStart + n])
        bufferStart += n
        if bufferStart == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferStart = 0
        }
        return out
    }

    /// Caller holds the lock. Compacts when the consumed prefix has grown past half the
    /// buffer, so the cursor cannot let it grow without bound.
    private func appendLocked(_ bytes: [UInt8]) {
        if bufferStart > 0, bufferStart >= buffer.count - bufferStart {
            buffer.removeFirst(bufferStart)
            bufferStart = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// Returns bytes to the front of the buffer. Used by the sentinel scan, which reads
    /// past the marker and must not swallow the payload that followed it in the same read.
    public func pushBack(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        buffer.insert(contentsOf: [UInt8](data), at: bufferStart)
        lock.unlock()
    }

    public func read(upTo count: Int, deadline: ReadDeadline) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closedFlag {
                lock.unlock(); continuation.resume(throwing: ByteStreamError.closed); return
            }
            if let data = takeLocked(max: count) {
                lock.broadcast()
                lock.unlock(); continuation.resume(returning: data); return
            }
            if atEOF {
                let error = failure
                lock.unlock()
                if let error, error != 0 {
                    continuation.resume(throwing: ByteStreamError.posix(error))
                } else {
                    continuation.resume(returning: Data())
                }
                return
            }
            nextWaiterID += 1
            let id = nextWaiterID
            // A timer rather than task cancellation: the reader thread is blocked in
            // read(2) and cannot be interrupted, so the deadline has to be the caller's, and
            // it must fire even if nothing is ever written again. It runs on the deadline's
            // own clock, which counts sleep. A timer that fires before the waiter is
            // stored waits on the lock, and the id keeps it to its own read.
            let timer = deadline.timer { [weak self] in self?.timeOut(waiterID: id) }
            waiter = (continuation, count, id, timer)
            // A waiter outranks the bound: the consumer is asking for bytes, so the
            // reader thread must not be parked on a full buffer.
            lock.broadcast()
            lock.unlock()
        }
    }

    private func timeOut(waiterID id: UInt64) {
        lock.lock()
        guard let pending = waiter, pending.id == id else { lock.unlock(); return }
        waiter = nil
        lock.unlock()
        pending.continuation.resume(throwing: ByteStreamError.readTimedOut)
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async { [weak self] in
                guard let self else { return continuation.resume(throwing: ByteStreamError.closed) }
                self.lock.lock()
                let fd = self.writeFD
                let closed = self.closedFlag
                self.lock.unlock()
                guard !closed, fd >= 0 else {
                    return continuation.resume(throwing: ByteStreamError.closed)
                }
                let bytes = [UInt8](data)
                var offset = 0
                while offset < bytes.count {
                    let n = bytes.withUnsafeBytes {
                        sshWrite(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset)
                    }
                    if n > 0 { offset += n; continue }
                    if errno == EINTR { continue }
                    return continuation.resume(throwing: ByteStreamError.posix(errno))
                }
                continuation.resume(returning: ())
            }
        }
    }

    public func closeWrite() {
        lock.lock()
        let fd = writeFD
        writeFD = -1
        lock.unlock()
        if fd >= 0 { sshClose(fd) }
    }

    public func close() {
        closeWrite()
        lock.lock()
        guard !closedFlag else { lock.unlock(); return }
        closedFlag = true
        buffer.removeAll()
        bufferStart = 0
        let pending = waiter
        waiter = nil
        lock.broadcast()
        lock.unlock()
        sshClose(readFD)
        pending?.timer?.cancel()
        pending?.continuation.resume(throwing: ByteStreamError.closed)
    }
}

public extension ByteStream {
    /// The deadline-free spelling the SFTP client uses. It applies a deadline per
    /// *request* and not per read (docs/design/sftp.md): one dead read would otherwise
    /// have to stand in for every request waiting behind it, and the client's own sweeper
    /// is what decides which request missed. Every other caller passes a real deadline,
    /// because EOF is not a reliable end (`bashbg`, testbed/README.md).
    func read(upTo count: Int) async throws -> Data {
        try await read(upTo: count, deadline: .never)
    }

    /// Reads until the closure says stop or `deadline` passes, handing every chunk over.
    /// The only read loop in the module, so the deadline rule has one place to live: one
    /// deadline on the clock that counts sleep for every read, so a step of the wall clock
    /// neither ends the wait early nor stretches it, and a sleep through it ends the wait
    /// at the wake.
    func drain(
        until deadline: ReadDeadline,
        onChunk: (Data) throws -> Bool
    ) async throws {
        while true {
            let chunk = try await read(upTo: 64 * 1024, deadline: deadline)
            if chunk.isEmpty { return }   // EOF
            if try onChunk(chunk) { return }
        }
    }

    /// `drain(until:)`, `timeout` seconds from now on `clock`.
    func drain(
        timeout: TimeInterval, clock: any TimeSource = SystemTimeSource(),
        onChunk: (Data) throws -> Bool
    ) async throws {
        try await drain(until: clock.deadline(after: timeout), onChunk: onChunk)
    }
}
