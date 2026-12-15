import Foundation

/// `sshdrive debug reader <name> --not-ready <seconds>`: while this is in the future the
/// agent answers `indexReady` no, so the extension's readiness race can be reproduced on
/// purpose rather than waited for (docs/design/extension.md).
///
/// Process-lifetime only, and a decision rather than an adapter: the XPC method in
/// `Apps/Agent` asks it and does nothing else with the answer. It is what
/// `testAFreshInstanceWithANotReadyReaderAsksTheAgent` drives on the extension side.
public final class ForcedNotReady: @unchecked Sendable {
    public static let shared = ForcedNotReady()

    private let lock = NSLock()
    /// On the clock that counts sleep, which no step of the wall clock moves.
    private var until: [String: Double] = [:]

    public init() {}

    public func set(domainIdentifier: String, seconds: TimeInterval) {
        lock.lock()
        until[domainIdentifier] = BootClocks.continuous() + seconds
        lock.unlock()
    }

    public func isActive(_ domainIdentifier: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let deadline = until[domainIdentifier] else { return false }
        return deadline > BootClocks.continuous()
    }
}
