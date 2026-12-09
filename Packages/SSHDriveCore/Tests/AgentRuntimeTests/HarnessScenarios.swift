import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Testing

/// What `AgentHarness` itself promises the scenarios.
extension AgentScenarios {

    @Suite struct HarnessScenarios {

        /// A container `removeContainers()` has removed stays removed. The locator is
        /// process-wide and stays the last harness's until the next one is made, so a task
        /// a finished test left parked can still look the container up. It finds none,
        /// and what it would have created there fails instead: here, a runtime started
        /// after the test is over.
        @Test func aRemovedContainerStaysRemoved() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            #expect(
                FileManager.default.fileExists(
                    atPath: harness.container.appendingPathComponent("config.json").path))

            AgentHarness.removeContainers()
            #expect(GroupContainer.url == nil)
            await #expect(throws: GroupContainer.ContainerError.self) {
                _ = try await harness.manager.runtime(for: location)
            }
            #expect(
                !FileManager.default.fileExists(atPath: harness.container.path),
                "the container is not created again")
        }
    }
}
