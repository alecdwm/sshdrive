import Foundation
import XPCProtocols

/// Every answer the extension may give the system, as a platform-free value
/// (docs/design/testing.md).
///
/// **Which error** is a rule, not an adapter detail. Answering `.serverUnreachable` from
/// the working set for any reader it cannot use is enough to take a mount's change stream
/// out for tens of minutes, because fileproviderd throttles a change enumeration that keeps
/// failing. Every rule about which error to return is a rule about `ProviderFailure`, and
/// each case carries the Apple domain and code the adapter must produce, so a drift is one
/// assert away in `MirroredProviderConstantsTests`.
public enum ProviderFailure: Error, Equatable, Hashable, Sendable {
    /// The one honest "there is nothing to say": the agent could not be reached at all.
    /// Never for a reader that is merely not ready: fileproviderd throttles a change
    /// enumeration that keeps failing, and the throttle stops server-side changes
    /// reaching Finder.
    case serverUnreachable
    /// A real answer about a real identifier. From `item(for:)` the system deletes the
    /// user's file, so it is never the answer to a reader that failed.
    case noSuchItem
    /// The remote state moved, a held deletion, a refusal we cannot express otherwise.
    case cannotSynchronize
    /// The anchor the system holds is older than the oldest row we still have; it re-asks
    /// from a fresh one.
    case syncAnchorExpired
    /// The name is taken. Retried for ever with no alert, so it is only ever the answer
    /// where the name is about to free itself.
    case filenameCollision
    case notAuthenticated
    case insufficientQuota
    /// `-2008`: refused for a pending upload and for a kept item alike, so the code says
    /// nothing about why.
    case nonEvictable
    /// A delete the agent will not perform - a non-empty directory the system did not ask
    /// to remove recursively (docs/design/writes.md).
    case deletionRejected
    case excludedFromSync
    /// `NSCocoaErrorDomain` / `NSFeatureUnsupportedError`. The trash contract
    /// (docs/design/names-and-attributes.md): answering `.noSuchItem` to
    /// `enumerator(for: .trashContainer)` makes the system delete, fail, re-materialize
    /// and ask again for ever, while this one makes it give up after two attempts and
    /// remove `.Trash`.
    case featureUnsupported

    /// The error domain the adapter must raise this in.
    public var appleErrorDomain: String {
        switch self {
        case .featureUnsupported: return "NSCocoaErrorDomain"
        default: return "NSFileProviderErrorDomain"
        }
    }

    /// The code the adapter must raise this with. `NSFileProviderError.Code`'s raw values
    /// and `NSFeatureUnsupportedError`; the macOS-only test asserts every one of these
    /// against the framework's own symbol, because a number that drifted here would be
    /// silent everywhere else.
    public var appleErrorCode: Int {
        switch self {
        case .notAuthenticated: return -1000
        case .filenameCollision: return -1001
        case .syncAnchorExpired: return -1002
        case .insufficientQuota: return -1003
        case .serverUnreachable: return -1004
        case .noSuchItem: return -1005
        case .deletionRejected: return -1006
        case .cannotSynchronize: return -2005
        case .nonEvictable: return -2008
        case .excludedFromSync: return -2010
        case .featureUnsupported: return 3328
        }
    }

    /// The agent's own error codes, mapped once. A connection failure is
    /// `.serverUnreachable`, so the system queues and retries rather than showing an error;
    /// everything the agent cannot do becomes `.cannotSynchronize`, which leaves the item
    /// in place.
    public init(agentError: SSHDriveAgentError) {
        switch agentError {
        case .serverUnreachable, .interfaceVersionMismatch, .unknownDomain:
            self = .serverUnreachable
        case .notAuthenticated: self = .notAuthenticated
        case .noSuchItem: self = .noSuchItem
        case .filenameCollision: self = .filenameCollision
        case .insufficientQuota: self = .insufficientQuota
        case .deletionRejected: self = .deletionRejected
        case .versionMismatch, .cannotSynchronize, .permissionDenied, .notImplemented:
            self = .cannotSynchronize
        }
    }

    /// The reverse trip: an error the agent raised in the system's own domain - the
    /// `.syncAnchorExpired` that comes back off the working-set fallback - is already the
    /// answer and must survive the crossing (docs/design/item-index.md). Anything
    /// unrecognised becomes `.cannotSynchronize`, which leaves the item in place.
    public init(appleErrorCode code: Int) {
        switch code {
        case -1000: self = .notAuthenticated
        case -1001: self = .filenameCollision
        case -1002: self = .syncAnchorExpired
        case -1003: self = .insufficientQuota
        case -1004: self = .serverUnreachable
        case -1005: self = .noSuchItem
        case -1006: self = .deletionRejected
        case -2008: self = .nonEvictable
        case -2010: self = .excludedFromSync
        default: self = .cannotSynchronize
        }
    }

    /// The message a refused trash operation carries.
    public static let trashUnsupportedMessage =
        "SSH Drive has no trash; items are deleted on the server."
}
