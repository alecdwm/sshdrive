import Foundation
import Logging

/// `config.json` in the app-group container (docs/design/components.md). Written only
/// by the agent; the CLI reaches it through XPC and the extension never opens it at all.
public struct ConfigFile: Codable, Equatable, Sendable {
    /// Bumped whenever the on-disk shape changes.
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// This install's identity, used to name our own upload temp files and conflict
    /// copies (docs/design/writes.md). Eight lowercase hex characters.
    public var macID: String
    public var locations: [Location]

    public init(schemaVersion: Int = ConfigFile.currentSchemaVersion, macID: String, locations: [Location] = []) {
        self.schemaVersion = schemaVersion
        self.macID = macID
        self.locations = locations
    }

    public static func newMacID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }
}

public enum ConfigStoreError: Error, LocalizedError {
    case schemaTooNew(found: Int, understood: Int)
    case unknownLocation(String)
    case ambiguousLocation(String, [String])
    /// The file is there and could not be read or decoded. Nothing is changed until it can.
    case unreadable(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .schemaTooNew(found, understood):
            return "config.json is at schema version \(found); this build understands \(understood)."
        case let .unknownLocation(name):
            return "No location matches \"\(name)\"."
        case let .ambiguousLocation(name, matches):
            return "\"\(name)\" matches \(matches.joined(separator: ", "))."
        case let .unreadable(path, reason):
            return "Cannot read \(path): \(reason) Every location is left as it is until it can be read."
        }
    }
}

/// Reads and writes `config.json`. Not thread-safe by itself: the agent owns one
/// instance and serialises access on its own queue.
///
/// Nothing here creates a directory. `config.json` sits at the root of the container, and
/// the container is its locator's to create (`GroupContainerLocating`): a save that
/// created it would bring back a container a test has removed whenever a task the test
/// left parked still holds the store.
public final class ConfigStore {
    /// Where the file is, asked again on every read and write.
    private let location: () throws -> URL
    /// Puts the encoded file at the URL. `atomicWrite` everywhere but in a scenario,
    /// which hands in one that can fail the way a full disk does.
    private let write: (Data, URL) throws -> Void
    private var cached: ConfigFile?

    public init(
        url: URL, write: @escaping (Data, URL) throws -> Void = ConfigStore.atomicWrite(_:to:)
    ) {
        self.location = { url }
        self.write = write
    }

    /// `config.json` in `container`. The container is asked on every read and write, so a
    /// store that outlives its container fails, rather than answer what it read before or
    /// write where the container used to be.
    public init(
        container: GroupContainer,
        write: @escaping (Data, URL) throws -> Void = ConfigStore.atomicWrite(_:to:)
    ) throws {
        _ = try container.configURL()
        self.location = { try container.configURL() }
        self.write = write
    }

    /// Writes atomically, so a crash mid-write never leaves a half-parsed config.
    public static func atomicWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    /// Loads the file, creating a fresh one on first run.
    ///
    /// `location` is asked before the cache answers, so a store whose container has gone
    /// fails here as a save does, rather than answer what it read before the container
    /// went. A task a finished test left parked then finds nothing.
    public func load() throws -> ConfigFile {
        let url = try location()
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: url.path) else {
            let fresh = ConfigFile(macID: ConfigFile.newMacID())
            try save(fresh)
            return fresh
        }
        let file: ConfigFile
        do {
            file = try JSONDecoder().decode(ConfigFile.self, from: try Data(contentsOf: url))
        } catch {
            throw ConfigStoreError.unreadable(path: url.path, reason: error.localizedDescription)
        }
        guard file.schemaVersion <= ConfigFile.currentSchemaVersion else {
            throw ConfigStoreError.schemaTooNew(
                found: file.schemaVersion, understood: ConfigFile.currentSchemaVersion)
        }
        cached = file
        return file
    }

    /// Writes the file and, only once that has worked, caches it: a save that fails
    /// leaves `load()` answering what is on disk.
    public func save(_ file: ConfigFile) throws {
        let url = try location()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        try write(data, url)
        cached = file
    }

    @discardableResult
    public func mutate(_ body: (inout ConfigFile) throws -> Void) throws -> ConfigFile {
        var file = try load()
        try body(&file)
        try save(file)
        return file
    }

    /// Resolves a `<name>` the way the CLI does: display name, then host, then id prefix.
    ///
    /// The display name comes first because it is what `list` prints: a location added
    /// as `nas` must win over a nicknamed location that happens to share the host `nas`,
    /// whatever their order in `config.json`. Each stage that matches more than one
    /// location is an error naming them, never a pick by file order.
    public func location(named name: String) throws -> Location {
        let locations = try load().locations
        let stages: [(Location) -> Bool] = [
            { $0.displayName == name },
            { $0.host == name },
            { $0.id.lowercased().hasPrefix(name.lowercased()) },
        ]
        for stage in stages {
            let matched = locations.filter(stage)
            switch matched.count {
            case 0: continue
            case 1: return matched[0]
            default:
                throw ConfigStoreError.ambiguousLocation(name, matched.map(\.displayName))
            }
        }
        throw ConfigStoreError.unknownLocation(name)
    }

    /// Drops the in-memory copy. The agent calls this after an external edit.
    public func invalidate() {
        cached = nil
    }
}
