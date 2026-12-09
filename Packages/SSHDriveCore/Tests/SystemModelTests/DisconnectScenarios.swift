import XCTest
import ProviderCore
import SystemModel

/// **Suite F on the extension's side** (docs/design/testing.md): what an extension
/// instance does to its domain's connection. The agent's side is
/// `Tests/AgentRuntimeTests/DisconnectScenarios.swift`.
final class DisconnectScenarios: XCTestCase {

    /// **F22** - an extension instance reconnects only a disconnect it made itself.
    ///
    /// The agent disconnects a domain while its location is stopped on something only the
    /// user can end. An instance that was already running hears from the agent again at
    /// its next `indexReady`, and lifting the agent's disconnect then would hand the domain
    /// back for the agent to disconnect again at the next request that reaches it, with
    /// Finder's sentence flickering. The instance's own disconnect, from a call that
    /// failed, is the one it lifts when the agent answers again.
    func testF22_AnInstanceReconnectsOnlyItsOwnDisconnect() throws {
        let harness = try ScenarioHarness()
        // The index is not ready at first, so the running instance asks again.
        harness.agent.indexReadyAnswerForAsk = { $0 == 1 ? false : true }
        let domain = try harness.addDomain()
        let instance = try XCTUnwrap(domain.provider)

        // The agent disconnects the domain while the instance runs, and the instance then
        // hears from the agent.
        domain.disconnect(reason: "the server refused the password")
        harness.clock.advance(5)
        _ = try? instance.reader.item(identifier: .rootContainer)
        XCTAssertEqual(harness.agent.indexReadyAsks, 2, "the running instance asked again")
        XCTAssertTrue(domain.isDisconnected, "F22: the instance lifted the agent's disconnect")
        XCTAssertFalse(domain.calls.contains(.reconnect))

        // The agent lifts its own, and then a call of the instance's fails.
        domain.reconnect()
        instance.noteAgentUnreachable()
        XCTAssertEqual(domain.disconnectReason, ProviderService.agentMissingMessage)
        instance.noteAgentReachable()
        XCTAssertFalse(domain.isDisconnected, "F22: the instance left its own disconnect")
    }
}
