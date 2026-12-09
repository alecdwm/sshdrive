import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import SFTP
import SSHProcess
import ServerModel
import Testing

/// The seams the resilience scenarios stand on: the driven clock's cancellable sleep, the
/// change detector's loop on that clock, and the connect path after authentication run
/// against an in-process master (docs/design/testing.md).
extension AgentScenarios {

    @Suite struct SeamScenarios {

        // MARK: The driven clock

        /// A cancelled sleep returns at once and leaves nothing parked, without the clock
        /// moving.
        @Test func aCancelledVirtualSleepReturns() async throws {
            let clock = VirtualAgentClock()
            let start = clock.uptime()
            let sleeper = Task { await clock.sleep(seconds: 60) }
            try await Self.waitFor { clock.sleeperCount == 1 }
            #expect(clock.nextDeadline == start + 60)

            sleeper.cancel()
            await sleeper.value
            #expect(clock.sleeperCount == 0)
            #expect(clock.nextDeadline == nil)
            #expect(clock.uptime() == start, "nothing advanced the clock")
        }

        /// A task cancelled before it sleeps does not park at all.
        @Test func aSleepInACancelledTaskDoesNotPark() async {
            let clock = VirtualAgentClock()
            let sleeper = Task {
                while !Task.isCancelled { await Task.yield() }
                await clock.sleep(seconds: 60)
            }
            sleeper.cancel()
            await sleeper.value
            #expect(clock.sleeperCount == 0)
        }

        /// `advanceToNextDeadline` moves exactly to the earliest parked sleeper.
        @Test func advancingToTheNextDeadlineReleasesTheEarliestSleeper() async throws {
            let clock = VirtualAgentClock()
            let start = clock.uptime()
            let short = Task { await clock.sleep(seconds: 2) }
            let long = Task { await clock.sleep(seconds: 30) }
            try await Self.waitFor { clock.sleeperCount == 2 }

            #expect(await clock.advanceToNextDeadline())
            await short.value
            #expect(clock.uptime() == start + 2)
            #expect(clock.sleeperCount == 1)
            #expect(clock.nextDeadline == start + 30)

            long.cancel()
            await long.value
            #expect(await clock.advanceToNextDeadline() == false)
        }

        /// A sleep moves the wall clock and the clock that counts sleep, and leaves uptime and
        /// every sleeper on it where they were; a step of the wall clock moves it alone.
        @Test func aSleepAndAWallClockStepMoveDifferentClocks() async throws {
            let clock = VirtualAgentClock()
            let wall = clock.now()
            let uptime = clock.uptime()
            let continuous = clock.continuousTime()
            let sleeper = Task { await clock.sleep(seconds: 30) }
            try await Self.waitFor { clock.sleeperCount == 1 }

            clock.advanceAsleep(600)
            #expect(clock.now() == wall + 600)
            #expect(clock.continuousTime() == continuous + 600)
            #expect(clock.uptime() == uptime, "uptime stops while the Mac sleeps")
            #expect(clock.sleeperCount == 1, "and so does every timer on it")

            clock.jumpWallClock(by: 600)
            #expect(clock.now() == wall + 1200)
            #expect(clock.continuousTime() == continuous + 600, "a step is not a sleep")
            #expect(clock.uptime() == uptime)

            clock.advance(30)
            await sleeper.value
            #expect(clock.continuousTime() == continuous + 630)
            #expect(clock.uptime() == uptime + 30)
        }

        /// A sleep that counts sleep goes off at the wake from a sleep that passed its
        /// deadline - the first move of the clock after it - while a sleep on uptime still
        /// waits for its time awake. It is no part of the schedule `requestedSleeps` holds.
        @Test func aSleepThatCountsSleepGoesOffAtTheWake() async throws {
            let clock = VirtualAgentClock()
            let start = clock.uptime()
            let look = Task { await clock.sleep(continuousSeconds: 15) }
            let heartbeat = Task { await clock.sleep(seconds: 15) }
            try await Self.waitFor { clock.sleeperCount == 2 }
            #expect(clock.nextDeadline == start + 15)

            clock.advanceAsleep(600)
            #expect(clock.sleeperCount == 2, "nothing goes off while the Mac sleeps")
            #expect(clock.nextDeadline == start + 15 - 600, "the look is due at the wake")
            #expect(await clock.advanceToNextDeadline())
            await look.value
            #expect(clock.uptime() == start, "with no time awake")
            #expect(clock.sleeperCount == 1, "the heartbeat still owes its 15 s awake")

            clock.advance(15)
            await heartbeat.value
            #expect(clock.requestedSleeps == [15])
        }

