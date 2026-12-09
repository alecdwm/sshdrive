import Foundation
import Config
import Secrets

/// When `sshdrive remove` may take the helper off the server (docs/design/cli.md).
///
/// On its last connection a location removes the helper binary and its directory from the
/// server when no other location of this Mac logs in to the same `user@hostname:port`;
/// another Mac's helper running from there keeps its inode and re-uploads on its next
/// connection.
///
/// So the question is not "is this the last location" but "is this the last location *on
/// this account and host*": two locations on one NAS share one `~/.cache/sshdrive`, and
/// removing one of them must not stop the other watching. The account is the one `ssh -G`
/// resolves, which keychain items are keyed on too, so an alias and the hostname it stands
/// for, or a user typed and the same user from `~/.ssh/config`, are one account here as
/// everywhere in the app. A location whose resolution cannot be read might share the
/// directory, so it keeps the helper there.
public enum HelperCleanup {

    public enum Decision: Equatable, Sendable {
        /// No other location logs in to the same account on the same server.
        case remove
        /// The helper stays, for the reason given.
        case keep(String)
    }

    /// Decides for `location` against `others`, the locations that stay. `destination` is
    /// what `ssh -G` resolves for a location, nil when that cannot be read. It is asked
    /// about `location` first and then about each other location until one decides, and
    /// not at all when no other location reaches a server.
    public static func decide(
        _ location: Location, others: [Location],
        destination: (Location) async -> SSHDestination?
    ) async -> Decision {
        // A location on the fake backend has no server to leave a helper on.
        let others = others.filter { $0.backend == .sftp }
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
