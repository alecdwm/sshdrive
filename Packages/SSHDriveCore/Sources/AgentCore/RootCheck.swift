import Foundation

/// The canonical-root check every connection makes before anything uses it
/// (docs/design/security.md).
///
/// The root is what SFTP `realpath` makes of the location's `remotePath`, or of `.` for
/// the home directory. The first connection of an index records it in `meta.remote_root`:
/// the one `add` brings up, the first after `set remote-path`, which starts a new index,
/// and the first of a location added before the check existed. Every later connection
/// resolves the root again and compares. A root that resolves somewhere else - a
/// directory replaced by a link to another one, a home directory moved by the server's
/// administrator - stops the location (`SSHExitClassification.rootChanged`) rather than
/// serving whatever the path leads to now.
public enum RootCheck {

    public enum Verdict: Sendable, Equatable {
        /// Nothing is recorded: what the connection resolved is recorded now.
        case record
        /// The root resolves where it did.
        case matches
        /// The root resolves somewhere other than `recorded`.
        case moved(recorded: String)
    }

    /// An empty value counts as nothing recorded.
    public static func verdict(recorded: String?, resolved: String) -> Verdict {
        guard let recorded, !recorded.isEmpty else { return .record }
        return recorded == resolved ? .matches : .moved(recorded: recorded)
    }

    /// What a connection whose root moved fails with. Its description is the sentence
    /// `sshdrive status` gives and the domain is disconnected with (`DomainDisconnection`).
    public struct Moved: Error, LocalizedError, Sendable, Equatable {
        public let recorded: String
        public let resolved: String
        public let locationName: String
        /// The location's `remotePath`; nil for the home directory.
        public let remotePath: String?

        public init(recorded: String, resolved: String, locationName: String, remotePath: String?)
        {
            self.recorded = recorded
            self.resolved = resolved
            self.locationName = locationName
            self.remotePath = remotePath
        }

        public var errorDescription: String? {
            RootCheck.sentence(
                recorded: recorded, resolved: resolved, locationName: locationName,
                remotePath: remotePath)
        }
    }

    /// Starts with what happened, because Finder cuts the sentence at the width of the
    /// mount's window. The `set` names the location's own `remotePath` when it has one,
    /// which takes the root as it now resolves (docs/design/cli.md), and the resolved path
    /// for the home directory, which has none.
    public static func sentence(
        recorded: String, resolved: String, locationName: String, remotePath: String?
    ) -> String {
        let name = UnstoredSecretAdvice.argument(locationName)
        let path = UnstoredSecretAdvice.argument(remotePath ?? resolved)
        return "the location's root resolves to \(resolved) now, not to \(recorded) as it did; "
            + "restore it and run `sshdrive auth \(name)`, or run "
            + "`sshdrive set \(name) remote-path \(path)` to use \(resolved)"
    }
}
