import Foundation
import Config
import Secrets

/// When `sshdrive remove`, and `set <name> helper off`, may take the helper off the server
/// (docs/design/cli.md).
///
/// On its last connection a location removes the helper binary and its directory from the
/// server when no other location of this Mac that runs the helper logs in to the same
/// `user@hostname:port`; another Mac's helper running from there keeps its inode and
/// re-uploads on its next connection.
///
/// So the question is not "is this the last location" but "is this the last location *on
/// this account and host*": two locations on one NAS share one `~/.cache/sshdrive`, and
/// removing one of them must not stop the other watching. The account is the one `ssh -G`
/// resolves, which keychain items are keyed on too, so an alias and the hostname it stands
/// for, or a user typed and the same user from `~/.ssh/config`, are one account here as
/// everywhere in the app. A location whose resolution cannot be read might share the
/// directory, so it keeps the helper there.
///
/// A location that never starts the helper does not keep it: one with `helper off`, and
/// one whose `watchMode` is `poll` or `sweep`, which never reaches tier 2. Changed back, it
/// deploys the helper again, as any connection does that finds no verified copy.
public enum HelperCleanup {

    public enum Decision: Equatable, Sendable {
        /// No other location logs in to the same account on the same server.
        case remove
        /// The helper stays, for the reason given.
        case keep(String)
    }

    /// Whether `location` starts the helper at all: it reaches a server, the helper is
    /// allowed, and its `watchMode` reaches tier 2.
    public static func runsHelper(_ location: Location) -> Bool {
        guard location.backend == .sftp, location.helper else { return false }
        switch location.watchMode {
        case .auto, .helper: return true
        case .poll, .sweep: return false
        }
    }

    /// Decides for `location` against `others`, the locations that stay. `destination` is
    /// what `ssh -G` resolves for a location, nil when that cannot be read. It is asked
    /// about `location` first and then about each other location that runs the helper
    /// until one decides, and not at all when no other location runs it.
    public static func decide(
        _ location: Location, others: [Location],
        destination: (Location) async -> SSHDestination?
    ) async -> Decision {
        let others = others.filter(runsHelper)
        guard location.backend == .sftp, !others.isEmpty else { return .remove }
        guard let own = await destination(location) else {
            return .keep("ssh -G failed for \(location.displayName), so its account is not known")
        }
        for other in others {
            guard let theirs = await destination(other) else {
                return .keep("ssh -G failed for \(other.displayName), which may log in to \(own)")
            }
            if theirs == own { return .keep("\(other.displayName) logs in to \(own) too") }
        }
        return .remove
    }
}
