import Foundation
import ProviderCore

/// When the agent tells the system that a `.cannotSynchronize` failure may have gone
/// (docs/design/change-detection.md).
///
/// The system never retries an operation that failed `.cannotSynchronize` on its own: an
/// upload the server refused, or a pinned directory's eager listing of a subdirectory the
/// account could not read, stays failed until macOS is updated, the app is installed again,
/// the same build included, or the provider calls
/// `signalErrorResolved(.cannotSynchronize)`, which retries every such operation in the
/// domain once, at once (measured on macOS 27.2, 2026-12-08 and 2026-12-09). The agent
/// cannot see why an operation failed or whether the cause has gone: it sees what the
/// pending set lists and what changed on the server. So while the set lists an item that
/// may be waiting on such a failure, the signal goes out
///
/// - after a reconnect, which includes the first connection of an agent that has just
///   started;
/// - at the end of a cycle that applied a remote change to the item or to the directory
///   it sits in, the helper's events since the last cycle included, a change to what a
///   directory holds counting as a change to the directory: a `chmod u+w` on the
///   directory a refused upload was for, a refused subdirectory whose listing goes
///   through again;
/// - after a download the set lists has lost its row, once per download, at the end of a
///   cycle or after a helper event that deleted something: the system keeps a directory
///   deleted through the working set in the mount until the listing pending beneath it
///   has finished;
/// - and otherwise at the end of the first cycle 30 minutes after the last signal, on the
///   clock that counts sleep.
///
/// A signal retries every waiting operation once, and one whose cause is still there
/// fails again. One change-driven signal a cycle at most keeps that to one retry a
/// minute while the user works and one every ten minutes otherwise.
public struct CannotSynchronizeRetry: Sendable {
    /// The timer, on the clock that counts sleep.
    public static let interval: Double = 30 * 60

    /// What a decision is asked at.
    public enum Trigger: Sendable, Equatable {
        /// The end of a cycle: every rule but the reconnect's.
        case cycleEnded
        /// A helper event deleted something: the lost-row rule alone, because at tier 2
        /// the next cycle can be ten minutes away and the deleted directory stays in the
        /// mount until then.
        case helperDeletion
        /// The connection came up.
        case reconnected
    }

    /// Why a signal goes out.
    public enum Reason: Sendable, Equatable, CustomStringConvertible {
        case reconnected
        case remoteChange(items: Int)
        case downloadsLostTheirRows(Int)
        case interval

        public var description: String {
            switch self {
            case .reconnected: return "the connection came up"
            case .remoteChange(let items):
                return "a remote change to \(items) waiting item(s) or the directory each sits in"
            case .downloadsLostTheirRows(let count):
                return "\(count) pending download(s) lost their rows"
            case .interval: return "30 minutes passed"
            }
        }
    }

    /// One signal to send, and what to record once it has gone.
    public struct Decision: Sendable, Equatable {
        public var reasons: [Reason]
        /// The rowless downloads this signal is the one retry for.
        public var downloads: Set<String>
    }

    /// When the timer fires next. Nil while nothing waits; set when a waiting item is
    /// first seen and after every signal.
    public private(set) var due: Double?
    /// The rowless downloads already signalled for: one signal per download, not one a
    /// cycle while the system still lists it.
    private var retriedDownloads: Set<String> = []
    /// What the helper's events changed since the last decision, by identifier.
    private var changes: Set<String> = []

    public init() {}

    /// Records the rows a batch of helper events changed or deleted, for the end of the
    /// next cycle.
    public mutating func noteChanges(_ identifiers: Set<String>) {
        changes.formUnion(identifiers)
    }

    /// Whether to signal now.
    ///
    /// `pending` is the system's pending set; `rowlessDownloads` the downloads in it that
    /// have no row; `changed` what this cycle changed or deleted, by identifier. Nil is no
    /// signal; a decision is recorded with `signalled(_:now:)` once the signal has gone.
    public mutating func decide(
        _ trigger: Trigger, pending: [PendingItem], rowlessDownloads: Set<String>,
        changed: Set<String> = [], now: Double
    ) -> Decision? {
        retriedDownloads.formIntersection(rowlessDownloads)
        let lostRows = rowlessDownloads.subtracting(retriedDownloads)
        let waiting = pending.filter(\.mayAwaitCannotSynchronizeRetry)
        var reasons: [Reason] = []
        if !lostRows.isEmpty { reasons.append(.downloadsLostTheirRows(lostRows.count)) }
        switch trigger {
        case .helperDeletion:
            break
        case .reconnected:
            if !waiting.isEmpty { reasons.append(.reconnected) }
        case .cycleEnded:
            let touched = changes.union(changed)
            changes.removeAll()
            let affected = waiting.filter {
                touched.contains($0.identifier)
                    || $0.parentIdentifier.map { touched.contains($0) } == true
            }
            if !affected.isEmpty { reasons.append(.remoteChange(items: affected.count)) }
            if !waiting.isEmpty, let due, now >= due { reasons.append(.interval) }
        }
        if waiting.isEmpty, lostRows.isEmpty {
            due = nil
            return nil
        }
        guard !reasons.isEmpty else {
            if due == nil { due = now + Self.interval }
            return nil
        }
        return Decision(reasons: reasons, downloads: lostRows)
    }

    /// The signal went out: every waiting operation has had its retry.
    public mutating func signalled(_ decision: Decision, now: Double) {
        retriedDownloads.formUnion(decision.downloads)
        changes.removeAll()
        due = now + Self.interval
    }

    /// The signal could not be sent. The next cycle tries again.
    public mutating func signalFailed(now: Double) {
        due = now
    }
}

extension PendingItem {
    /// Whether the item may be waiting on a `.cannotSynchronize` failure: its upload or
    /// its download failed with one, or it is a download that reports no error at all,
    /// which is how a failed eager listing shows (measured on macOS 27.2, 2026-12-08). A
    /// download that is only still running counts as well; the signal retries nothing but
    /// failed operations.
    public var mayAwaitCannotSynchronizeRetry: Bool {
        if uploadingError?.isCannotSynchronize == true
            || downloadingError?.isCannotSynchronize == true
        {
            return true
        }
        return isDownloading == true && isUploading != true && downloadingError == nil
    }
}

extension PendingItem.Failure {
    /// `NSFileProviderErrorDomain` `-2005`, which is what the extension answers for
    /// everything the agent cannot do (`ProviderFailure.init(agentError:)`).
    public var isCannotSynchronize: Bool {
        domain == ProviderFailure.cannotSynchronize.appleErrorDomain
            && code == ProviderFailure.cannotSynchronize.appleErrorCode
    }
}