        /// A reboot starts uptime and the clock that counts sleep again under a new boot,
        /// runs the wall clock on by the time the Mac was off, and leaves a parked sleeper
        /// the time it still had to wait.
        @Test func aRebootStartsBothMonotonicClocksUnderANewBoot() async throws {
            let clock = VirtualAgentClock()
            let wall = clock.now()
            let boot = clock.bootIdentifier()
            let sleeper = Task { await clock.sleep(seconds: 30) }
            try await Self.waitFor { clock.sleeperCount == 1 }
            clock.advance(10)

            clock.reboot(downFor: 120, uptimeAtBoot: 25)
            #expect(clock.bootIdentifier() != boot)
            #expect(clock.now() == wall + 130)
            #expect(clock.uptime() == 25)
            #expect(clock.continuousTime() == 25)
            #expect(clock.nextDeadline == 45, "20 s still to wait")
            clock.advance(20)
            await sleeper.value
        }

        /// The system's two monotonic clocks count from boot, not from the start of the
        /// process, and the boot identifier is the same on every read: what lets a reading
        /// one run of the agent stores mean something to the next run. The clock that
        /// counts sleep is compared with the time since boot the kernel reports by another
        /// route, to within 5 s and a part in a thousand: on Darwin that figure comes off
        /// the wall clock, which NTP disciplines and the raw clock does not follow.
        @Test func theSystemClocksCountFromBoot() throws {
            let clock = SystemAgentClock()
            #if canImport(Darwin)
                var boottime = timeval()
                var size = MemoryLayout<timeval>.stride
                var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
                try #require(sysctl(&mib, 2, &boottime, &size, nil, 0) == 0)
                let sinceBoot =
                    Date().timeIntervalSince1970
                    - (Double(boottime.tv_sec) + Double(boottime.tv_usec) / 1_000_000)
            #else
                let uptime = try String(contentsOfFile: "/proc/uptime", encoding: .utf8)
                let sinceBoot = try #require(
                    uptime.split(separator: " ").first.flatMap { Double($0) })
                let bootID = try String(
                    contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)
                #expect(
                    clock.bootIdentifier()
                        == bootID.trimmingCharacters(in: .whitespacesAndNewlines))
            #endif
            #expect(abs(clock.continuousTime() - sinceBoot) < 5 + sinceBoot / 1000)
            #expect(clock.uptime() <= clock.continuousTime() + 0.001)
            #expect(!clock.bootIdentifier().isEmpty)
            #expect(clock.bootIdentifier() == SystemAgentClock().bootIdentifier())
        }

        // MARK: The detector's loop

        /// The loop's sleep is on the agent's clock: advancing it past the idle interval
        /// runs the next cycle with no real waiting, and `stop()` ends a parked sleep.
        @Test func theDetectorLoopRunsOnTheAgentClock() async throws {
            let clock = VirtualAgentClock()
            let harness = try AgentHarness(clock: clock)
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()

            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            await detector.start()
            try await Self.waitFor { await detector.status()["cycles"] as? Int == 1 }
            try await Self.waitFor { clock.nextDeadline != nil }

            // Untouched, the interval is the idle one, and the loop wakes at most every
            // minute to re-read the schedule.
            let firstCycleAt = clock.now()
            try await Self.drive(clock) { await detector.status()["cycles"] as? Int == 2 }
            #expect(await detector.status()["cycles"] as? Int == 2)
            #expect(clock.now() - firstCycleAt >= PollSchedule.idleInterval)

            await detector.stop()
            #expect(clock.sleeperCount == 0, "stop() cancelled the loop's sleep")
        }

        // MARK: The connect path after authentication

        /// `establish` runs channel 1, the real channel probe, the real server probe and
        /// the capability cache over an in-process master whose SFTP channels are a real
        /// SFTP v3 wire stream to `FakeSFTPServer`.
        @Test func establishRunsOverAnInProcessMaster() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let server = FakeSFTPServer(profile: .debian, root: "/srv/fake")
            server.put("hello.txt", contents: Data("hi".utf8))
            let master = StubMaster { server.makeStream() }

            let transport = try await SSHBackedTransport.establish(
                master: master, location: location, uploadTag: "t0000000",
                capabilityCache: harness.capabilityCache, clock: harness.clock)

            #expect(await master.sftpOpened == 3, "channel 1, then the probe's two")
            #expect(transport.budget == .unrestricted)
            #expect(!transport.transfersShareMetadataChannel)
            #expect(await master.execOpened == 1, "one server probe")
            #expect(!transport.probe.hasShellAccess)
            #expect(transport.execMaster != nil)
            #expect(harness.capabilityCache.channelBudget(locationID: location.id) == .unrestricted)
            let names = try await transport.readdir(.root).map(\.name)
            #expect(names.contains(Data("hello.txt".utf8)))
            await transport.shutdown()
            #expect(await master.shutdowns == 1)
        }

        /// With the driven clock in the SFTP configuration, a server that never answers the
        /// handshake fails `establish` in model time, and the master is shut down.
        @Test func aSilentServerFailsTheHandshakeInModelTime() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            // A clock of its own, so the only sleeper on it is the SFTP client's sweeper
            // and every advance is one of its ticks.
            let clock = VirtualAgentClock()
            let master = StubMaster { SilentStream() }
            var configuration = SFTPClient.Configuration()
            configuration.clock = clock

            let attempt = Task {
                try await SSHBackedTransport.establish(
                    master: master, location: location, uploadTag: "t0000000",
                    capabilityCache: harness.capabilityCache, clock: clock,
                    sftpConfiguration: configuration)
            }
            let start = clock.now()
            try await Self.drive(clock) { await master.shutdowns > 0 }
            try #require(await master.shutdowns == 1)
            await #expect(throws: (any Error).self) { try await attempt.value }
            #expect(clock.now() - start >= 20, "the 20 s metadata deadline, in model time")
            #expect(clock.now() - start < 21)
        }

        /// The SFTP client's deadlines are on the clock that counts sleep, in model time as
        /// in the agent: ten seconds into a handshake the server never answers, the wall
        /// clock steps an hour forward and the handshake is still waiting; it then steps two
        /// hours back and the handshake still fails at its 20 s.
        @Test func aStepOfTheWallClockMovesNoSFTPDeadline() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let clock = VirtualAgentClock()
            let master = StubMaster { SilentStream() }
            var configuration = SFTPClient.Configuration()
            configuration.clock = clock

            let attempt = Task {
                try await SSHBackedTransport.establish(
                    master: master, location: location, uploadTag: "t0000000",
                    capabilityCache: harness.capabilityCache, clock: clock,
                    sftpConfiguration: configuration)
            }
            let start = clock.continuousTime()
            try await Self.drive(clock) { clock.continuousTime() - start >= 10 }
            clock.jumpWallClock(by: 3600)
            _ = await clock.advanceToNextDeadline()
            // Real time for a failure the step set off to reach the master.
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(
                await master.shutdowns == 0,
                "an hour forward on the wall clock failed the handshake")

            clock.jumpWallClock(by: -7200)
            try await Self.drive(clock) { await master.shutdowns > 0 }
            await #expect(throws: (any Error).self) { try await attempt.value }
            let elapsed = clock.continuousTime() - start
            #expect(elapsed >= 20, "the 20 s metadata deadline, in model time")
            #expect(
                elapsed < 21, "two hours back on the wall clock held the handshake past its 20 s")
        }

        /// **F17** - a read's deadline counts the time asleep. A read on a pipe nothing
        /// writes to, with 60 s to wait: an hour forward on the wall clock and 30 s awake
        /// leave it waiting, and a sleep of two minutes ends it at the wake, with no time
        /// awake after it. A deadline on uptime would still owe its last 30 s, and a bound
        /// counted on the clock that counts sleep - a sweep's, a probe's - would wait that
        /// long past its end for the read to come back.
        @Test func f17AReadDeadlineCountsTheTimeAsleep() async throws {
            let clock = VirtualAgentClock()
            var fds: [Int32] = [0, 0]
            try #require(pipe(&fds) == 0)
            let stream = PipeByteStream(readFD: fds[0], writeFD: -1, label: "f17")
            defer {
                close(fds[1])
                stream.close()
            }
            let outcome = ReadOutcome()
            let read = Task {
                do {
                    _ = try await stream.read(upTo: 16, deadline: clock.deadline(after: 60))
                    outcome.set(nil)
                } catch {
                    outcome.set(error)
                }
            }
            try await Self.waitFor { clock.sleeperCount == 1 }

            clock.jumpWallClock(by: 3600)
            clock.advance(30)
            // Real time for a timer the step or the time awake set off.
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(!outcome.ended, "F17: the read gave up before its 60 s")

            clock.advanceAsleep(120)
            let wake = clock.uptime()
            clock.advance(0)
            try await Self.waitFor { outcome.ended }
            // A read still waiting is ended by the close, which is not a timeout.
            stream.close()
            await read.value
            #expect(
                outcome.error as? ByteStreamError == .readTimedOut,
                "F17: the read did not give up at the wake: \(String(describing: outcome.error))")
            #expect(clock.uptime() == wake, "F17: the read owed time awake after the wake")
        }

        /// **F18** - a read that ends leaves no timer behind. `FakeSFTPStream`, the stream
        /// `FakeSFTPServer` hands a client: a parked read with 60 s to wait arms one sleeper on
        /// the driven clock, and the server's answer, or the end of the stream, takes it off
        /// again at once, with the clock where it was. A timer left parked is one more deadline
        /// for a harness to advance to and one more sleeper in a count a scenario waits on.
        @Test func f18AReadThatEndsLeavesNoTimerBehind() async throws {
            let clock = VirtualAgentClock()
            let stream = FakeSFTPServer(profile: .debian).makeStream()
            let start = clock.uptime()

            let answered = Task {
                try await stream.read(upTo: 4096, deadline: clock.deadline(after: 60))
            }
            try await Self.waitFor { clock.sleeperCount == 1 }
            // SSH_FXP_INIT, version 3.
            try await stream.write(Data([0, 0, 0, 5, 1, 0, 0, 0, 3]))
            let version = try await answered.value
            #expect(version.count > 5 && version[4] == 2, "the server answered SSH_FXP_VERSION")
            let answeredCleared = await Self.becomes { clock.sleeperCount == 0 }
            #expect(answeredCleared, "F18: the answered read's timer is still parked")

            let ended = Task {
                try await stream.read(upTo: 4096, deadline: clock.deadline(after: 60))
            }
            try await Self.waitFor { clock.sleeperCount == 1 }
            stream.endOfStream()
            let eof = try await ended.value
            #expect(eof.isEmpty, "the end of the stream reads as EOF")
            let endedCleared = await Self.becomes { clock.sleeperCount == 0 }
            #expect(endedCleared, "F18: the ended read's timer is still parked")
            #expect(clock.uptime() == start, "nothing advanced the clock")
        }

        // MARK: Helpers

        /// Advances the driven clock to each next deadline until `done` holds, polling in
        /// real time while nothing is parked. Bounded in real time, not in steps: under a
        /// loaded suite the task being driven can take many turns to park its next sleep.
        private static func drive(
            _ clock: VirtualAgentClock, until done: @Sendable () async -> Bool
        ) async throws {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if await done() { return }
                if !(await clock.advanceToNextDeadline()) {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            Issue.record("the condition never held")
        }

        /// Real-time polling for a condition another task brings about.
        private static func waitFor(
            _ condition: @Sendable () async -> Bool
        ) async throws {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            Issue.record("the condition never held")
        }

        /// Whether `condition` comes to hold within two seconds of real time, for a test
        /// whose own expectation names what failed.
        private static func becomes(_ condition: @Sendable () async -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if await condition() { return true }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return await condition()
        }
    }
}

