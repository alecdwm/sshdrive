import Foundation
import SSHProcess

/// What an edit of a location's `-o` list does to the account, the key and the route
/// `ssh -G` resolves for it, which decides whether `sshdrive set <name> option add|remove`
/// checks the connection before it saves (docs/design/cli.md).
///
/// An option can move what the stored secrets are keyed on or which key is offered as
/// surely as `set host|user|port|identity` can: `HostName=`, `IdentityFile=`, `ProxyJump=`,
/// and `User=` or `Port=` where the location sets neither itself. So the location is
/// resolved with the list as it was and as it will be, and an edit that moves any of
/// these keywords runs the collect connection those keys run. An edit that moves none of
/// them is saved without connecting.
public enum OptionChange: Equatable, Sendable {
    /// `ssh -G` resolves the same account, keys and route with the edit as without it.
    case unchanged
    /// The keywords whose resolved values the edit moves, in the order of `keywords`.
    case moved([String])
    /// `ssh -G` failed with the list as it was or as it will be, so what the edit moves is
    /// not known, and it is checked as if it moved everything.
    case unreadable

    /// The account (`user`, `hostname`, `port`), the keys (`identityfile`) and the route
    /// (`proxyjump`, `proxycommand`), as `ssh -G` prints them.
    public static let keywords = [
        "user", "hostname", "port", "identityfile", "proxyjump", "proxycommand",
    ]

    /// Compares two resolutions of one location: `before` with the `-o` list as it is,
    /// `after` with the edit made, nil where `ssh -G` failed.
    public init(before: SSHConfigResolution?, after: SSHConfigResolution?) {
        guard let before, let after else {
            self = .unreadable
            return
        }
        let moved = Self.keywords.filter { before.values[$0] != after.values[$0] }
        self = moved.isEmpty ? .unchanged : .moved(moved)
    }

    /// Whether the edit runs the collect connection before it is saved.
    public var requiresCollectConnection: Bool { self != .unchanged }

    /// Why the connection is checked, as `set -v` narrates it before connecting: nil for
    /// an edit that moves nothing.
    public var reason: String? {
        switch self {
        case .unchanged:
            return nil
        case .moved(let keywords):
            var named = keywords.joined(separator: ", ")
            if keywords.count > 1, let last = keywords.last {
                named = keywords.dropLast().joined(separator: ", ") + " and " + last
            }
            return "ssh -G resolves a different \(named) with it"
        case .unreadable:
            return "ssh -G failed with it or without it"
        }
    }
}
