// swift-tools-version:5.9
import PackageDescription

// SSHDriveCore: the modules shared by the agent, the extension, the CLI and askpass
// (docs/design/components.md). Kept as a local package so the Xcode targets and `swift test`
// build the same sources.
let package = Package(
    name: "SSHDriveCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Logging", targets: ["Logging"]),
        .library(name: "XPCProtocols", targets: ["XPCProtocols"]),
        .library(name: "XPCInterfaces", targets: ["XPCInterfaces"]),
        .library(name: "Config", targets: ["Config"]),
        .library(name: "Index", targets: ["Index"]),
        .library(name: "SFTP", targets: ["SFTP"]),
        .library(name: "Secrets", targets: ["Secrets"]),
        .library(name: "SSHProcess", targets: ["SSHProcess"]),
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "ProviderCore", targets: ["ProviderCore"]),
        .library(name: "AgentRuntime", targets: ["AgentRuntime"]),
        .library(name: "AgentRuntimeTestSupport", targets: ["AgentRuntimeTestSupport"]),
        .library(name: "SystemModel", targets: ["SystemModel"]),
        .library(name: "ServerModel", targets: ["ServerModel"]),
    ],
    targets: [
        // The logging facade every process shares: os.Logger on Darwin, and a stderr
        // logger with the same calls where there is no `os`.
        .target(name: "Logging"),

        // Paths, the SFTPTransport protocol, and the fake backend that is the test double.
        // The wire client sits on `SSHProcess`'s `ByteStream`: an SFTP channel is a mux
        // client's stdio, exactly like an exec channel, so there is one definition of
        // that pipe and not two (docs/design/ssh.md, docs/design/sftp.md).
        .target(name: "SFTP", dependencies: ["Logging", "SSHProcess"]),

        // The location model and the JSON store in the app-group container.
        .target(name: "Config", dependencies: ["Logging"]),

        // libsqlite3, for the platforms with no `SQLite3` module of their own. Darwin
        // has one in the SDK and keeps using it, so the macOS build is untouched.
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),

        // The per-domain SQLite index: writer (agent) and read-only WAL reader (extension).
        .target(
            name: "Index",
            dependencies: [
                "Logging", "Config", "XPCProtocols",
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        // The values every process shares: identifiers, item snapshots, the agent
        // error codes, the askpass environment and the trash constants. No Objective-C
        // and no Apple framework, so it compiles everywhere.
        .target(name: "XPCProtocols", dependencies: ["Logging"]),

        // The @objc NSXPC protocols and the configured NSXPCInterfaces. macOS only -
        // the file bodies are `#if canImport(Darwin)` - and linked only by the four app
        // targets (docs/design/testing.md). The peer code requirement
        // stays in XPCProtocols: it is a string, and the SecStaticCode check that applies
        // it lives in Apps/Agent.
        .target(name: "XPCInterfaces", dependencies: ["XPCProtocols", "Logging"]),

        // The keychain wrapper and the askpass token protocol (docs/design/secrets.md).
        .target(name: "Secrets", dependencies: ["Logging", "Config", "XPCProtocols"]),

        // ssh supervision: the -N ControlMaster, mux clients, the agent-built ProxyJump
        // chain, the login shell snapshot, sh -s scripts and exit classification
        // (docs/design/ssh.md, docs/design/security.md).
        .target(name: "SSHProcess", dependencies: ["Logging", "Config", "XPCProtocols"]),

        // What the agent decides, as types that are unit-testable without an app bundle
        // or a running agent. Most are pure and are handed the time they decide on: the
        // circuit breaker, the root set, the sweep's plan and parser, the tier ladder, the
        // mass-deletion guard, the poll schedule, the eviction plan, the pin policy, the
        // reconnect sequence, the wake watch, and how a row is built from what the server
        // reported. The rest suspend: the transfer scheduler, and those that work through
        // a transport or a channel they are handed, as the upload protocol, the sweep and
        // the server probe do.
        .target(name: "AgentCore", dependencies: ["Logging", "Config", "Index", "ProviderCore", "SFTP", "Secrets", "SSHProcess", "XPCProtocols"]),

        // Everything Apps/FileProvider decides (docs/design/testing.md):
        // the enumerators, the working-set change path, the reader store and its
        // readiness rule, item construction, the trash contract, the error selection and
        // the two Finder actions - behind ProviderFailure, EnumerationObserving,
        // ChangeObserving, AgentChannel, ReaderStoring, ProviderClock and
        // ProviderDomainSignalling, with neutral mirrors of Apple's identifiers,
        // capabilities, flags, fields, content policy and error codes. Apps/FileProvider
        // is the adapter above it and holds no decision.
        .target(name: "ProviderCore", dependencies: ["Logging", "Config", "Index", "XPCProtocols"]),

        // Everything Apps/Agent decides (docs/design/testing.md):
        // LocationRuntime and its extensions, the domain registry, change detection,
        // eviction, the reconnecting transport and its gate, the helper's deployment and
        // stream, the channel budget, the collect connection and the command handlers -
        // behind ReplicaControlling, SecretsStore, LoginItemControlling,
        // LaunchdControlling, PowerObserving, NetworkPathObserving, PresenceReporting,
        // ScreenLockObserving, PeerIdentifying, IndexReaderPeering, BundleInspecting,
        // KeychainDiagnosing, TransportLauncher, TerminalRelaying, AgentEndpoint and
        // AgentClock, all but TerminalRelaying carried in one AgentEnvironment. Apps/Agent
        // is the adapter above it and holds no decision.
        .target(
            name: "AgentRuntime",
            dependencies: [
                "Logging", "Config", "Index", "AgentCore", "ProviderCore", "SFTP", "Secrets",
                "SSHProcess", "XPCProtocols",
            ]),

        // In-memory implementations of the AgentRuntime seams, `AgentHarness`, which
        // builds an agent on them in a container of its own, and `VirtualAgentClock`, the
        // clock a scenario drives - so the agent's logic runs on Linux with no Mac, no
        // network and no keychain. `ServerModel` is for the resilience harness, whose
        // launcher connects the agent's real connect path to a `FakeRemoteHost`.
        .target(
            name: "AgentRuntimeTestSupport",
            dependencies: [
                "AgentRuntime", "AgentCore", "Config", "Index", "Logging", "ProviderCore",
                "SFTP", "SSHProcess", "Secrets", "XPCProtocols", "ServerModel",
            ]),

        // The simulated macOS: a fileproviderd that drives ProviderCore the way the real
        // one drives the extension, with the measured quirks of docs/quirks/macos.md as a
        // per-version table and a virtual clock (docs/design/testing.md).
        .target(name: "SystemModel", dependencies: ["Logging", "AgentCore", "Config", "Index", "ProviderCore", "SFTP", "XPCProtocols"]),

        // The simulated server: ServerProfile values for the testbed's twelve services and
        // for the two field servers, a wire-level SFTP v3 server over ByteStream, an
        // exec channel whose remote end is a real local shell, and a stub standing in for
        // /usr/bin/ssh - every rule keyed on a row of docs/quirks/servers.md
        // (docs/design/testing.md).
        .target(name: "ServerModel", dependencies: ["Logging", "SFTP", "SSHProcess", "XPCProtocols"]),

        .testTarget(name: "LoggingTests", dependencies: ["Logging"]),
        .testTarget(name: "ProviderCoreTests", dependencies: ["ProviderCore", "Config", "Index", "Logging", "XPCProtocols"]),
        .testTarget(name: "SystemModelTests", dependencies: ["SystemModel", "AgentCore", "ProviderCore", "Config", "Index", "Logging", "XPCProtocols"]),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore", "Config", "Index", "SFTP", "Secrets", "SSHProcess", "XPCProtocols"]),
        .testTarget(
            name: "AgentRuntimeTests",
            dependencies: [
                "AgentRuntime", "AgentRuntimeTestSupport", "AgentCore", "Config", "Index",
                "Logging", "ProviderCore", "SFTP", "SSHProcess", "Secrets", "XPCProtocols",
                // For the `ServerProfile` values:
                // `theReportNamesTheServerAndStatesItsFacts` reports what a Tailscale SSH
                // node (Go `pkg/sftp`) and an OpenSSH `sftp-server` advertise, and
                // `ServerModel` already holds the extension set each was measured
                // advertising. And for `FakeSFTPServer` itself, which the upload and
                // stale-temp scenarios in WriteScenarios.swift put a real
                // `RealSFTPTransport` on, through `FakeTransportLauncher.transportFactory`.
                "ServerModel",
            ]),
        .testTarget(name: "SFTPTests", dependencies: ["SFTP", "SSHProcess"]),
        .testTarget(name: "XPCProtocolsTests", dependencies: ["XPCProtocols", "Config"]),
        .testTarget(name: "ConfigTests", dependencies: ["Config"]),
        .testTarget(name: "IndexTests", dependencies: ["Index", "Config", "XPCProtocols"]),
        .testTarget(name: "SecretsTests", dependencies: ["Secrets", "Logging", "XPCProtocols"]),
        .testTarget(name: "SSHProcessTests", dependencies: ["SSHProcess", "AgentCore", "SFTP", "Config", "XPCProtocols"]),
        // `ProviderCore` is for `testA0666FileInA0555DirectoryIsLockedByDerivation` only:
        // the two bitmasks `ItemDerivation` puts on a row are `ProviderCapabilities` and
        // `ProviderFileSystemFlags`, and the scenario reads them by name rather than by
        // raw value.
        .testTarget(name: "ServerModelTests", dependencies: ["ServerModel", "AgentCore", "ProviderCore", "SFTP", "SSHProcess", "Secrets", "Config", "XPCProtocols"]),

    ]
)
