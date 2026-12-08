import Foundation
import AgentCore
import Config
import Logging
import Secrets
import SSHProcess

extension KeychainCleanup {

    /// `sshdrive remove`'s keychain step (docs/design/cli.md): deletes what `plan` allows
    /// of `named`, the items the removed locations named, against every location
    /// `config.json` still holds; records each kept item on the location that can use it;
    /// and answers what it deleted and what it kept. An item the keychain does not hold is
    /// neither.
    static func run(
        named: Set<String>, manager: DomainManager
    ) async -> (removed: [String], kept: [Plan.Kept]) {
        let store = manager.secrets.store
        var candidates = Set(named.filter { SecretKey(account: $0) != nil })
        // A store that cannot list its items leaves every name in question; one that can
        // says which of them there is anything to delete.
        if let held = try? Set(store.accounts()) { candidates.formIntersection(held) }
        guard !candidates.isEmpty else { return ([], []) }

        let remaining: [Location]
        do {
            remaining = try await manager.configuration().locations
        } catch {
            Log.agent.error(
                "remove kept \(candidates.count, privacy: .public) keychain item(s): config.json could not be read: \(error, privacy: .public)"
            )
            return ([], candidates.sorted().map {
                Plan.Kept(item: $0, reason: "config.json could not be read")
            })
        }

        // `ssh -G` runs in the environment every master is spawned with, which is taken
        // only once a location has to be resolved.
        var resolver: Resolver?
        let plan = await plan(named: candidates, remaining: remaining) { location in
            if resolver == nil {
                let environment = await AgentSSHEnvironment.shared.environment()
                resolver = Resolver { target in
                    try SSHConfigResolver.resolve(target: target, environment: environment)
                }
            }
            return resolver!.reach(of: location)
        }

        if !plan.records.isEmpty {
            let records = plan.records
            do {
                try await manager.mutateConfiguration { file in
                    for index in file.locations.indices {
                        guard let added = records[file.locations[index].id] else { continue }
                        file.locations[index].secrets =
                            Array(Set(file.locations[index].secrets).union(added)).sorted()
                    }
                }
            } catch {
                Log.agent.error(
                    "could not record kept keychain items on the locations that use them: \(error, privacy: .public)"
                )
            }
        }
        for kept in plan.kept {
            Log.agent.notice(
                "remove kept keychain item \(kept.item, privacy: .public): \(kept.reason, privacy: .public)"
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
}
