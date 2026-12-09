import Foundation
import XCTest

@testable import AgentCore
import SSHProcess

/// The sweep's reader and the exec channel's opening read share one marker: the sweep
/// prints the channel's sentinel a second time as its closing marker
/// (docs/design/change-detection.md), so only the sweep's reader may consume that second
/// copy (docs/design/security.md).
final class RemoteSweepTests: XCTestCase {

    private let sentinel = Sentinel(hex: "5f3c0e9a1b2d4c6e8f0a1b2c3d4e5f60")
    private var writeEnds: [Int32] = []

    override func tearDown() {
        for fd in writeEnds { close(fd) }
        writeEnds = []
    }

    /// A channel's stdout holding `bytes`, whose first read returns all of them: they
    /// are in the pipe before the stream's reader thread starts, and one `read(2)` takes
    /// everything a pipe holds. The write end stays open until tear-down, as a channel's
    /// does while anything on the server still holds it.
    private func channel(holding bytes: Data) throws -> PipeByteStream {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0, "pipe failed, errno \(errno)")
        let written = bytes.withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) }
        XCTAssertEqual(written, bytes.count)
        writeEnds.append(fds[1])
        return PipeByteStream(readFD: fds[0], writeFD: -1, label: "remote-sweep-tests")
    }

    private func record(_ text: String) -> Data { Data(text.utf8) + Data([0]) }

    /// What a channel carries once a short sweep has finished: the account's rc noise,
    /// the opening marker, the server's clock, one record per hit, and the closing
    /// marker, which is the opening marker again.
    private var finishedSweep: (noise: Data, afterOpening: Data, all: Data) {
        let noise = Data("Welcome to Ubuntu 24.04 LTS\n".utf8)
        let afterOpening = record("1764806400") + record("./docs/a.txt")
            + record("./docs/b.txt") + Data(sentinel.marker)
        return (noise, afterOpening, noise + Data(sentinel.marker) + afterOpening)
    }

    /// The whole of a sweep's output arrives in the read that carries the opening marker
    /// whenever the agent gets to the channel after the sweep has finished. The opening
    /// read takes the opening marker and nothing after it, so the sweep's reader still
    /// finds its closing marker, and the sweep is complete.
    func testTheWholeSweepInTheOpeningReadIsStillACompleteSweep() async throws {
        let sweep = finishedSweep
        let stream = try channel(holding: sweep.all)
        defer { stream.close() }

        let opening = await ExecChannelOpening.read(
            from: stream, sentinel: sentinel, deadline: SystemTimeSource().deadline(after: 5))
        XCTAssertTrue(opening.opened)
        XCTAssertEqual(opening.prefix, sweep.noise)
        XCTAssertEqual(
            opening.remainder, sweep.afterOpening,
            "every byte after the opening marker, closing marker included, goes back to the stream")

        let started = Date()
        let outcome = await RemoteSweep.collect(
            stream: stream, sentinel: sentinel, usesPrintf: false, timeout: 5)
        XCTAssertEqual(outcome.ending, .closingMarker)
        XCTAssertFalse(outcome.truncated)
        XCTAssertEqual(outcome.serverTime, 1_764_806_400)
        XCTAssertEqual(
            outcome.hits.map { String(decoding: $0.path, as: UTF8.self) },
            ["./docs/a.txt", "./docs/b.txt"])
        XCTAssertEqual(outcome.bytes, sweep.afterOpening.count - sentinel.marker.count)
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 2,
            "the closing marker ended the read; the channel is still open and would not have")
    }

    /// The control: an opening read that also looks for a closing marker - a
    /// `SentinelParser` built with `expectsAClosingSentinel`, its payload handed back to
    /// the stream - on the output of a sweep with no hits. It takes the closing marker and
    /// the NUL in front of it, and the sweep's reader waits out its deadline holding ten
    /// bytes: the server's clock without its NUL, which is the line
    /// `sweep: 0 hit(s) in 900.18s over 1 batch(es), 10 bytes (TRUNCATED)` where a
    /// complete sweep with no hits reads 11.
    func testTheControlAnOpeningReadThatTakesTheClosingMarkerStrandsTheSweep() async throws {
        let afterOpening = record("1764806400") + Data(sentinel.marker)
        let stream = try channel(holding: Data(sentinel.marker) + afterOpening)
        defer { stream.close() }

        var parser = SentinelParser(sentinel: sentinel, expectsAClosingSentinel: true)
        try await stream.drain(timeout: 5) { chunk in
            parser.append(chunk)
            return parser.sawOpeningSentinel
        }
        XCTAssertTrue(parser.sawClosingSentinel, "the closing marker went with the opening read")
        stream.pushBack(parser.payload)

        let outcome = await RemoteSweep.collect(
            stream: stream, sentinel: sentinel, usesPrintf: false, timeout: 1)
        XCTAssertEqual(outcome.ending, .deadline)
        XCTAssertEqual(outcome.bytes, 10)
        XCTAssertNil(outcome.serverTime)
        XCTAssertTrue(outcome.hits.isEmpty)
    }

    /// The opening read on its own: whatever follows the marker in the same read is
    /// handed back byte for byte, including a second copy of the marker and the NUL in
    /// front of it, which the login-shell snapshot's parser would strip.
    func testTheOpeningReadHandsBackEveryByteAfterTheMarker() async throws {
        let after = record("x") + Data(sentinel.marker) + Data("tail".utf8)
        let stream = try channel(holding: Data(sentinel.marker) + after)
        defer { stream.close() }

        let opening = await ExecChannelOpening.read(
            from: stream, sentinel: sentinel, deadline: SystemTimeSource().deadline(after: 5))
        XCTAssertTrue(opening.opened)
        XCTAssertEqual(opening.remainder, after)
        let reread = try await stream.read(
            upTo: 4096, deadline: SystemTimeSource().deadline(after: 5))
        XCTAssertEqual(reread, after, "and it is the stream's next read")
    }

    /// The parser the opening read uses never looks for a closing marker; the login-shell
    /// snapshot's still stops at one.
    func testOnlyAParserThatExpectsAClosingSentinelStopsAtOne() {
        let output = Data(sentinel.marker) + record("PATH=/usr/bin") + Data(sentinel.marker)

        var opening = SentinelParser(sentinel: sentinel)
        opening.append(output)
        XCTAssertFalse(opening.sawClosingSentinel)
        XCTAssertEqual(opening.payload, record("PATH=/usr/bin") + Data(sentinel.marker))

        var snapshot = SentinelParser(sentinel: sentinel, expectsAClosingSentinel: true)
        snapshot.append(output)
        XCTAssertTrue(snapshot.sawClosingSentinel)
        XCTAssertEqual(snapshot.environment["PATH"], "/usr/bin")
    }

    /// A channel that ends without the closing marker is a truncated sweep that ended on
    /// EOF, and says when its last byte came.
    func testAChannelThatEndsWithoutTheClosingMarkerIsTruncatedAtEOF() async throws {
        let stream = try channel(holding: record("1764806400") + record("./docs/a.txt"))
        defer { stream.close() }
        for fd in writeEnds { close(fd) }
        writeEnds = []

        let outcome = await RemoteSweep.collect(
            stream: stream, sentinel: sentinel, usesPrintf: false, timeout: 5)
        XCTAssertEqual(outcome.ending, .endOfStream)
        XCTAssertTrue(outcome.truncated)
        XCTAssertNil(outcome.serverTime, "a truncated sweep stores no server time")
        XCTAssertEqual(outcome.hits.count, 1)
        XCTAssertNotNil(outcome.lastByteAfter)
    }

    /// A channel that says nothing at all is truncated at the deadline, with no last byte.
    func testAChannelThatSaysNothingIsTruncatedAtTheDeadline() async throws {
        let stream = try channel(holding: Data())
        defer { stream.close() }

        let outcome = await RemoteSweep.collect(
            stream: stream, sentinel: sentinel, usesPrintf: false, timeout: 0.5)
        XCTAssertEqual(outcome.ending, .deadline)
        XCTAssertNil(outcome.lastByteAfter)
        XCTAssertEqual(outcome.bytes, 0)
    }

    // MARK: Waiting for the channel's exit

    /// An exec channel that never exits, counting how often `run` asks whether it has.
    private final class ChannelThatNeverExits: RemoteExecChannel, @unchecked Sendable {
        let stream: PipeByteStream
        let prefix = Data()
        let stderrText = ""
        private let lock = NSLock()
        private var reads = 0

        init(stream: PipeByteStream) { self.stream = stream }

        var exitStatusReads: Int {
            lock.lock()
            defer { lock.unlock() }
            return reads
        }

        func sendHeartbeat() async throws {}
        func endInput() {}
        func close() { stream.close() }
        func exitStatus() -> ProcessExit? {
            lock.lock()
            defer { lock.unlock() }
            reads += 1
            return nil
        }
    }

    /// A master whose one exec channel is `channel`. Nothing here opens an SFTP channel.
    private final class MasterWithOneChannel: RemoteMaster, @unchecked Sendable {
        final class NoSFTPChannel: RemoteSFTPChannel, @unchecked Sendable {
            let stream: PipeByteStream
            let stderrText = ""
            init(stream: PipeByteStream) { self.stream = stream }
            func close() {}
        }
        struct NoSFTP: Error {}

        let channel: ChannelThatNeverExits
        init(_ channel: ChannelThatNeverExits) { self.channel = channel }

        var isRunning: Bool { get async { true } }
        var lastStderr: String { get async { "" } }
        func check() async -> Bool { true }
        func shutdown() async {}
        func openSFTPChannel(readinessDeadline: TimeInterval) async throws -> NoSFTPChannel {
            throw NoSFTP()
        }
        func openExecChannel(script: RemoteScript, readinessDeadline: TimeInterval) async throws
            -> ChannelThatNeverExits
        {
            channel
        }
    }

    private let plan = SweepPlan(
        shallowRoots: ["./docs"], recursiveRoots: [], flavour: .gnu, takesCmin: true,
        takesPrintf: true, windowMinutes: 61)

    /// A sweep stuck in `find` past its deadline gives up at once. Its channel is still
    /// running, so there is no exit to wait for before reading its stderr, and a wait on
    /// the real clock would hold the channel open while a scenario's virtual clock ran on.
    func testASweepThatRunsIntoItsDeadlineDoesNotWaitForTheChannelToExit() async throws {
        let master = MasterWithOneChannel(ChannelThatNeverExits(stream: try channel(holding: Data())))
        do {
            _ = try await RemoteSweep.run(
                master: master, canonicalRoot: "/srv/data", plan: plan, timeout: 0.2)
            XCTFail("a channel that never answers should time out")
        } catch RemoteSweep.Failure.timedOut(_) {}
        XCTAssertEqual(master.channel.exitStatusReads, 0, "a timed-out sweep waited for its channel")
    }

    /// The control: a channel that ended without the closing marker is waited for,
    /// briefly, because what its mux client writes on the way out explains the EOF.
    func testASweepWhoseChannelEndedEarlyWaitsForItsMuxClient() async throws {
        let stream = try channel(holding: record("1764806400"))
        for fd in writeEnds { close(fd) }
        writeEnds = []
        let master = MasterWithOneChannel(ChannelThatNeverExits(stream: stream))
        do {
            _ = try await RemoteSweep.run(
                master: master, canonicalRoot: "/srv/data", plan: plan, timeout: 5)
            XCTFail("a channel that ended without the closing marker should fail")
        } catch RemoteSweep.Failure.endedEarly(_) {}
        XCTAssertGreaterThan(master.channel.exitStatusReads, 0)
    }

    // MARK: The log line

    private func outcome(
        ending: RemoteSweep.Ending, bytes: Int, lastByteAfter: TimeInterval?
    ) -> RemoteSweep.Outcome {
        RemoteSweep.Outcome(
            serverTime: ending == .closingMarker ? 1_764_806_400 : nil,
            hits: [SweepHit(path: Data("./a".utf8))], duration: 900.18, bytes: bytes,
            ending: ending, lastByteAfter: lastByteAfter)
    }

    func testTheLogLineCarriesTheLocationAndThePlanShape() {
        let plan = SweepPlan(
            shallowRoots: ["./a", "./b", "./c"], recursiveRoots: ["./pinned"],
            flavour: .gnu, takesCmin: true, takesPrintf: true, windowMinutes: 61)
        let context = RemoteSweep.LogContext(plan: plan, locationID: "LOC-1", full: false)
        XCTAssertEqual(context.shallowRoots, 3)
        XCTAssertEqual(context.recursiveRoots, 1)
        let line = RemoteSweep.logLine(
            outcome(ending: .closingMarker, bytes: 11, lastByteAfter: 0.2),
            batches: plan.batches.count, context: context, stderr: "ignored when complete")
        XCTAssertEqual(
            line,
            "sweep: LOC-1: 1 hit(s) in 900.18s over 2 batch(es), 11 bytes; "
                + "roots 3 shallow, 1 recursive; window 61 min; incremental")
    }

    func testTheLogLineOfATruncatedSweepSaysHowItEnded() {
        let context = RemoteSweep.LogContext(
            locationID: "LOC-1", shallowRoots: 1, recursiveRoots: 0, windowMinutes: nil,
            full: true)
        let eof = RemoteSweep.logLine(
            outcome(ending: .endOfStream, bytes: 0, lastByteAfter: nil), batches: 1,
            context: context, stderr: "sh: 1: cd: can't cd to /srv/gone\n")
        XCTAssertEqual(
            eof,
            "sweep: LOC-1: 1 hit(s) in 900.18s over 1 batch(es), 0 bytes (TRUNCATED: ended on "
                + "EOF without the closing marker; no byte arrived; stderr: sh: 1: cd: can't cd "
                + "to /srv/gone); roots 1 shallow, 0 recursive; window unbounded; full")

        let deadline = RemoteSweep.logLine(
            outcome(ending: .deadline, bytes: 10, lastByteAfter: 0.42), batches: 1,
            context: context, stderr: "")
        XCTAssertTrue(deadline.contains("ended on the deadline, without the closing marker"), deadline)
        XCTAssertTrue(deadline.contains("last byte at 0.42s"), deadline)
        XCTAssertTrue(deadline.contains("nothing on stderr"), deadline)

        let failed = RemoteSweep.logLine(
            outcome(ending: .readFailed("ssh channel I/O failed"), bytes: 0, lastByteAfter: nil),
            batches: 1, context: nil, stderr: "")
        XCTAssertTrue(failed.hasPrefix("sweep: 1 hit(s)"), "no context, no location: \(failed)")
        XCTAssertTrue(failed.contains("a read error (ssh channel I/O failed)"), failed)
    }

    /// The roots gone and the directories the sweep could not read are counted, a
    /// directory named by both the root tests and the second walk once (`SQ-093`).
    func testTheLogLineCountsWhatTheSweepCouldNotRead() {
        let outcome = RemoteSweep.Outcome(
            serverTime: 1_764_806_400, hits: [], duration: 0.5, bytes: 64,
            ending: .closingMarker, lastByteAfter: 0.4, goneRoots: [Data("./old".utf8)],
            unreadable: [Data("./pins/A".utf8), Data("./docs/B".utf8), Data("./pins/A".utf8)])
        XCTAssertEqual(outcome.unreadable, [Data("./pins/A".utf8), Data("./docs/B".utf8)])
        XCTAssertEqual(
            RemoteSweep.logLine(outcome, batches: 2, context: nil, stderr: ""),
            "sweep: 0 hit(s) and 1 root(s) gone, 2 unreadable dir(s) in 0.50s over 2 batch(es), 64 bytes")
    }

    /// The stderr in the line is the tail, bounded as an exec channel's death is.
    func testTheLogLineCarriesOnlyTheTailOfStderr() {
        let noise = String(repeating: "find: './x': Permission denied\n", count: 200) + "the end"
        let line = RemoteSweep.logLine(
            outcome(ending: .endOfStream, bytes: 0, lastByteAfter: nil), batches: 1,
            context: nil, stderr: noise)
        XCTAssertTrue(line.contains("the end)"), line)
        XCTAssertLessThan(line.count, 400 + ExecChannelDeath.stderrTailLimit)
    }
}
