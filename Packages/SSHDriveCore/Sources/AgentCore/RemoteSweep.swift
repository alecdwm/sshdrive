import Foundation
import Logging
import SSHProcess

/// One tier 1 sweep: the `find` pass of docs/design/change-detection.md, run on one
/// `sh -s` exec channel under the heartbeat wrapper (docs/design/security.md).
///
/// The channel is the scarcest thing a location has - on a `MaxSessions 2` server there
/// is exactly one, and it is shared with the probe - so a sweep opens one, uses it and
/// closes it rather than holding it between cycles. Nothing is started bare: the wrapper
/// backgrounds `find` with its stdin from `/dev/null` and kills it after 60 s of silence,
/// so a sweep of a very large tree on a connection that dies leaves nothing behind
/// (docs/design/change-detection.md, on the lifetime of anything we start on the
/// server).
public enum RemoteSweep {

    /// How the read of a sweep ended.
    public enum Ending: Sendable, Equatable {
        /// The closing sentinel arrived: the sweep is complete.
        case closingMarker
        /// The channel ended without it: the shell on the server exited, or the
        /// connection went.
        case endOfStream
        /// A read failed.
        case readFailed(String)
        /// The deadline passed first.
        case deadline

        /// The words the `sweep:` log line uses.
        public var summary: String {
            switch self {
            case .closingMarker: return "the closing marker"
            case .endOfStream: return "EOF without the closing marker"
            case .readFailed(let why): return "a read error (\(why))"
            case .deadline: return "the deadline, without the closing marker"
            }
        }
    }

    public struct Outcome: Sendable {
        /// The server's own `date +%s`, printed before the first `find` runs. Stored only
        /// after the results have been applied, never before
        /// (docs/design/change-detection.md).
        public var serverTime: Int64?
        public var hits: [SweepHit]
        /// The roots the script found were no longer directories, spelled as the sweep
        /// spelled them (`SweepPlan.script()`). `find` prints nothing for them.
        public var goneRoots: [Data]
        /// The directories the sweep could not read or search, spelled the same way, a
        /// directory named twice once (`SQ-093`). Nothing under them was printed.
        public var unreadable: [Data]
        public var duration: TimeInterval
        /// True when the closing sentinel never arrived: the output is a prefix of the
        /// sweep, and the server timestamp must NOT be stored.
        public var truncated: Bool { ending != .closingMarker }
        public var bytes: Int
        public var ending: Ending
        /// Seconds from the start of the sweep to the last byte read, or nil when none was.
        public var lastByteAfter: TimeInterval?

        public init(serverTime: Int64?, hits: [SweepHit], duration: TimeInterval,
                    bytes: Int, ending: Ending, lastByteAfter: TimeInterval?,
                    goneRoots: [Data] = [], unreadable: [Data] = []) {
            self.serverTime = serverTime
            self.hits = hits
            self.goneRoots = goneRoots
            var seen: Set<Data> = []
            self.unreadable = unreadable.filter { seen.insert($0).inserted }
            self.duration = duration
            self.bytes = bytes
            self.ending = ending
            self.lastByteAfter = lastByteAfter
        }
    }

    /// What the `sweep:` log line says about the sweep besides its result: whose it was
    /// and the shape of its plan, so a line in `sshdrive logs` can be read without the
    /// cycle around it.
    public struct LogContext: Sendable, Equatable {
        public var locationID: String?
        public var shallowRoots: Int
        public var recursiveRoots: Int
        /// Nil is unbounded.
        public var windowMinutes: Int?
        public var full: Bool

        public init(locationID: String?, shallowRoots: Int, recursiveRoots: Int,
                    windowMinutes: Int?, full: Bool) {
            self.locationID = locationID
            self.shallowRoots = shallowRoots
            self.recursiveRoots = recursiveRoots
            self.windowMinutes = windowMinutes
            self.full = full
        }

