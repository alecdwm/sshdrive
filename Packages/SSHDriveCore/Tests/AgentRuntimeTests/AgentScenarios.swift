import AgentRuntimeTestSupport
import Testing

/// Every agent-side scenario, in one serialized tree.
///
/// Each harness's agent works in a group container of its own, but a few things it
/// installs are process-wide - `AgentRuntimeBootstrap.install`, the log backend a
/// scenario captures, `SSHProcess.sshBinaryPath` - so two harnesses cannot be up at the
/// same time. `.serialized` on the outer suite is recursive, so it covers the nested
/// suites as well.
///
/// `.removesHarnessContainers` is recursive too: every test in the tree ends by removing
/// the group container of each `AgentHarness` it made, pass or fail, released or not.
@Suite(.serialized, .removesHarnessContainers)
struct AgentScenarios {}

/// Runs `AgentHarness.removeContainers()` when each test it covers ends.
struct RemovesHarnessContainers: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        defer { AgentHarness.removeContainers() }
        try await function()
    }
}

extension Trait where Self == RemovesHarnessContainers {
    static var removesHarnessContainers: Self { Self() }
}
