import Foundation
import Config
import Secrets
import SSHProcess

/// Which keychain items are deleted when a location stops naming them (docs/design/cli.md):
/// on `remove`, on a `set` that moves a location to another account, key or route, whether
/// its change is saved or not, and on an `add` that fails after its collect connection.
///
/// Items are keyed on what `ssh -G` resolves, never on a location (docs/design/secrets.md),
/// so one item answers every location that resolves to the same account or offers the same
/// key file. A location's `secrets` names only what its own collect connection used and
/// what `auth` or an earlier `remove` recorded for it, so a location can be answered from
/// an item it does not name: one that authenticated by key or through its key agent when
/// it was added, or one that had no runtime, or was connected, when another location's
/// `auth` stored the item. So an item a removed location named is deleted only when no
/// remaining location names it **and** none can be answered from it, read off `ssh -G` of
/// the location and of each hop it reaches its server through. When that cannot be read
/// for a remaining location, every item still in question is kept, since that location
/// might use any of them. A kept item no remaining location names is recorded on the one
/// that can use it, in its `secrets`, or on the one that might, in its `secretsInQuestion`,
/// so it goes with the last of them; an item in either list counts as named. The items a
/// location named before a `set` are decided the same way, with that location, under its
/// new settings, among the remaining ones, and so are the items the collect connection of
/// an `add` that failed used, or of a `set` whose change could not be saved, against the
/// locations as they were before it.
public enum KeychainCleanup {

    /// What one remaining location can be answered from.
    public enum Reach: Equatable, Sendable {
        case known(ReachableSecrets)
        /// It cannot be read, so the location might use any item: `ssh -G` failed, or an
        /// `ssh` it starts is not one whose command line the agent builds.
        case unknown(String)
    }

    /// What becomes of the items in question.
    public struct Plan: Equatable, Sendable {
        /// Usable by no remaining location, in order.
        public var deletions: [String] = []
        /// The items that stay, each with the sentence `-v` prints for it.
        public var kept: [Kept] = []
        /// By location id, the kept items a remaining location can be answered from and
        /// does not name: the ones its resolution spells out. They go into its `secrets`,
        /// so each item is deleted with the last location that uses it instead of
        /// outliving it.
        public var records: [String: [String]] = [:]
        /// By location id, the kept items a remaining location might be answered from and
        /// does not name: a passphrase an identity file's tokens could expand to the path
        /// of, and, when its resolution cannot be read, every item still in question. They
        /// go into its `secretsInQuestion`, so each is deleted with the last location that
        /// might use it.
        public var recordsInQuestion: [String: [String]] = [:]

        public struct Kept: Equatable, Sendable {
            public var item: String
            public var reason: String

            public init(item: String, reason: String) {
                self.item = item
                self.reason = reason
            }
        }

        public init(
            deletions: [String] = [], kept: [Kept] = [], records: [String: [String]] = [:],
            recordsInQuestion: [String: [String]] = [:]
        ) {
            self.deletions = deletions
            self.kept = kept
            self.records = records
            self.recordsInQuestion = recordsInQuestion
        }
    }

    /// Decides every item in `named` against `remaining`, the locations `config.json`
    /// still holds. A location keeps what either of its lists names; `reach` is asked
    /// about a location only while some item is still undecided, so the keychain step of a
    /// `remove` whose items another location names, or that leaves no location behind,
    /// resolves nothing.
    /// An account that does not parse as an item is left alone.
    public static func plan(
        named: Set<String>, remaining: [Location],
        reach: (Location) async -> Reach
    ) async -> Plan {
        var undecided = Set(named.filter { SecretKey(account: $0) != nil })
        var kept: [String: String] = [:]
        for account in undecided {
            if let owner = remaining.first(where: { $0.secrets.contains(account) }) {
                kept[account] = "\(owner.displayName) names it"
            } else if let owner = remaining.first(where: {
                $0.secretsInQuestion.contains(account)
            }) {
                kept[account] = "\(owner.displayName) might use it"
            }
        }
        undecided.subtract(kept.keys)

        var records: [String: [String]] = [:]
        var recordsInQuestion: [String: [String]] = [:]
        for location in remaining where !undecided.isEmpty {
            switch await reach(location) {
            case .unknown(let why):
                for account in undecided.sorted() {
                    kept[account] = why
                    recordsInQuestion[location.id, default: []].append(account)
                }
                undecided.removeAll()
            case .known(let reachable):
                for account in undecided.sorted() {
                    guard let key = SecretKey(account: account), reachable.includes(key) else {
                        continue
                    }
                    undecided.remove(account)
                    if reachable.keys.contains(key) {
                        kept[account] = "\(location.displayName) can use it"
                        records[location.id, default: []].append(account)
                    } else {
                        kept[account] = "\(location.displayName) might use it"
                        recordsInQuestion[location.id, default: []].append(account)
                    }
                }
            }
        }
        return Plan(
            deletions: undecided.sorted(),
            kept: kept.keys.sorted().map { Plan.Kept(item: $0, reason: kept[$0]!) },
            records: records, recordsInQuestion: recordsInQuestion)
    }

    // MARK: what a location reaches