        public init(plan: SweepPlan, locationID: String?, full: Bool) {
            self.init(
                locationID: locationID,
                shallowRoots: plan.batches.filter { !$0.recursive }.reduce(0) { $0 + $1.roots.count },
                recursiveRoots: plan.batches.filter(\.recursive).reduce(0) { $0 + $1.roots.count },
                windowMinutes: plan.windowMinutes, full: full)
        }
    }

    /// Why a sweep produced no outcome. `find` itself never fails the sweep: each batch
    /// runs in a subshell that ends `|| true`, so a `find` that is missing or rejects an
    /// option produces an empty, complete sweep, and whether the server has a usable
    /// `find` is the probe's answer, not the sweep's.
    public enum Failure: Error, LocalizedError {
        /// The channel could not be opened: the connection went, the server refused a
        /// session, the shell's output was unusable this time.
        case noExecChannel(String)
        /// The account has no shell at all (`ForceCommand internal-sftp`). The one failure
        /// that is a fact about the server rather than about this attempt.
        case noShellAccess(String)
        /// The closing sentinel did not arrive in time: a `find` stuck on an NFS mount, a
        /// connection that stalled, or a Mac that slept through the deadline.
        case timedOut(TimeInterval)
        /// The channel ended before the closing sentinel arrived: the script stopped
        /// short (a canonical root it could not `cd` into, a shell that was killed) or
        /// the connection went. Like a timeout, it is about this attempt and costs only
        /// the cycle.
        case endedEarly(String)

        public var errorDescription: String? {
            switch self {
            case .noExecChannel(let why): return "no exec channel for the sweep: \(why)"
            case .noShellAccess(let why): return "the account has no shell access: \(why)"
            case .timedOut(let seconds): return "the sweep did not finish within \(Int(seconds))s"
            case .endedEarly(let why): return "the sweep's channel ended before the sweep did: \(why)"
            }
        }

        /// True for a failure that says something about the server and will be just as
        /// true on the next attempt over this connection. Everything else is about this
        /// attempt.
        public var isServerVerdict: Bool {
            if case .noShellAccess = self { return true }
            return false
        }
    }

    /// The whole sweep is one script. `find` never sees a root on a command line: the
    /// canonical root and every sweep root reach it through `set --` and are read as
    /// `"$@"`, so a directory named `$(rm -rf ~)` is data (docs/design/security.md).
    ///
    /// The script `cd`s to the canonical root first and passes `find` relative roots, so
    /// nothing here has to reproduce the join the transport does, and the output comes
    /// back in exactly the form the index stores.
    public static func script(canonicalRoot: String, plan: SweepPlan, sentinel: Sentinel)
        -> RemoteScript
    {
        let inner = plan.script()
        let body = """
            __sd_root="$1"; shift
            cd -- "$__sd_root" || exit 1
            \(inner.body)
            printf '%s' '\(sentinel.hex)'; printf '\\000'
            """
        return RemoteScript(
            sentinel: sentinel,
            arguments: [canonicalRoot] + inner.arguments,
            body: body,
            heartbeat: .standard)
    }

