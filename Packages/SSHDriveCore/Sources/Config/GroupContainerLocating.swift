import Foundation

/// How a process finds the app-group container (docs/design/components.md).
///
/// On macOS this is `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`
/// and nothing else; the seam exists so the package compiles and tests off Darwin, where
/// there is no app group and no entitlement to check. See `docs/design/testing.md`.
///
/// A locator is the one thing that creates the container. Nothing that writes in the
/// container creates it (`ConfigStore`, `GroupContainer.createDomainDirectory`), so a
/// container a test has removed stays removed.
public protocol GroupContainerLocating: Sendable {
    /// The container directory for `identifier`, or nil when this process has none.
    func containerURL(forGroupIdentifier identifier: String) -> URL?
}

#if canImport(Darwin)
    /// The real thing: the app-group container the entitlement grants, from the one
    /// call that reads it. The directory is created if it is missing, because the agent
    /// writes its first `config.json` there and nothing else creates it.
    public struct SystemGroupContainerLocator: GroupContainerLocating {
        public init() {}

        public func containerURL(forGroupIdentifier identifier: String) -> URL? {
            let url = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: identifier)
            if let url {
                try? FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true)
            }
            return url
        }
    }
#endif

/// A container named by the environment, for the Linux suite: `SSHDRIVE_GROUP_CONTAINER`
/// is a directory a test points at a temp dir. Unset means "this process has no
/// container", which is the same answer an unentitled process gets on macOS.
///
/// The directory is created on first use, because that is what
/// `containerURL(forSecurityApplicationGroupIdentifier:)` does for an entitled process.
public struct EnvironmentGroupContainerLocator: GroupContainerLocating {
    public static let variableName = "SSHDRIVE_GROUP_CONTAINER"

    public init() {}

    public func containerURL(forGroupIdentifier identifier: String) -> URL? {
        guard let path = ProcessInfo.processInfo.environment[Self.variableName],
            !path.isEmpty
        else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// An explicit directory, for a test that would rather hand one over than set a variable.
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
