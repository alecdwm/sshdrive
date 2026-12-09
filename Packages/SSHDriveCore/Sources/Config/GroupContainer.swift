import Foundation
import Logging

/// The app-group container, the one place all four processes share
/// (docs/design/components.md):
///
///     config.json                  schema version, the install's macId, locations
///     domains/<location-id>/index.sqlite
///     domains/<location-id>/index.sqlite.bak
///     domains/<location-id>/pins.json
///     domains/<location-id>/capabilities.json
///
/// These paths sit at the root of the group container, and are deliberately *not*
/// moved somewhere "outside" the extension's
/// `NSExtensionFileProviderDocumentGroup`. There is nowhere to move them to: the document
/// group is the app group identifier, so its path is this container, and fileproviderd's
/// own replica lives in a subdirectory of it (`File Provider Storage`, which is what
/// `fileproviderctl dump` reports as the extension storage URL). Everything we write is
/// already a sibling of that directory, and any other subdirectory would still be inside
/// the same coordinated container. The index belongs here for a second reason: the
/// read-only WAL reader in the sandboxed extension is possible *because* the index sits
/// in the group container, which the extension may write `-shm` into
/// (docs/design/extension.md).
///
/// A write in this container can block on file coordination for minutes - a `config.json`
/// write took three (measured 2026-09-04) - and no choice of subdirectory avoids it. So
/// the blocking I/O runs off the agent's actors (`Apps/Agent/ConfigAccess.swift`) and
/// every File Provider call is bounded (`Apps/Agent/Deadline.swift`).
///
/// A container is a value, and the agent carries the one it was made with
/// (`AgentEnvironment.container`) to everything it does. A scenario's agent therefore works
/// in that scenario's container and nowhere else, a task it left parked included.
public struct GroupContainer: Sendable {
    public static let identifier = "RWGDZAYBM8.org.shirls.sshdrive"

    public enum ContainerError: Error, LocalizedError {
        case unavailable

        public var errorDescription: String? {
            "The app group container \(GroupContainer.identifier) is not available. "
                + "The app is probably unsigned or missing its application-groups entitlement."
        }
    }

    /// How this container is found. On macOS the agent's and the extension's are the app
    /// group entitlement's own answer and nothing else; a scenario's is a directory of its
    /// own (`Sources/Config/GroupContainerLocating.swift`).
    private let locator: any GroupContainerLocating

    public init(locator: any GroupContainerLocating) {
        self.locator = locator
    }

    /// A directory standing in for the container, created now and never again
    /// (`FixedGroupContainerLocator`).
    public init(directory: URL) {
        self.init(locator: FixedGroupContainerLocator(directory))
    }

    /// No container: every path in it throws `ContainerError.unavailable`, which is what a
    /// process without the app-group entitlement gets.
    public static let unavailable = GroupContainer(locator: FixedGroupContainerLocator(nil))

    /// The container URL, or nil when there is none.
    public var url: URL? {
        locator.containerURL(forGroupIdentifier: Self.identifier)
    }

    public func requireURL() throws -> URL {
        guard let url else { throw ContainerError.unavailable }
        return url
    }

    public func configURL() throws -> URL {
        try requireURL().appendingPathComponent("config.json")
    }

    public func domainsURL() throws -> URL {
        try requireURL().appendingPathComponent("domains", isDirectory: true)
    }

    public func domainURL(locationID: String) throws -> URL {
        try domainsURL().appendingPathComponent(locationID, isDirectory: true)
    }

    public func indexURL(locationID: String) throws -> URL {
        try domainURL(locationID: locationID).appendingPathComponent("index.sqlite")
    }

    public func indexBackupURL(locationID: String) throws -> URL {
        try domainURL(locationID: locationID).appendingPathComponent("index.sqlite.bak")
    }

    public func pinsURL(locationID: String) throws -> URL {
        try domainURL(locationID: locationID).appendingPathComponent("pins.json")
    }

    /// What the File Provider extension last knew about its own read-only index reader
    /// (docs/design/extension.md). The one file the extension writes here, and the only
    /// evidence `sshdrive doctor` has about a process it cannot ask.
    public func readerStateURL(locationID: String) throws -> URL {
        try domainURL(locationID: locationID).appendingPathComponent("reader-state.json")
    }

    public func capabilitiesURL(locationID: String) throws -> URL {
        try domainURL(locationID: locationID).appendingPathComponent("capabilities.json")
    }

    /// Creates the per-domain directory. Only the agent calls this; the extension never
    /// writes anything in the container.
    ///
    /// `domains/` and `domains/<id>/` are created one level at a time, and the container
    /// never is: it is its locator's to create, and creating it here would bring back a
    /// container a test has removed for a task that looked it up a moment before.
    @discardableResult
    public func createDomainDirectory(locationID: String) throws -> URL {
        let url = try domainURL(locationID: locationID)
        for directory in [url.deletingLastPathComponent(), url] {
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false)
            } catch {
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(
                    atPath: directory.path, isDirectory: &isDirectory)
                guard exists, isDirectory.boolValue else { throw error }
            }
        }
        return url
    }

    // MARK: The process-wide container

    /// How the process-wide container is found. On macOS this is the app-group
    /// entitlement's own answer and nothing else; off Darwin it is
    /// `SSHDRIVE_GROUP_CONTAINER`, so the package's tests can point it at a temp directory
    /// (`Sources/Config/GroupContainerLocating.swift`).
    #if canImport(Darwin)
        public static let defaultLocator: any GroupContainerLocating = SystemGroupContainerLocator()
    #else
        public static let defaultLocator: any GroupContainerLocating =
            EnvironmentGroupContainerLocator()
    #endif

    nonisolated(unsafe) private static var currentLocator: any GroupContainerLocating =
        defaultLocator

    public static var locator: any GroupContainerLocating {
        get { currentLocator }
        set { currentLocator = newValue }
    }

    /// Restores `defaultLocator`. For tests; nothing in the product replaces the locator.
    public static func resetLocator() { currentLocator = defaultLocator }

    /// The process-wide container, for the File Provider extension. The agent carries its
    /// own in `AgentEnvironment` and never looks here.
    public static var current: GroupContainer { GroupContainer(locator: currentLocator) }

    public static var url: URL? { current.url }

    public static func requireURL() throws -> URL { try current.requireURL() }

    public static func configURL() throws -> URL { try current.configURL() }

    public static func domainsURL() throws -> URL { try current.domainsURL() }

    public static func domainURL(locationID: String) throws -> URL {
        try current.domainURL(locationID: locationID)
    }

    public static func indexURL(locationID: String) throws -> URL {
        try current.indexURL(locationID: locationID)
    }

    public static func indexBackupURL(locationID: String) throws -> URL {
        try current.indexBackupURL(locationID: locationID)
    }

    public static func pinsURL(locationID: String) throws -> URL {
        try current.pinsURL(locationID: locationID)
    }

    public static func readerStateURL(locationID: String) throws -> URL {
        try current.readerStateURL(locationID: locationID)
    }

    public static func capabilitiesURL(locationID: String) throws -> URL {
        try current.capabilitiesURL(locationID: locationID)
    }

    @discardableResult
    public static func createDomainDirectory(locationID: String) throws -> URL {
        try current.createDomainDirectory(locationID: locationID)
    }
}
