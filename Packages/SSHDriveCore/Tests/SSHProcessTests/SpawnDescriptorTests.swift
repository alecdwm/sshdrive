import XCTest
@testable import SSHProcess

/// **K15**: a child of `Spawn.run` holds its own stdin, stdout and stderr and no other
/// descriptor of this process's. A pipe end that reaches a second child keeps the pipe
/// open for as long as that child runs, so the end of a channel's input never reaches
/// the child it was written for, and an end of file arrives only when an unrelated child
/// exits. Each test below spawns a bystander that lives thirty seconds while a pipe end
/// is open here, closes that end, and expects the other side to see it closed within
/// five.
final class SpawnDescriptorTests: XCTestCase {

    private func spawnBystander() throws -> SpawnedProcess {
        try Spawn.run(
            executable: "/bin/sleep", argv: ["/bin/sleep", "30"],
            environment: ProcessInfo.processInfo.environment, stdinFromDevNull: true)
    }

    private func exits(_ process: SpawnedProcess, within timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if process.poll() != nil { return true }
            usleep(20_000)
        }
        return false
    }

    /// Nothing is ever written to `fd`, so a byte read from it counts as a failure too.
    private func readsEndOfFile(_ fd: Int32, within timeout: TimeInterval) -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, Int32(timeout * 1000)) > 0 else { return false }
        var byte: UInt8 = 0
        return read(fd, &byte, 1) == 0
    }

    /// Closing our end of a child's stdin, which is how a channel ends its input, reaches
    /// the child while a child spawned after it is still running.
    func testTheEndOfAChildsInputReachesItWhileALaterChildRuns() throws {
        let reader = try Spawn.run(
            executable: "/bin/cat", argv: ["/bin/cat"],
            environment: ProcessInfo.processInfo.environment, wantsStdin: true)
        defer {
            if reader.poll() == nil { kill(reader.pid, SIGKILL) }
            _ = reader.wait()
        }
        let bystander = try spawnBystander()
        defer {
            kill(bystander.pid, SIGKILL)
            _ = bystander.wait()
        }

        close(reader.stdinFD)
        XCTAssertTrue(exits(reader, within: 5), "cat saw the end of its input and exited")
    }

    /// A pipe of the test's own stands for every other descriptor open in this process
    /// when a child is spawned: another channel's pipes, and the ends of the pipes `run`
    /// is setting up on another thread, which are open here from `pipe` until the spawn
    /// that hands them over has returned.
    func testAPipeOpenAtTheSpawnReachesNoChild() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return XCTFail("pipe: errno \(errno)") }
        defer { close(ends[0]) }
        let bystander = try spawnBystander()
        defer {
            kill(bystander.pid, SIGKILL)
            _ = bystander.wait()
        }

        close(ends[1])
        XCTAssertTrue(
            readsEndOfFile(ends[0], within: 5), "the bystander holds no copy of the write end")
    }

    /// A standard descriptor the caller does not set up is still shared with this
    /// process: a master's stdout, and the stderr of every child that does not pipe it.
    /// Where only the descriptors the file actions name reach the child, as on Darwin, a
    /// child would otherwise start with them closed. A shell's `exec` redirection fails
    /// on a descriptor that is not open, and the shell then exits non-zero.
    func testAChildStillSharesTheStandardDescriptorsItIsNotGiven() throws {
        for fd: Int32 in 0 ... 2 where fcntl(fd, F_GETFD) == -1 {
            throw XCTSkip("this test process has no descriptor \(fd) to share")
        }
        let shell = try Spawn.run(
            executable: "/bin/sh", argv: ["/bin/sh", "-c", "exec 3<&0 4>&1 5>&2"],
            environment: ProcessInfo.processInfo.environment)
        XCTAssertEqual(shell.wait(), ProcessExit(status: 0), "the child has descriptors 0, 1 and 2")
    }
}
