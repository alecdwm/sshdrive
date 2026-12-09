import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Foundation
import Index
import SFTP
import Testing

/// Suite L on the agent's side: the canonical-root check every connection makes before it
/// is used (docs/design/security.md, `RootCheck`).
extension AgentScenarios {

    @Suite struct RootCheckScenarios {

        /// The root the location's index records, read through a writer of its own.
        static func recordedRoot(_ harness: AgentHarness, _ locationID: String) throws -> String? {
            try harness.indexWriter(locationID: locationID).meta(IndexSchema.MetaKey.remoteRoot)
        }

        /// **L9** - a root swapped for a link to a directory elsewhere stops the location
        /// at its next connection and disconnects the domain, and nothing is read from the
        /// directory the link leads to.
        ///
        /// SFTP `realpath` resolves every link along the path, so the channel the
        /// connection opens is rooted in the other directory, and every listing would
        /// list it as the location. The agent compares the root the connection resolved
        /// with the one the location's first connection recorded and shuts the connection
        /// down unused. Every attempt would resolve the same root, so nothing retries it on
        /// its own; once the root is back, the user's reconnect (`auth`, `debug breaker
        /// --connect`) connects again.
        @Test func l9ARootSwappedForALinkStopsTheLocation() async {
            await ResilienceScenarios.scenario { harness in
                let id = harness.location.id
                let root = harness.host.root
                #expect(
                    try Self.recordedRoot(harness.base, id) == root,
                    "L9: the first connection records the root")

                // The connection goes, and while it is down the root is swapped on the
                // server: `mv data data.real && ln -s /srv/other data`.
                harness.host.severConnections()
                harness.host.sftp.putDirectory("/srv")
                harness.host.sftp.putDirectory("/srv/other")
                harness.host.sftp.put("/srv/other/passwd", contents: Data("root:x:0:0\n".utf8))
                harness.host.rename(root, to: root + ".real")
                harness.host.sftp.putSymlink(root, target: "/srv/other")

                let stopped = try await harness.run(
                    until: { harness.replica.isDisconnected(locationID: id) }, within: 180)
                #expect(stopped, "L9: the domain was not disconnected")
                let sentence = RootCheck.sentence(
                    recorded: root, resolved: "/srv/other", locationName: "nas", remotePath: root)
                #expect(harness.replica.shownReason(locationID: id) == sentence)
                let report = await harness.gateReport()
                #expect(report["state"] as? String == "stopped: rootChanged")
                #expect(report["lastFailure"] as? String == sentence, "L9: status gives the same sentence")

                // Nothing was listed or read under the directory the link leads to.
                let read = harness.host.sftp.requests.filter {
                    ($0.hasPrefix("opendir ") || $0.hasPrefix("open ")) && $0.contains("/srv/other")
                }
                #expect(read.isEmpty, "L9: \(read)")
                #expect(await harness.indexRow("passwd") == nil)

                // Nothing retries it on its own.
                let attempts = harness.host.attempts.count
                try await harness.run(for: 40 * 60)
                #expect(harness.host.attempts.count == attempts, "L9: a moved root was retried")
                #expect(harness.replica.isDisconnected(locationID: id))

                // The root is put back, and the user reconnects.
                harness.host.sftp.remove(root)
                harness.host.rename(root + ".real", to: root)
                let gate = try #require(await harness.manager.gate(locationID: id))
                await gate.clearStopAndConnect()
                let back = try await harness.run(
                    until: {
                        let connected = await harness.gateReport()["connected"] as? Bool ?? false
                        return connected && !harness.replica.isDisconnected(locationID: id)
                    },
                    within: 120)
                #expect(back, "L9: the restored root did not connect")
                #expect(try Self.recordedRoot(harness.base, id) == root)
                let runtime = try await harness.currentRuntime()
                let names = try await runtime.enumerateItems(
                    container: IndexWriter.rootIdentifier, pageToken: nil
                ).items.map(\.filename)
                #expect(names.contains("README.txt"))
            }
        }

        /// **L10** - a location with no root recorded records it at its first connection,
        /// and `set remote-path` with the path the location already has takes a root that
        /// has moved.
        ///
        /// An index from before 0.1.19 holds no root, exactly as a new one does, so the
        /// first connection records the root as it resolves then. Once the root has moved,
        /// the path the location already has counts as a change: the domain is re-created
        /// with a new index, whose first connection records the root as it now resolves.
        /// With the root where it was, the same command changes nothing. A `set` that
        /// points the location at another server keeps the index and forgets its root.
        @Test func l10TheFirstConnectionRecordsTheRootAndSetTakesAMovedOne() async throws {
            let harness = try AgentHarness()
            let resolved = ResolvedRoot("/srv/data")
            harness.launcher.transportFactory = { _ in FakeTransport(root: resolved.value) }
            let location = try await harness.addLocation(nickname: "nas", remotePath: "/srv/data")
            #expect(try Self.recordedRoot(harness, location.id) == nil)

            try await DisconnectScenarios.start(harness.manager)
            await harness.quiesceConnects()
            #expect(
                try Self.recordedRoot(harness, location.id) == "/srv/data",
                "L10: the first connection records the root")
            #expect(!harness.replica.isDisconnected(locationID: location.id))

            let unchanged = try await harness.control(
                "set", ["name": "nas", "key": "remote-path", "value": "/srv/data"])
            #expect(unchanged["changed"] as? Bool == false, "L10: an unmoved root takes nothing")

            // The root moves, and the next connection stops.
            resolved.value = "/srv/other"
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            await gate.drop(reason: "L10")
            _ = try await harness.control("debug.breaker", ["name": "nas", "connect": "true"])
            await harness.settle { harness.replica.isDisconnected(locationID: location.id) }
            await harness.quiesceConnects()
            #expect(
                harness.replica.shownReason(locationID: location.id)
                    == RootCheck.sentence(
                        recorded: "/srv/data", resolved: "/srv/other", locationName: "nas",
                        remotePath: "/srv/data"))
            #expect(await gate.rootHasMoved)

            let taken = try await harness.control(
                "set", ["name": "nas", "key": "remote-path", "value": "/srv/data"])
            #expect(taken["changed"] as? Bool == true, "L10: the moved root was not taken")
            await harness.quiesceConnects()
            await harness.settle { !harness.replica.isDisconnected(locationID: location.id) }
            #expect(try Self.recordedRoot(harness, location.id) == "/srv/other")
            #expect(await harness.manager.gate(locationID: location.id)?.isConnected == true)
            #expect(!harness.replica.isDisconnected(locationID: location.id))

            // A `set` that moves the server forgets the root, and the next runtime's first
            // connection records it there.
            await harness.manager.dropRuntime(locationID: location.id)
            await harness.manager.forgetRecordedRoot(locationID: location.id)
            #expect(try Self.recordedRoot(harness, location.id) == "")
            resolved.value = "/srv/elsewhere"
            _ = try await harness.manager.runtime(for: location)
            await harness.quiesceConnects()
            #expect(try Self.recordedRoot(harness, location.id) == "/srv/elsewhere")
            #expect(await harness.manager.gate(locationID: location.id)?.isConnected == true)
            await harness.manager.shutdownAll()
        }
    }
}

/// What the next connection's root resolves to, which an L10 step changes.
private final class ResolvedRoot: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String

    init(_ path: String) { self.path = path }

    var value: String {
        get { lock.withLock { path } }
        set { lock.withLock { path = newValue } }
    }
}
