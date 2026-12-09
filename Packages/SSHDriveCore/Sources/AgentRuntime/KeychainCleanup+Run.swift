import Foundation
import AgentCore
import Config
import Logging
import Secrets
import SSHProcess

extension KeychainCleanup {

    /// The keychain step of `sshdrive remove`, of a `set` that runs the collect connection,
    /// whether its change is saved or not, and of an `add` that fails after its collect
    /// connection (docs/design/cli.md): deletes what `plan` allows of `named` against every
    /// location `config.json` holds; records each kept item on the location that can use
    /// it, in its `secrets`, or on the one that might, in its `secretsInQuestion`; and
    /// answers what it deleted and what it kept. An item the keychain does not hold is
    /// neither. `command` names the command in the log.
    ///
    /// `releasing` is the location that stops naming `named`: the one a `set` has just
    /// checked with the collect connection. It is asked about them first, with the
    /// settings it has now, and the write that records what it keeps takes the rest out of
    /// both its lists. It names all of them until that write: a failure before it leaves
    /// no item that no location names, and a write that fails deletes nothing.
    ///
    /// `without` is a location left out of the locations asked: one whose `auth` could
    /// not save what it stored, and so cannot record an item it keeps. An item only it
    /// can use is deleted rather than left named by no location.
    ///
    /// `resolver` is the command's own, so a location the command has resolved already is
    /// not resolved again.
    static func run(
        named: Set<String>, releasing: String? = nil, without: String? = nil,
        command: String, resolver: CommandResolver = CommandResolver(),
        manager: DomainManager
    ) async -> (removed: [String], kept: [Plan.Kept]) {
        let store = manager.secrets.store
        let items = Set(named.filter { SecretKey(account: $0) != nil })
        var candidates = items
        // A store that cannot list its items leaves every name in question; one that can
        // says which of them there is anything to delete.
        if let held = try? Set(store.accounts()) { candidates.formIntersection(held) }
        guard !candidates.isEmpty || releasing != nil else { return ([], []) }

        let locations: [Location]
        do {
            locations = try await manager.configuration().locations
        } catch {
            Log.agent.error(
                "\(command, privacy: .public) kept \(candidates.count, privacy: .public) keychain item(s): config.json could not be read: \(error, privacy: .public)"
            )
            return ([], candidates.sorted().map {
                Plan.Kept(item: $0, reason: "config.json could not be read")
            })
        }
        var remaining = locations.filter { $0.id != without }
        if let releasing, let index = remaining.firstIndex(where: { $0.id == releasing }) {
            var released = remaining.remove(at: index)
            released.secrets.removeAll { items.contains($0) }
            released.secretsInQuestion.removeAll { items.contains($0) }
            remaining.insert(released, at: 0)
        }

        let plan = await plan(named: candidates, remaining: remaining) { location in
            await resolver.reach(of: location)
        }

        if !plan.records.isEmpty || !plan.recordsInQuestion.isEmpty || releasing != nil {
            let records = plan.records
            let recordsInQuestion = plan.recordsInQuestion
            do {
                try await manager.mutateConfiguration { file in
                    for index in file.locations.indices {
                        let id = file.locations[index].id
                        guard id == releasing || records[id] != nil || recordsInQuestion[id] != nil
                        else { continue }
                        var secrets = Set(file.locations[index].secrets)
                        var inQuestion = Set(file.locations[index].secretsInQuestion)
                        if id == releasing {
                            secrets.subtract(items)
                            inQuestion.subtract(items)
                        }
                        secrets.formUnion(records[id] ?? [])
                        inQuestion.formUnion(recordsInQuestion[id] ?? [])
                        file.locations[index].secrets = secrets.sorted()
                        file.locations[index].secretsInQuestion =
                            inQuestion.subtracting(secrets).sorted()
                    }
                }
            } catch {
                Log.agent.error(
                    "\(command, privacy: .public) could not record kept keychain items on the locations that use them: \(error, privacy: .public)"
                )
                if releasing != nil {
                    return ([], candidates.sorted().map {
                        Plan.Kept(item: $0, reason: "config.json could not be written")
                    })
                }
            }
        }
        for kept in plan.kept {
            Log.agent.notice(
                "\(command, privacy: .public) kept keychain item \(kept.item, privacy: .public): \(kept.reason, privacy: .public)"
            )
        }

        var removed: [String] = []
        for account in plan.deletions {
            guard let key = SecretKey(account: account) else { continue }
            do {
                try store.removeSecret(for: key)
                removed.append(account)
            } catch {
                Log.agent.error(
                    "could not remove keychain item \(account, privacy: .public): \(error, privacy: .public)"
                )
            }
        }
        return (removed, plan.kept)
    }

    /// `ssh -G` for one command, run in the environment every master is spawned with,
    /// which is taken only once a location has to be resolved. `remove` hands the same one
    /// to its helper check and to its keychain step, so each location is resolved once.
    final class CommandResolver {
        private var resolver: Resolver?

        func reach(of location: Location) async -> Reach {
            await shared().reach(of: location)
        }

        func destination(of location: Location) async -> SSHDestination? {
            await shared().destination(of: location)
        }

        private func shared() async -> Resolver {
            if let resolver { return resolver }
            let environment = await AgentSSHEnvironment.shared.environment()
            let made = Resolver { target in
                try SSHConfigResolver.resolve(target: target, environment: environment)
            }
            resolver = made
            return made
        }
    }
}