    /// `ssh -G` of a location and of every hop it reaches its server through, which are
    /// the resolutions the askpass broker keys their prompts on. One lives for one command,
    /// and resolves each command line once: a hop several locations share, two locations
    /// with the same settings, and a location `remove` asks about for its helper and again
    /// for the keychain. `resolve` is `ssh -G` of one target.
    public final class Resolver {
        /// How many `ProxyJump` levels a hop's own host block may add before the chain
        /// counts as unreadable: a chain that names itself would never end.
        public static let maximumDepth = 8

        private let resolve: (SSHTarget) throws -> SSHConfigResolution
        private var hops: [String: Result<SSHConfigResolution, any Error>] = [:]
        private var locations: [[String]: Result<SSHConfigResolution, any Error>] = [:]

        public init(resolve: @escaping (SSHTarget) throws -> SSHConfigResolution) {
            self.resolve = resolve
        }

        public func reach(of location: Location) -> Reach {
            // A location on the fake backend runs no `ssh` and asks nothing.
            guard location.backend == .sftp else { return .known(ReachableSecrets()) }
            guard case .success(let resolved) = resolution(of: location) else {
                return .unknown(
                    "ssh -G failed for \(location.displayName), so what it uses is not known")
            }
            return reach(of: resolved, name: location.displayName, depth: 0)
        }

        /// The account a location's own `ssh` logs in to, as `ssh -G` resolves it: nil
        /// when that cannot be read, and for a location on the fake backend, which logs in
        /// nowhere.
        public func destination(of location: Location) -> SSHDestination? {
            guard location.backend == .sftp,
                case .success(let resolved) = resolution(of: location)
            else { return nil }
            return SSHResolution(resolved)?.destination
        }

        /// Keyed on the arguments `ssh -G` runs with, which are all its answer depends on
        /// within one command.
        private func resolution(of location: Location) -> Result<SSHConfigResolution, any Error> {
            let target = SSHProcess.target(for: location)
            let key = SSHCommandBuilder.resolve(target: target, ignoringConfigFiles: false).arguments
            if let known = locations[key] { return known }
            let result = Result { try resolve(target) }
            locations[key] = result
            return result
        }

        /// What an `ssh` with this resolution can be answered from, with every hop it goes
        /// through: for a location, the chain the agent rebuilds from its `proxyjump`
        /// (docs/design/ssh.md). The first hop of a chain is reached directly, so its own
        /// host block's `ProxyJump` or `ProxyCommand` applies and `ssh` builds that one
        /// itself; every later hop is reached through the one before it, which cancels
        /// its own. `ssh -J` builds a chain the same way.
        private func reach(of resolved: SSHConfigResolution, name: String, depth: Int) -> Reach {
            guard let resolution = SSHResolution(resolved) else {
                return .unknown("ssh -G for \(name) printed no user, hostname or port")
            }
            // A hand-written `ProxyCommand` that runs `ssh` starts one whose prompts reach
            // the askpass with an argv nothing here can know.
            if ProxyChainBuilder.isHandWrittenSSHProxyCommand(resolved.proxyCommand) {
                return .unknown("the ProxyCommand of \(name) runs an ssh of its own")
            }
            var reachable = ReachableSecrets(resolution)
            let chain: [JumpHop]
            do {
                chain = try resolved.jumpChain()
            } catch {
                return .unknown("the ProxyJump of \(name) cannot be read")
            }
            guard chain.isEmpty || depth < Self.maximumDepth else {
                return .unknown("the ProxyJump chain of \(name) does not end")
            }
            for (index, hop) in chain.enumerated() {
                let spec = hop.spec
                guard case .success(let hopResolved) = lookUp(hop) else {
                    return .unknown("ssh -G failed for the hop \(spec) of \(name)")
                }
                if index == 0 {
                    switch reach(of: hopResolved, name: spec, depth: depth + 1) {
                    case .unknown(let why): return .unknown(why)
                    case .known(let more): reachable.formUnion(more)
                    }
                } else {
                    guard let hopResolution = SSHResolution(hopResolved) else {
                        return .unknown("ssh -G for \(spec) printed no user, hostname or port")
                    }
                    reachable.formUnion(ReachableSecrets(hopResolution))
                }
            }
            return .known(reachable)
        }

        /// `ssh -G` of a hop as its command line names it: the chain entry's user and port
        /// and nothing of the destination's (`ProxyChainBuilder.hopArguments`).
        private func lookUp(_ hop: JumpHop) -> Result<SSHConfigResolution, any Error> {
            let spec = hop.spec
            if let known = hops[spec] { return known }
            let result = Result {
                try resolve(SSHTarget(host: hop.host, user: hop.user, port: hop.port))
            }
            hops[spec] = result
            return result
        }
    }
}

extension SSHResolution {
    /// The values the askpass broker keys a prompt on, from `ssh -G` output the agent has
    /// already parsed: the three lines `SSHGResolver` requires, and each identity file with
    /// `~` expanded as that resolver expands it.
    init?(_ resolved: SSHConfigResolution) {
        guard let user = resolved.user, let hostname = resolved.hostname,
            let port = resolved.port
        else { return nil }
        self.init(
            destination: SSHDestination(user: user, hostname: hostname, port: port),
            identityFiles: resolved.identityFiles.map(SSHGResolver.expandTilde))
    }
}