    /// `clock` paces the heartbeat and bounds the read; the system clock unless a
    /// scenario drives one. `locationID` and `full` are for the log line only.
    ///
    /// `timeout` runs from the start of the sweep on the clock that counts sleep, so a
    /// step of the wall clock neither cuts a sweep short nor stretches it.
    ///
    /// A sweep that does not reach its closing sentinel throws: `.timedOut` once the
    /// deadline has passed, `.endedEarly` when the channel ends before it. The `Outcome`
    /// it read is logged either way, and no partial outcome is returned: the cycle polls
    /// instead (docs/design/change-detection.md).
    public static func run(
        master: any RemoteMaster,
        canonicalRoot: String,
        plan: SweepPlan,
        timeout: TimeInterval = 300,
        readinessDeadline: TimeInterval = 30,
        clock: any TimeSource = SystemTimeSource(),
        locationID: String? = nil,
        full: Bool = false
    ) async throws -> Outcome {
        let sentinel = Sentinel()
        let started = clock.continuousTime()
        let channel: any RemoteExecChannel
        do {
            channel = try await master.openExecChannel(
                script: script(canonicalRoot: canonicalRoot, plan: plan, sentinel: sentinel),
                readinessDeadline: readinessDeadline)
        } catch let error as SSHProcessError {
            if case .noShellAccess = error { throw Failure.noShellAccess(error.localizedDescription) }
            throw Failure.noExecChannel(error.localizedDescription)
        }
        defer { channel.close() }

        // The wrapper kills its child after 60 s of silence, so a sweep that outlives one
        // heartbeat interval needs the agent to keep writing
        // (docs/design/change-detection.md).
        let beater = Task {
            while !Task.isCancelled {
                await clock.sleep(seconds: 15)
                if Task.isCancelled { return }
                try? await channel.sendHeartbeat()
            }
        }
        defer { beater.cancel() }

        let outcome = await collect(
            stream: channel.stream, sentinel: sentinel, usesPrintf: plan.usesPrintf,
            batches: plan.batches.count, started: started, timeout: timeout, clock: clock,
            context: LogContext(plan: plan, locationID: locationID, full: full),
            stderr: { ending in
                // The mux client is usually a hair behind the EOF that ended the read,
                // and what it writes on its way out is what explains the EOF. A read
                // that ran into the deadline has no EOF to wait behind: the channel is
                // still running, and its stderr is read as it stands. The wait is real
                // time whatever `clock` is, so a scenario's virtual clock runs on past
                // it with the channel still open.
                if ending != .deadline {
                    let settle = ContinuousClock.now + .milliseconds(300)
                    while channel.exitStatus() == nil, ContinuousClock.now < settle {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                    }
                }
                return channel.stderrText
            })
        // The agent stops writing and closes stdin; the wrapper reads EOF, kills whatever
        // is left of `find` and exits. Nothing we started outlives the channel.
        channel.endInput()

        if outcome.ending == .closingMarker { return outcome }
        // Past the deadline it is a timeout whatever ended the read: a Mac that slept
        // through the deadline can wake to an EOF rather than to the deadline itself.
        if outcome.ending == .deadline || clock.continuousTime() >= started + timeout {
            throw Failure.timedOut(timeout)
        }
        throw Failure.endedEarly(outcome.ending.summary)
    }

    /// Reads one sweep off a channel and turns it into an `Outcome`.
    ///
    /// Split out of `run` so that a scenario can drive it against a **real** exec channel
    /// whose remote end really died mid-sweep (`H5`), rather than reproducing the read
    /// loop - or, worse, hand-building an `Outcome` and asserting against the thing it
    /// just wrote. Everything the rule depends on is here: the scan for the closing
    /// sentinel, and `truncated`.
    ///
    /// **The closing sentinel is the only end-of-sweep there is.** EOF is not one: an
    /// account whose rc file leaves a background child holding stdout never sends it
    /// (`SQ-016`), and a channel that died mid-walk sends it *early*. So the marker is the
    /// signal, and its absence means the output is a prefix of a sweep - at which point
    /// the server's stamp must not be stored, however plainly it arrived in the first
    /// record. Storing it would move the window forward over changes this sweep never got
    /// as far as reporting, and nothing would look at them again until the 30-minute
    /// insurance pass (docs/design/change-detection.md).
    ///
    /// The closing sentinel is the only marker `collect` needs, and it can only find it
    /// because the channel's opening read leaves it in the stream: the opening and
    /// closing markers are the same bytes (`ExecChannelOpening`).
    ///
    /// `started` is a reading of `clock.continuousTime()`, the moment the sweep began,
    /// and the read gives up `timeout` seconds after it. The deadline, the duration and
    /// the last byte's time are all measured on that clock, and each read is handed what
    /// is left of the deadline. `context` and `stderr` are for the log line only;
    /// `stderr` is called once, with how the read ended, after the read has ended and
    /// only for a truncated sweep.
    public static func collect(
        stream: ByteStream,
        sentinel: Sentinel,
        usesPrintf: Bool,
        batches: Int = 1,
        started: Double? = nil,
        timeout: TimeInterval,
        clock: any TimeSource = SystemTimeSource(),
        context: LogContext? = nil,
        stderr: @Sendable (Ending) async -> String = { _ in "" }
    ) async -> Outcome {
        let started = started ?? clock.continuousTime()
        let deadline = started + timeout
        let marker = Data(sentinel.marker)
        var payload = Data()
        var ending = Ending.deadline
        var lastByte: Double?
        while true {
            let remaining = deadline - clock.continuousTime()
            guard remaining > 0 else { break }
            let chunk: Data
            do {
                chunk = try await stream.read(
                    upTo: 256 * 1024, deadline: clock.deadline(after: remaining))
            } catch ByteStreamError.readTimedOut {
                break
            } catch {
                ending = .readFailed(error.localizedDescription)
                break
            }
            if chunk.isEmpty {
                ending = .endOfStream
                break
            }
            lastByte = clock.continuousTime()
            let scanFrom = max(0, payload.count - (marker.count - 1))
            payload.append(chunk)
            if let index = find(marker, in: payload, from: scanFrom) {
                payload = payload.prefix(index)
                ending = .closingMarker
                break
            }
        }

        let parsed = SweepParser.parse(payload, usesPrintf: usesPrintf)
        let outcome = Outcome(
            serverTime: ending == .closingMarker ? parsed.serverTime : nil,
            hits: parsed.hits,
            duration: clock.continuousTime() - started,
            bytes: payload.count,
            ending: ending,
            lastByteAfter: lastByte.map { $0 - started },
            goneRoots: parsed.goneRoots, unreadable: parsed.unreadable)
        let line = logLine(
            outcome, batches: batches, context: context,
            stderr: outcome.truncated ? await stderr(ending) : "")
        Log.agent.notice("\(line, privacy: .public)")
        return outcome
    }

