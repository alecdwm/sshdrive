import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Testing

/// What `AgentHarness` itself promises the scenarios.
extension AgentScenarios {

    @Suite struct HarnessScenarios {

        /// A container `removeContainers()` has removed stays removed. A task a finished
        /// test left parked can still look its container up. It finds none, and what it
        /// would have created there fails instead: here, a runtime started after the test
        /// is over.
        @Test func aRemovedContainerStaysRemoved() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            #expect(
                FileManager.default.fileExists(
                    atPath: harness.container.appendingPathComponent("config.json").path))

            AgentHarness.removeContainers()
            #expect(harness.environment.container.url == nil)
            await #expect(throws: GroupContainer.ContainerError.self) {
                _ = try await harness.manager.runtime(for: location)
            }
            #expect(
                !FileManager.default.fileExists(atPath: harness.container.path),
                "the container is not created again")
        }

        /// A task a finished test left parked never reaches the container of the harness
        /// made after it. The container is the agent's own (`AgentEnvironment.container`),
        /// so the next harness has nothing to lend it: the parked call finds its own
        /// container gone and fails, and the next test's container has nothing of it.
        @Test func aParkedTaskNeverReachesTheNextHarnessContainer() async throws {
            let finished = try AgentHarness()
            let parked = try await finished.addLocation(nickname: "nas", backend: .fake)
            AgentHarness.removeContainers()

            let next = try AgentHarness()
            _ = try await next.addLocation(nickname: "other", backend: .fake)
            let config = next.container.appendingPathComponent("config.json")
            let configBefore = try Data(contentsOf: config)

            await #expect(throws: GroupContainer.ContainerError.self) {
                _ = try await finished.manager.runtime(for: parked)
            }
            let domains = next.container.appendingPathComponent("domains")
            #expect(
                !FileManager.default.fileExists(
                    atPath: domains.appendingPathComponent(parked.id).path),
                "the parked runtime made its domain directory in the next harness's container")
            #expect(try Data(contentsOf: config) == configBefore)
            #expect(!FileManager.default.fileExists(atPath: finished.container.path))
        }

        /// A `config.json` save a finished test left parked does not bring its container
        /// back. The agent asks its container for the file on every save, and a container
        /// that has gone answers nothing, so the save fails and creates nothing.
        @Test func aParkedConfigSaveDoesNotBringItsContainerBack() async throws {
            let harness = try AgentHarness()
            _ = try await harness.addLocation(nickname: "nas", backend: .fake)
            AgentHarness.removeContainers()

            await #expect(throws: GroupContainer.ContainerError.self) {
                _ = try await harness.manager.mutateConfiguration { $0.locations.removeAll() }
            }
            #expect(
                !FileManager.default.fileExists(atPath: harness.container.path),
                "the save created the container again")
        }

        /// A `config.json` read a finished test left parked finds nothing. The agent asks
        /// its container for the file before its cache answers, so once the container has
        /// gone the read fails as a save does, rather than hand the task the locations of
        /// a test that is over.
        @Test func aParkedConfigReadFindsNothing() async throws {
            let harness = try AgentHarness()
            _ = try await harness.addLocation(nickname: "nas", backend: .fake)
            #expect(try await harness.manager.configuration().locations.count == 1)
            AgentHarness.removeContainers()

            await #expect(throws: GroupContainer.ContainerError.self) {
                _ = try await harness.manager.configuration()
            }
            await #expect(throws: GroupContainer.ContainerError.self) {
                _ = try await harness.manager.location(named: "nas")
            }
            #expect(
                !FileManager.default.fileExists(atPath: harness.container.path),
                "the read created the container again")
        }
    }
}