/// How a read ended, for a test that must not wait on a read that may never end.
private final class ReadOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var _ended = false
    private var _error: (any Error)?

    func set(_ error: (any Error)?) {
        lock.withLock {
            _ended = true
            _error = error
        }
    }

    var ended: Bool { lock.withLock { _ended } }
    var error: (any Error)? { lock.withLock { _error } }
}

/// An authenticated master with no `ssh` behind it: every SFTP channel is a stream the
/// test hands out, and every exec channel is refused the way a `ForceCommand` account
/// refuses one.
private actor StubMaster<S: ByteStream>: RemoteMaster {
    private let makeStream: @Sendable () -> S
    private(set) var sftpOpened = 0
    private(set) var execOpened = 0
    private(set) var shutdowns = 0

    init(makeStream: @escaping @Sendable () -> S) { self.makeStream = makeStream }

    var isRunning: Bool { shutdowns == 0 }
    var lastStderr: String { "" }
    func check() -> Bool { shutdowns == 0 }
    func shutdown() { shutdowns += 1 }

    func openSFTPChannel(readinessDeadline: TimeInterval) -> StubSFTPChannel<S> {
        sftpOpened += 1
        return StubSFTPChannel(stream: makeStream())
    }

    func openExecChannel(script: RemoteScript, readinessDeadline: TimeInterval) throws
        -> ExecChannel
    {
        execOpened += 1
        throw SSHProcessError.noShellAccess(prefix: Data(OpenSSHPrompts.forceCommandSentence.utf8))
    }
}

private final class StubSFTPChannel<S: ByteStream>: RemoteSFTPChannel, @unchecked Sendable {
    let stream: S
    init(stream: S) { self.stream = stream }
    var stderrText: String { "" }
    func close() { stream.close() }
}

/// A stream whose server never says anything; it ends only when closed.
private final class SilentStream: ByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false

    func read(upTo count: Int, deadline: ReadDeadline) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(returning: Data())
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func write(_ data: Data) async throws {}
    func closeWrite() {}

    func close() {
        lock.lock()
        closed = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(returning: Data()) }
    }
}
