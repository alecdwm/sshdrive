import XCTest
@testable import SSHProcess

/// Every child `Spawn.run` starts is reaped when it exits, whether or not its owner ever
/// asks, and the exit it had is still what `poll` and `wait` report afterwards.
final class SpawnReapingTests: XCTestCase {

    private func spawn(_ script: String, newProcessGroup: Bool = false) throws -> SpawnedProcess {
        try Spawn.run(
            executable: "/bin/sh", argv: ["/bin/sh", "-c", script],
            environment: ProcessInfo.processInfo.environment,
            stdinFromDevNull: true, newProcessGroup: newProcessGroup)
    }

    /// A zombie still answers `kill(pid, 0)`; only a reaped pid is `ESRCH`.
    private func waitUntilGone(_ pid: pid_t, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    func testAChildNobodyPollsIsReapedAndKeepsItsStatus() throws {
        let process = try spawn("exit 7")
        XCTAssertTrue(waitUntilGone(process.pid), "an exited child nobody waited on is not left a zombie")
        // The pid is free a moment before the reaper stores the exit, so wait for that first.
        XCTAssertEqual(Spawn.wait(pid: process.pid), ProcessExit(status: 7), "a late wait reads the real exit")
        XCTAssertEqual(Spawn.poll(pid: process.pid), ProcessExit(status: 7))
        XCTAssertEqual(process.poll(), ProcessExit(status: 7))
    }

    func testATerminatedChildNobodyPollsIsReaped() throws {
        let process = try spawn("exec sleep 30")
        XCTAssertNil(process.poll())
        Spawn.terminate(process, grace: 0.5)
        XCTAssertTrue(waitUntilGone(process.pid), "terminate's target is reaped without anyone polling it")
        XCTAssertEqual(process.wait().signal, SIGTERM)
    }

    /// A child starts with no signal blocked and none ignored, whatever the thread that
    /// spawns it blocks and whatever this process ignores. Staged on SIGTERM, the signal
    /// `terminate` sends first: a libdispatch worker blocks it, and the agent ignores it
    /// to take it on a dispatch source (measured on macOS 27.2, 2026-12-08). Either one
    /// passed on is a child TERM never reaches. `sleep` is spawned directly because a
    /// shell may clear its own mask.
    func testAChildStartsWithNothingBlockedOrIgnored() throws {
        var term = sigset_t()
        sigemptyset(&term)
        sigaddset(&term, SIGTERM)
        var previousMask = sigset_t()
        pthread_sigmask(SIG_BLOCK, &term, &previousMask)
        let previousAction = signal(SIGTERM, SIG_IGN)
        let spawned = Result {
            try Spawn.run(
                executable: "/bin/sleep", argv: ["/bin/sleep", "30"],
                environment: ProcessInfo.processInfo.environment, stdinFromDevNull: true)
        }
        signal(SIGTERM, previousAction)
        pthread_sigmask(SIG_SETMASK, &previousMask, nil)
        let process = try spawned.get()
        defer { if process.poll() == nil { kill(process.pid, SIGKILL) } }

        kill(process.pid, SIGTERM)
        XCTAssertTrue(waitUntilGone(process.pid), "TERM ended the child by itself")
        XCTAssertEqual(process.wait().signal, SIGTERM)
    }

    /// `newSession` leads a session and a group of its own, so a group kill reaches what
    /// the child leaves behind, and has no controlling terminal, as nothing the agent
    /// starts under launchd has. The login-shell snapshot runs in one: an interactive
    /// shell in a group of its own on a terminal stops on `SIGTTOU`. The terminal half
    /// holds trivially where the test itself has no terminal.
    func testANewSessionLeadsItsGroupWithNoControllingTerminal() throws {
        let process = try Spawn.run(
            executable: "/bin/sleep", argv: ["/bin/sleep", "30"],
            environment: ProcessInfo.processInfo.environment, stdinFromDevNull: true,
            newSession: true)
        defer {
            kill(-process.pid, SIGKILL)
            _ = process.wait()
        }
        XCTAssertEqual(getsid(process.pid), process.pid, "it leads a session of its own")
        XCTAssertEqual(getpgid(process.pid), process.pid, "and a group of its own")

        let shell = try Spawn.run(
            executable: "/bin/sh", argv: ["/bin/sh", "-c", "exec 2>/dev/null; exec 3</dev/tty"],
            environment: ProcessInfo.processInfo.environment, stdinFromDevNull: true,
            newSession: true)
        XCTAssertNotEqual(shell.wait().status, 0, "/dev/tty opens only on a controlling terminal")
    }

    func testASignalDeathReportsTheSignal() throws {
        let process = try spawn("exec sleep 30")
        kill(process.pid, SIGKILL)
        XCTAssertEqual(process.wait(), ProcessExit(status: -1, signal: SIGKILL))
    }

    func testPollingTwiceKeepsTheExit() throws {
        let process = try spawn("exit 3")
        let first = process.wait()
        XCTAssertEqual(first, ProcessExit(status: 3))
        XCTAssertEqual(Spawn.poll(pid: process.pid), first, "a second reader does not get ECHILD's -1")
    }

    func testCaptureStillReportsTheExitStatus() throws {
        let result = try Spawn.capture(
            executable: "/bin/sh", argv: ["/bin/sh", "-c", "echo out; echo err >&2; exit 5"],
            environment: ProcessInfo.processInfo.environment, timeout: 5)
        XCTAssertEqual(result.exit, ProcessExit(status: 5))
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "out\n")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "err\n")
    }
}