    /// The `sweep:` line `collect` logs. A truncated sweep's line says how the read
    /// ended, when the last byte arrived and what the channel wrote on stderr, which
    /// between them tell a script that died on the server from a channel that stalled
    /// from output the agent misread.
    public static func logLine(
        _ outcome: Outcome, batches: Int, context: LogContext?, stderr: String
    ) -> String {
        var line = "sweep: "
        if let id = context?.locationID { line += "\(id): " }
        line += "\(outcome.hits.count) hit(s)"
        if !outcome.goneRoots.isEmpty { line += " and \(outcome.goneRoots.count) root(s) gone" }
        if !outcome.unreadable.isEmpty {
            line += ", \(outcome.unreadable.count) unreadable dir(s)"
        }
        line += " in \(String(format: "%.2f", outcome.duration))s"
        line += " over \(batches) batch(es), \(outcome.bytes) bytes"
        if outcome.truncated {
            var why = ["ended on \(outcome.ending.summary)"]
            if let last = outcome.lastByteAfter {
                why.append("last byte at \(String(format: "%.2f", last))s")
            } else {
                why.append("no byte arrived")
            }
            let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            why.append(
                tail.isEmpty
                    ? "nothing on stderr"
                    : "stderr: \(String(tail.suffix(ExecChannelDeath.stderrTailLimit)))")
            line += " (TRUNCATED: \(why.joined(separator: "; ")))"
        }
        if let context {
            line += "; roots \(context.shallowRoots) shallow, \(context.recursiveRoots) recursive"
            line += "; window " + (context.windowMinutes.map { "\($0) min" } ?? "unbounded")
            line += context.full ? "; full" : "; incremental"
        }
        return line
    }

    /// Byte search; the output is parsed as bytes throughout because a filename may contain a
    /// newline and need not be valid UTF-8 (docs/design/security.md,
    /// docs/design/names-and-attributes.md).
    public static func find(_ needle: Data, in haystack: Data, from: Int = 0) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let bytes = [UInt8](haystack)
        let pattern = [UInt8](needle)
        var index = max(0, from)
        let last = bytes.count - pattern.count
        while index <= last {
            if bytes[index] == pattern[0] {
                var offset = 1
                while offset < pattern.count, bytes[index + offset] == pattern[offset] { offset += 1 }
                if offset == pattern.count { return index }
            }
            index += 1
        }
        return nil
    }
}
