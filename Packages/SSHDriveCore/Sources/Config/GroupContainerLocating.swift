import Foundation

/// How a process finds the app-group container (docs/design/components.md).
///
/// The app group's own is looked up in `Apps/` and nowhere else, by
/// `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`: the agent's locator
/// is in `Apps/Agent/SystemSeams.swift` and the extension's in
/// `Apps/FileProvider/FileProviderExtension.swift`. No module of this package makes that
/// call, so no test can reach the installed app's `config.json` or indexes: a test names a
/// directory of its own (`FixedGroupContainerLocator`). See `docs/design/testing.md`.
///
/// A locator is the one thing that creates the container: the agent's, through
/// `CreatingGroupContainerLocator`, and a test's when it is made. Nothing that writes in
/// the container creates it (`ConfigStore`, `GroupContainer.createDomainDirectory`), so a
/// container a test has removed stays removed.
public protocol GroupContainerLocating: Sendable {
    /// The container directory for `identifier`, or nil when this process has none.
    func containerURL(forGroupIdentifier identifier: String) -> URL?
}

/// The agent's locator: the directory another locator answers, created if it is missing.
///
/// The agent writes the first `config.json` on a new install, and nothing that writes in
/// the container creates it. A test never uses this: its container is created once, by
/// `FixedGroupContainerLocator`, and stays removed once it has gone.
public struct CreatingGroupContainerLocator: GroupContainerLocating {
    private let base: any GroupContainerLocating

    public init(_ base: any GroupContainerLocating) {
        self.base = base
    }

    public func containerURL(forGroupIdentifier identifier: String) -> URL? {
        guard let url = base.containerURL(forGroupIdentifier: identifier) else { return nil }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// A directory a test names as its container, or nil for none (`GroupContainer.unavailable`).
///
/// The directory is created when the locator is made, and never again. A test removes its
/// container when it ends, and a task the test left behind can still look the container
/// up afterwards: it then gets nil, the answer for a process with no container, and fails,
/// rather than create the container again and write into it.
public struct FixedGroupContainerLocator: GroupContainerLocating {
    private let url: URL?

    public init(_ url: URL?) {
        self.url = url
        if let url {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    public func containerURL(forGroupIdentifier identifier: String) -> URL? {
        guard let url else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return url
    }
}
