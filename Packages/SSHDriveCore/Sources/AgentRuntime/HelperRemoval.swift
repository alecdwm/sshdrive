import Foundation
import AgentCore
import Config
import Logging

/// `set <name> helper off` on the server (docs/design/cli.md,
/// docs/design/change-detection.md).
///
/// Turning the helper off owes the removal of the binary and its directory from the
/// location's server, and `set` saves that debt with `helper: false`
/// (`Location.helperRemovalOwed`). The removal follows `remove`'s rule (`HelperCleanup`)
/// and needs one of the location's connections: `set` makes it over the connection that
/// is up, and a location with none makes it on its next connection, which may come after
/// an agent restart. Once a connection has made it, whatever it decided, the debt is
/// cleared, so it is made once. A location that owes nothing reads nothing when it
/// connects.
extension DomainManager {

    /// What one attempt at the removal came to.
    public enum HelperRemoval: Equatable, Sendable {
        /// Made over the connection: the files removed, none when nothing of this build
        /// was there.
        case removed([String])
        /// The helper stays, for the reason given: another location of this Mac runs it
        /// from the same account, or an `ssh -G` failed.
        case kept(String)
        /// No connection to reach the server over. The removal is still owed.
        case notConnected
    }

    /// One attempt for `location`, whose helper is off: decided against every other
    /// location `config.json` holds, and made over the location's live connection.
    public nonisolated func removeHelper(of location: Location) async -> HelperRemoval {
        guard location.backend == .sftp else { return .removed([]) }
        guard let detector = await detector(locationID: location.id) else { return .notConnected }
        let decision: HelperCleanup.Decision
        if let all = try? await configuration().locations {
            let resolver = KeychainCleanup.CommandResolver()
            decision = await HelperCleanup.decide(
                location, others: all.filter { $0.id != location.id },
                destination: { await resolver.destination(of: $0) })
        } else {
            decision = .keep("config.json could not be read")
        }
        switch decision {
        case .remove:
            guard let taken = await detector.shutDownHelper(removeFromServer: true) else {
                return .notConnected
            }
            return .removed(taken)
        case .keep(let why):
            return .kept(why)
        }
    }

    /// The end of the reconnect sequence: a location whose runtime was started owing the
    /// removal makes it over the connection that has just come up, on a task of its own
    /// so that it delays nothing the sequence signals. Any other location stops at the
    /// runtime's own copy of its settings.
    func startOwedHelperRemoval(locationID: String, generation: Int) {
        guard startedRuntime(locationID: locationID)?.location.helperRemovalOwed == true else {
            return
        }
        Task { [weak self] in
            await self?.makeOwedHelperRemoval(locationID: locationID, generation: generation)
        }
    }

    /// `config.json` is the record, and not the runtime's copy of it: a removal this
    /// runtime has already made, or a `set` since, has cleared it there. The debt is
    /// cleared only when the removal was made over the connection it was started for and
    /// that connection is still up afterwards, so a connection that went in the middle
    /// leaves it to the next one.
    private nonisolated func makeOwedHelperRemoval(locationID: String, generation: Int) async {
        guard let location = try? await configuration().locations.first(where: { $0.id == locationID }),
            location.helperRemovalOwed, !location.helper
        else { return }
        let outcome = await removeHelper(of: location)
        guard outcome != .notConnected, await connectionIsCurrent(locationID, generation)
        else {
            Log.agent.notice(
                "\(locationID, privacy: .public): the connection went before it could make the helper removal set helper off owes; the next connection makes it"
            )
            return
        }
        switch outcome {
        case .removed(let files):
            Log.agent.notice(
                "\(locationID, privacy: .public): made the helper removal set helper off owed: \(files.count, privacy: .public) file(s) removed"
            )
        case .kept(let why):
            Log.agent.notice(
                "\(locationID, privacy: .public): made the helper removal set helper off owed, and the helper stays on the server: \(why, privacy: .public)"
            )
        case .notConnected:
            return
        }
        do {
            try await mutateConfiguration { file in
                guard let index = file.locations.firstIndex(where: { $0.id == locationID }),
                    !file.locations[index].helper
                else { return }
                file.locations[index].helperRemovalOwed = false
            }
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): could not record that the helper removal is made; the next connection makes it again: \(error, privacy: .public)"
            )
        }
    }

    private func connectionIsCurrent(_ locationID: String, _ generation: Int) async -> Bool {
        guard let gate = gate(locationID: locationID) else { return false }
        return ReconnectSequence.mayRun(
            generation: generation, current: await gate.connectionGeneration)
    }
}
