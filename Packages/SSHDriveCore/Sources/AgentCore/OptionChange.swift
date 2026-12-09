import Foundation
import SSHProcess

/// What a `set` changes in what `ssh -G` resolves for a location (docs/design/cli.md): for
/// an edit of its `-o` list, whether `sshdrive set <name> option add|remove` checks the
/// connection before it saves; for that and for a `set` of the host, user, port or
/// identity, whether the domain is re-created (`movesServer`).
///
/// An option can break the login as surely as `set host|user|port|identity` can, and not
/// only through the account, the key and the route: `PreferredAuthentications`,
/// `PubkeyAuthentication`, `CertificateFile`, `HostKeyAlias` or `KexAlgorithms` decide
/// whether the server lets the location in at all. So the location is resolved with the
/// list as it was and as it will be, and every keyword whose resolved value differs counts
/// as a change and runs the collect connection those keys run, except two kinds:
///
/// - the fixed override set (`SSHCommandBuilder.Overrides.fixed`), and `identityagent`
///   for a location that runs `IdentityAgent=none`: the agent writes these on every
///   command line that authenticates, ahead of the location's options, so the location's
///   value never reaches `ssh`;
/// - `safe`, a short list of keywords that cannot change where or how the location logs
///   in.
///
/// A keyword in neither, one nobody has classified included, counts. An edit that changes
/// nothing else is saved without connecting.
public enum OptionChange: Equatable, Sendable {
    /// `ssh -G` resolves the same values with the edit as without it, apart from keywords
    /// that cannot change the login.
    case unchanged
    /// The keywords whose resolved values the edit changes: those of `keywords` first, in
    /// that order, then the rest in alphabetical order.
    case moved([String])
    /// `ssh -G` failed with the list as it was or as it will be, so what the edit changes
    /// is not known, and it is checked as if it changed everything.
    case unreadable

    /// The account (`user`, `hostname`, `port`), the keys (`identityfile`) and the route
    /// (`proxyjump`, `proxycommand`), as `ssh -G` prints them, which a reason names first.
    public static let keywords = [
        "user", "hostname", "port", "identityfile", "proxyjump", "proxycommand",
    ]

    /// The keywords that say which server and account the location reaches: all of
    /// `keywords` but the keys.
    public static let serverKeywords = ["user", "hostname", "port", "proxyjump", "proxycommand"]

    /// Keywords, as `ssh -G` prints them, whose value cannot change where or how the
    /// location logs in, each with the reason. `serveraliveinterval` and
    /// `serveralivecountmax` are not here because the fixed override set has them.
    public static let safe: [String: String] = [
        "compression":
            "compresses the transport once the keys are agreed, and both settings offer the "
            + "server no compression, so the negotiation cannot fail over it",
        "ipqos": "sets the type-of-service bits on the connection's packets",
        "sendenv":
            "passes variables to a session, which opens after the login, and a server drops "
            + "any it does not accept",
        "setenv":
            "sets variables in a session, which opens after the login, and a server drops "
            + "any it does not accept",
        "tcpkeepalive": "sends TCP keepalives on a connection that is already up",
    ]

    /// The keywords whose value the location never gives `ssh`, lowercased as `ssh -G`
    /// prints them. `identityAgentNone` is whether the location's command lines carry
    /// `IdentityAgent=none`, which they do unless it is `agentDependent`.
    public static func overridden(identityAgentNone: Bool) -> Set<String> {
        var keywords = Set(SSHCommandBuilder.Overrides.fixed.map { $0.lowercased() })
        if identityAgentNone { keywords.insert("identityagent") }
        return keywords
    }

    /// Compares two resolutions of one location: `before` with the `-o` list as it is,
    /// `after` with the edit made, nil where `ssh -G` failed. `identityAgentNone` is
    /// whether the location runs `IdentityAgent=none` (`overridden`).
    public init(
        before: SSHConfigResolution?, after: SSHConfigResolution?, identityAgentNone: Bool
    ) {
        guard let before, let after else {
            self = .unreadable
            return
        }
        let ignored = Self.overridden(identityAgentNone: identityAgentNone)
            .union(Self.safe.keys)
        let differing = Set(before.values.keys).union(after.values.keys).filter {
            !ignored.contains($0) && before.values[$0] != after.values[$0]
        }
        let moved = Self.keywords.filter(differing.contains)
            + differing.subtracting(Self.keywords).sorted()
        self = moved.isEmpty ? .unchanged : .moved(moved)
    }

    /// Whether the edit runs the collect connection before it is saved.
    public var requiresCollectConnection: Bool { self != .unchanged }

    /// Whether the location may reach another server or account after the change, so the
    /// paths in its domain may name other files and the domain is re-created: one of
    /// `serverKeywords` moved, or `ssh -G` failed and the change cannot be told apart from
    /// one that did. A change to the keys or to how the login goes reaches the same files,
    /// and the domain is kept.
    public var movesServer: Bool {
        switch self {
        case .unchanged: return false
        case .moved(let moved): return moved.contains(where: Self.serverKeywords.contains)
        case .unreadable: return true
        }
    }

    /// Why the connection is checked, as `set -v` narrates it before connecting: nil for
    /// an edit that changes nothing.
    public var reason: String? {
        switch self {
        case .unchanged:
            return nil
        case .moved(let keywords):
            var named = keywords.joined(separator: ", ")
            if keywords.count > 1, let last = keywords.last {
                named = keywords.dropLast().joined(separator: ", ") + " and " + last
            }
            return "ssh -G resolves \(named) differently with it"
        case .unreadable:
            return "ssh -G failed with it or without it"
        }
    }
}
