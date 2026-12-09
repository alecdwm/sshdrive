import Foundation
import XCTest
@testable import SSHProcess

/// A child's stderr is read on a thread of its own, and an exit is classified on it as
/// soon as the exit is seen (docs/design/ssh.md). The exit can be seen first: the line
/// that decides the class is then in the pipe, and `text` has to read it from there.
final class StderrCollectorTests: XCTestCase {

    /// The thread is held back until the test is done, so everything `text` returns is
    /// what `text` read itself. A first-pass master's refusal read as nothing is a
    /// `transient` exit, and `add` stops with "The connection failed (transient)."
    /// instead of trying the key agent.
    func testTextHoldsWhatAnExitedChildWroteBeforeTheThreadHasRead() throws {
        let process = try Spawn.run(
            executable: "/bin/sh",
            argv: ["/bin/sh", "-c", "printf 'Permission denied (publickey,password).\\r\\n' >&2; exit 255"],
            environment: ProcessInfo.processInfo.environment,
            wantsStderr: true, stdinFromDevNull: true)
        let release = DispatchSemaphore(value: 0)
        let collector = StderrCollector(fd: process.stderrFD, beforeEachPoll: {
            release.wait()
            release.signal()
        })
        defer { release.signal() }

        XCTAssertEqual(process.wait(), ProcessExit(status: 255))
        let stderr = collector.text
        XCTAssertEqual(stderr, "Permission denied (publickey,password).\r\n")
        XCTAssertEqual(
            SSHExitClassifier.classify(role: .master, exitStatus: 255, stderr: stderr),
            .authenticationFailed)
    }

    /// `text` and the thread read the same pipe, each under the lock: what lands is the
    /// child's output in its own order, every byte once, however the two take turns.
    func testTextAndTheThreadTogetherKeepTheChildsOrder() throws {
        let process = try Spawn.run(
            executable: "/bin/sh",
            argv: ["/bin/sh", "-c", "i=0; while [ $i -lt 3000 ]; do echo \"line $i\" >&2; i=$((i + 1)); done"],
            environment: ProcessInfo.processInfo.environment,
            wantsStderr: true, stdinFromDevNull: true)
        let collector = StderrCollector(fd: process.stderrFD)
        while process.poll() == nil {
            _ = collector.text
            usleep(100)
        }

        XCTAssertEqual(process.wait(), ProcessExit(status: 0))
        let expected = (0 ..< 3000).map { "line \($0)\n" }.joined()
        XCTAssertEqual(collector.text, expected)
    }
}
