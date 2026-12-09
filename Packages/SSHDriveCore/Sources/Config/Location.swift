import Foundation

/// How long a fetched file may sit in the local replica before the eviction loop may
/// take it (docs/design/eviction.md).
public enum CacheTTL: String, Codable, CaseIterable, Sendable {
    case fifteenMinutes = "15m"
    case oneHour = "1h"
    case twelveHours = "12h"
    case oneDay = "1d"
    case oneWeek = "1w"
    case oneMonth = "1mo"
    case never = "never"

    public var seconds: TimeInterval? {
        switch self {
        case .fifteenMinutes: return 900
        case .oneHour: return 3600
        case .twelveHours: return 43200
        case .oneDay: return 86400
        case .oneWeek: return 604800
        case .oneMonth: return 2_592_000
        case .never: return nil
        }
    }
}

/// Whether server mode bits become Finder capabilities
/// (docs/design/names-and-attributes.md).
public enum PermissionsMode: String, Codable, CaseIterable, Sendable {
    case mode
    case none
}

/// Change-detection tier selection (docs/design/change-detection.md).
public enum WatchMode: String, Codable, CaseIterable, Sendable {
    case auto
    case poll
    case sweep
    case helper
}

/// Whether an lstat preflight runs before every create and rename
/// (docs/design/writes.md).
public enum CreateCheck: String, Codable, CaseIterable, Sendable {
    case auto
    case lstat
}

/// Which backend a location runs on. The field is stored so a fake location survives an
/// agent restart and so `status` can never mistake one for a real mount.
public enum LocationBackend: String, Codable, Sendable {
    case sftp
    case fake
}

/// One location (docs/design/locations.md). The id doubles as the File Provider domain
/// identifier. No secret is ever stored here: `secrets` only names the keychain items
/// that exist.
public struct Location: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var nickname: String?
    /// Exactly what the user typed: an ssh_config alias or a hostname.
    public var host: String
    public var user: String?
    public var port: Int?
    public var identityFile: String?
    public var sshOptions: [String]
    /// Default is the SFTP realpath of "." (the account's home).
    public var remotePath: String?
    /// Keychain item keys: "password:<user>@<hostname>:<port>", "passphrase:<keypath>".
    public var secrets: [String]
    /// Keychain items kept for this location because it might use them and `ssh -G` could
    /// not show whether it does: it failed, a `ProxyCommand` runs an `ssh` of its own, or
    /// an identity file's `%` tokens or `${…}` variables could expand to the item's path
    /// (docs/design/cli.md). Spelled as `secrets` is, and named by this location as
    /// `secrets` is when an item is deleted.
    public var secretsInQuestion: [String]
    /// Set by `add` when only the key agent could authenticate (docs/design/secrets.md).
    public var agentDependent: Bool
    public var cacheTTL: CacheTTL
    public var permissions: PermissionsMode
    public var watchMode: WatchMode
    public var helper: Bool
    /// Set by `set <name> helper off`, and cleared once the agent has removed the helper
    /// from the server, or found that another location of this Mac still runs it, over
    /// one of the location's connections: at once when it is connected, and otherwise on
    /// its next connection (docs/design/cli.md). `set <name> helper on` clears it.
    public var helperRemovalOwed: Bool
    public var createCheck: CreateCheck
    /// Whether a File Provider domain currently exists for it.
    public var mounted: Bool
    public var backend: LocationBackend

    public init(
        id: String = UUID().uuidString,
        nickname: String? = nil,
        host: String,
        user: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil,
        sshOptions: [String] = [],
        remotePath: String? = nil,
        secrets: [String] = [],
        secretsInQuestion: [String] = [],
        agentDependent: Bool = false,
        cacheTTL: CacheTTL = .oneHour,
        permissions: PermissionsMode = .mode,
        watchMode: WatchMode = .auto,
        helper: Bool = true,
        helperRemovalOwed: Bool = false,
        createCheck: CreateCheck = .auto,
        mounted: Bool = false,
        backend: LocationBackend = .sftp
    ) {
        self.id = id
        self.nickname = nickname
        self.host = host
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.sshOptions = sshOptions
        self.remotePath = remotePath
        self.secrets = secrets
        self.secretsInQuestion = secretsInQuestion
        self.agentDependent = agentDependent
        self.cacheTTL = cacheTTL
        self.permissions = permissions
        self.watchMode = watchMode
        self.helper = helper
        self.helperRemovalOwed = helperRemovalOwed
        self.createCheck = createCheck
        self.mounted = mounted
        self.backend = backend
    }

    /// nickname ?? host, bare. The system prepends the app name to the mount directory
    /// and to the sidebar label itself, so nothing here spells "SSH Drive - "
    /// (docs/design/locations.md).
    public var displayName: String { nickname ?? host }

    // Defaults for fields added after a config was first written.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname)
        host = try c.decode(String.self, forKey: .host)
        user = try c.decodeIfPresent(String.self, forKey: .user)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile)
        sshOptions = try c.decodeIfPresent([String].self, forKey: .sshOptions) ?? []
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath)
        secrets = try c.decodeIfPresent([String].self, forKey: .secrets) ?? []
        secretsInQuestion =
            try c.decodeIfPresent([String].self, forKey: .secretsInQuestion) ?? []
        agentDependent = try c.decodeIfPresent(Bool.self, forKey: .agentDependent) ?? false
        cacheTTL = try c.decodeIfPresent(CacheTTL.self, forKey: .cacheTTL) ?? .oneHour
        permissions = try c.decodeIfPresent(PermissionsMode.self, forKey: .permissions) ?? .mode
        watchMode = try c.decodeIfPresent(WatchMode.self, forKey: .watchMode) ?? .auto
        helper = try c.decodeIfPresent(Bool.self, forKey: .helper) ?? true
        helperRemovalOwed = try c.decodeIfPresent(Bool.self, forKey: .helperRemovalOwed) ?? false
        createCheck = try c.decodeIfPresent(CreateCheck.self, forKey: .createCheck) ?? .auto
        mounted = try c.decodeIfPresent(Bool.self, forKey: .mounted) ?? false
        backend = try c.decodeIfPresent(LocationBackend.self, forKey: .backend) ?? .sftp
    }
}
