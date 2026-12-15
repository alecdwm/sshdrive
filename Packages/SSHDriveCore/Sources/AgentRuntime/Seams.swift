import Foundation
import AgentCore
import Config
import Index
import Logging
import ProviderCore
import SFTP
import SSHProcess
import Secrets
import XPCProtocols

// The agent's seams (docs/design/testing.md).
//
// Everything under `Apps/Agent` that names an Apple framework is one of these protocols.
// The Darwin implementation stays in `Apps/Agent` as an adapter with no branch worth
// testing; the Linux implementation is a fake in `AgentRuntimeTestSupport`, so every
// decision above the seam runs on Linux.
//
// Two names are not the ones a reader would look for, and both are deliberate:
//
// - the presence seam is `PresenceReporting`, not `PresenceReading`: `AgentCore` already
//   owns a *value* called `PresenceReading` (the two readings of the user's presence),
//   and a protocol of the same name in a module that imports it would be ambiguous at
//   every use;
// - process ancestry is read through `Secrets.ProcessAncestry`, a protocol with a `/proc`
//   implementation off Darwin, so nothing is redefined here.

// MARK: The replica

/// How a domain is removed: `NSFileProviderManager.DomainRemovalMode`, without the import.
/// `remove --keep-files` asks for `.preserveDownloadedUserData`; every other removal
/// (unmount, a stranded domain, a failed `add`) throws the cache away.
public enum DomainRemovalMode: String, Sendable, Equatable {
    case removeAll
    case preserveDownloadedUserData
}

/// Every call the agent makes into its own File Provider domains: the domain list, the
/// signals, the replica enumerators, eviction, and the two lookups that turn an
/// identifier into a file on disk.
///
/// The Darwin implementation is `NSFileProviderManager` in `Apps/Agent`; the failures it
/// reports are dictionaries rather than typed errors on purpose, because the codes say
/// nothing about why and nothing above this seam may branch on one.
public protocol ReplicaControlling: Sendable {
    /// Every domain the system holds for our provider, as `(identifier, displayName)`.
    func domains() async throws -> [ReplicaDomain]
    /// `add(domain)`. The same identifier with a new display name renames in place.
    func addDomain(_ domain: ReplicaDomain, testingModes: [String]) async throws
    /// `remove(domain, mode:)`. Under `.preserveDownloadedUserData` the system moves
    /// the domain's downloaded files, and the changes it had not uploaded, to a
    /// folder it chooses beside the mounts and answers that folder's path (measured
    /// on macOS 27.2, 2026-12-09); nil means it kept nothing.
    func removeDomain(_ domain: ReplicaDomain, mode: DomainRemovalMode) async throws -> String?
    /// `disconnect(reason:options: .temporary)`. Until `reconnect()` or the next
    /// `add(domain)`, the system fails every request for the domain itself, shows
    /// `reason` at the top of the mount's Finder window, and keeps the replica and every
    /// queued write (measured on macOS 27.2, 2026-12-09).
    func disconnect(locationID: String, reason: String) async throws
    /// `reconnect()`. The system offers the writes it queued while the domain was
    /// disconnected again at once.
    func reconnect(locationID: String) async throws

    func signalEnumerator(locationID: String, container: ProviderItemIdentifier) async throws
    func signalErrorResolved(locationID: String) async throws
    /// `signalErrorResolved(.cannotSynchronize)`. The system never retries an operation
    /// that failed `.cannotSynchronize` on its own; this retries every one in the domain
    /// at once (measured on macOS 27.2, 2026-12-08).
    func signalCannotSynchronizeResolved(locationID: String) async throws

    /// `enumeratorForMaterializedItems()`, drained. Nil means there is no manager for the
    /// domain, which is "no news" and never "the user evicted everything".
    func materializedIdentifiers(locationID: String) async -> [String]?
    /// `enumeratorForPendingItems()`, drained. The set lists downloads that have not
    /// finished as well as changes that have not been uploaded (measured on macOS
    /// 27.2, 2026-12-08), so each item carries the system's `isUploading` and
    /// `isDownloading` and the caller decides which it is.
    func pendingItems(locationID: String) async -> [PendingItem]?

    /// `evictItem`. The report carries `evicted` and, on a refusal, the error fields.
    func evict(locationID: String, identifier: String) async -> [String: Any]

    func userVisibleURL(locationID: String, identifier: String) async throws -> URL
    /// `getIdentifierForUserVisibleFile(at:)`, filtered to this domain.
    func identifierForUserVisibleFile(at url: URL, locationID: String) async -> String?

    /// `lstat` of a replica path: the atime and mtime the TTL rule reads before anything
    /// is evicted, since an eviction moves atime.
    func replicaTimes(url: URL) -> (atime: Double, mtime: Double)?
    /// The same `lstat` as a report, for `sshdrive debug replica`.
    func statReport(url: URL, readFirst: Bool) -> [String: Any]

    /// `NSFileProviderManager.waitForStabilization`, and the testing-operation hooks. Both
    /// are diagnostic hooks and both answer a dictionary, so a model can say "not here".
    func stabilize(locationID: String) async throws -> [String: Any]
    func testingOperations(locationID: String, run: Bool) async throws -> [String: Any]

    /// An error, field by field, the way `ReplicaAccess.describe` reports one.
    func describe(error: Error) -> [String: Any]
}

/// One File Provider domain, as the agent needs to name it.
public struct ReplicaDomain: Sendable, Hashable {
    public var identifier: String
    public var displayName: String
    /// Whether the system holds the domain disconnected: by the agent, by the extension
    /// when it could not reach the agent, or by an agent that has since exited. Only
    /// `domains()` answers it; `add(domain)` ignores it.
    public var isDisconnected: Bool
    public init(identifier: String, displayName: String, isDisconnected: Bool = false) {
        self.identifier = identifier
        self.displayName = displayName
        self.isDisconnected = isDisconnected
    }
}

/// One item of `enumeratorForPendingItems()`, with the two flags that say what it waits
/// for and the errors that say why it is still waiting. Nil is a field the item did not
/// answer.
///
/// The set is not only uploads. An item whose download has not finished is in it too: a
/// directory a pin is downloading eagerly, which stays there while its listing fails.
/// The set's items answer `isUploaded` false for that download as for an edit, so the
/// two are told apart by `isUploading` and `isDownloading`.
public struct PendingItem: Sendable, Equatable {
    /// An error an item carries, as its domain and code: `uploadingError` and
    /// `downloadingError` without the import.
    public struct Failure: Sendable, Equatable {
        public var domain: String
        public var code: Int

        public init(domain: String, code: Int) {
            self.domain = domain
            self.code = code
        }
    }

    public var identifier: String
    /// The system's `parentItemIdentifier`: `NSFileProviderRootContainerItemIdentifier`
    /// for an item at the top of the location, which is the root row's identifier too.
    public var parentIdentifier: String?
    public var isUploading: Bool?
    public var isDownloading: Bool?
    public var uploadingError: Failure?
    /// Nil for an eager listing that failed `.cannotSynchronize`: the set reports no
    /// error for one (measured on macOS 27.2, 2026-12-08).
    public var downloadingError: Failure?

    public init(
        identifier: String, parentIdentifier: String? = nil, isUploading: Bool?,
        isDownloading: Bool?, uploadingError: Failure? = nil, downloadingError: Failure? = nil
    ) {
        self.identifier = identifier
        self.parentIdentifier = parentIdentifier
        self.isUploading = isUploading
        self.isDownloading = isDownloading
        self.uploadingError = uploadingError
        self.downloadingError = downloadingError
    }

    /// Whether the replica may hold a change the server does not have yet, which is what
    /// the mass-deletion guard and the reconcile walk mean by "pending". Only an item
    /// that says it is downloading and not uploading is left out: holding a deletion is
    /// the mistake that loses nothing.
    public var awaitsUpload: Bool { !(isDownloading == true && isUploading == false) }
}

extension ReplicaControlling {
    /// The working set, which is how every change the agent found reaches Finder.
    public func signalWorkingSet(locationID: String) async {
        do {
            try await signalEnumerator(locationID: locationID, container: .workingSet)
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): signalEnumerator failed: \(error, privacy: .public)")
        }
    }

    /// The same call for one container, with the failure logged rather than thrown: a
    /// signal that did not go out is never a reason to fail the work that produced it.
    public func signal(locationID: String, container: ProviderItemIdentifier) async {
        do {
            try await signalEnumerator(locationID: locationID, container: container)
            Log.agent.notice(
                "\(locationID, privacy: .public): signalled \(container.rawValue, privacy: .public)")
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): signalEnumerator failed: \(error, privacy: .public)")
        }
    }

    public func signalResolved(locationID: String) async {
        do {
            try await signalErrorResolved(locationID: locationID)
            Log.agent.notice(
                "signalled errorResolved(serverUnreachable) for \(locationID, privacy: .public)")
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): signalErrorResolved failed: \(error, privacy: .public)")
        }
    }

    /// The conflict path's eviction, which has to follow the reply and cannot be done
    /// once (docs/design/writes.md). Without it the replica keeps the *local* bytes under
    /// the *remote* version for ever, which is the whole reason the eviction is there.
    public func evictAfterConflict(
        locationID: String, identifier: String, attempts: Int = 7, sleeper: any AgentClock
    ) async {
        // The conflict path waits *before* its first attempt: the modification it is
        // racing has only just been replied to.
        await sleeper.sleep(seconds: 0.25)
        let report = await evictWithRetry(
            locationID: locationID, identifier: identifier, attempts: attempts, sleeper: sleeper)
        if report["evicted"] as? Bool == true {
            Log.agent.notice(
                "\(locationID, privacy: .public): evicted \(identifier, privacy: .public) after a conflict copy on attempt \(report["attempts"] as? Int ?? 0, privacy: .public)"
            )
        } else {
            Log.agent.error(
                "\(locationID, privacy: .public): could not evict \(identifier, privacy: .public) after a conflict copy; the replica still holds the local bytes under the remote version"
            )
        }
    }

    /// The last step of storing a pin: **a lookup of the pinned path in the replica**.
    ///
    /// Reporting the ancestor rows through the working set does not make the system ingest
    /// them, and neither does `signalEnumerator` on each new ancestor's container
    /// (measured 2026-09-04). What starts it is this: `getUserVisibleURL` for the pinned
    /// identifier followed by one `lstat` of the returned path.
    @discardableResult
    public func lookUpInReplica(locationID: String, identifier: String) async -> [String: Any] {
        do {
            let url = try await userVisibleURL(locationID: locationID, identifier: identifier)
            var report = statReport(url: url, readFirst: false)
            report["lstat"] = replicaTimes(url: url) != nil
            Log.agent.notice(
                "\(locationID, privacy: .public): looked \(url.path, privacy: .public) up in the replica so the system ingests the pinned chain"
            )
            return report
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): could not look the pinned item up in the replica: \(error, privacy: .public)")
            return describe(error: error)
        }
    }

    /// `evictItem` with the doubling backoff the conflict path needs and
    /// `sshdrive evict <name> <path>` reuses: an eviction issued straight after a
    /// `modifyItem` reply is refused -2008, because the system is still finishing it.
    @discardableResult
    public func evictWithRetry(
        locationID: String, identifier: String, attempts: Int = 7, subject: String = "",
        sleeper: any AgentClock
    ) async -> [String: Any] {
        var delay: Double = 0.25
        var last: [String: Any] = [:]
        for attempt in 1...max(1, attempts) {
            last = await evict(locationID: locationID, identifier: identifier)
            if last["evicted"] as? Bool == true {
                last["attempts"] = attempt
                return last
            }
            await sleeper.sleep(seconds: delay)
            delay = min(delay * 2, 8)
        }
        last["attempts"] = attempts
        Log.agent.notice(
            "\(locationID, privacy: .public): gave up evicting \(subject.isEmpty ? identifier : subject, privacy: .public) after \(attempts, privacy: .public) attempts"
        )
        return last
    }
}

// MARK: The login item and launchd

/// `SMAppService.agent(plistName:)` (docs/design/packaging.md). Registration is
/// idempotent and is done on every launch; only `unregister()` clears a record whose
/// bundle was replaced.
public protocol LoginItemControlling: Sendable {
    func register() throws
    func unregister() throws
    /// `enabled`, `requiresApproval`, `notRegistered`, `notFound` or `unknown`.
    func status() -> String
}

/// `launchctl print gui/<uid>/<label>`, which is the only thing that can see the window
/// `unregister()` returns inside.
public protocol LaunchdControlling: Sendable {
    /// True while launchd still holds the job.
    func serviceIsLoaded(label: String) async -> Bool
}

extension LaunchdControlling {
    /// The upgrade handover: `unregister()` returns, and `status` reports
    /// `notRegistered`, *before* launchd has dropped the job, and a `register()` inside
    /// that window leaves the job carrying the previous bundle's launch constraint and
    /// dying on a 10 s throttle for ever. So the unregister role waits for the job to go.
    public func waitUntilGone(
        label: String, attempts: Int = 150, clock: any AgentClock
    ) async -> Bool {
        for _ in 0 ..< max(1, attempts) {
            if await !serviceIsLoaded(label: label) { return true }
            await clock.sleep(seconds: 0.2)
        }
        return false
    }
}

// MARK: Power, network, presence and the screen lock

/// `IORegisterForSystemPower`. The will-sleep message must be acknowledged,
/// and the adapter does that; what crosses the seam is only "the Mac is going to sleep,
/// tell me when you are done" and "the Mac woke up".
public protocol PowerObserving: Sendable {
    func start(
        willSleep: @escaping @Sendable () async -> Void,
        didWake: @escaping @Sendable () async -> Void)
    var report: [String: Any] { get }
}

/// `NWPathMonitor` (docs/design/offline.md).
public protocol NetworkPathObserving: Sendable {
    func start(changed: @escaping @Sendable (Bool) async -> Void)
    var report: [String: Any] { get }
}

/// `CGEventSource.secondsSinceLastEventType` and `CGSSessionScreenIsLocked`
/// (docs/design/secrets.md).
///
/// Named `PresenceReporting` rather than `PresenceReading` because
/// `AgentCore.PresenceReading` is the value it returns.
public protocol PresenceReporting: Sendable {
    func read() -> PresenceReading
    /// Whether the reading is a real one or the debug override, so a runbook can never
    /// mistake one for the other.
    var isOverridden: Bool { get }
}

/// `com.apple.screenIsUnlocked` / `com.apple.screenIsLocked`, the first trigger that
/// re-arms the authentication deadline (docs/design/secrets.md).
public protocol ScreenLockObserving: Sendable {
    func start(
        unlocked: @escaping @Sendable () async -> Void,
        locked: @escaping @Sendable () async -> Void)
    var report: [String: Any] { get }
}

// MARK: Peers

/// Which of our four executables a peer is. The code requirement is the
/// security boundary and is applied before this; this only says *which*.
public protocol PeerIdentifying: Sendable {
    func executablePath(pid: Int32) -> String?
    func isCLI(pid: Int32) -> Bool
}

/// Every live File Provider extension connection, so the index restore can ask the
/// readers to close before the sidecars are truncated under them.
public protocol IndexReaderPeering: Sendable {
    func closeReaders() async
    func reopenReaders()
    var peerCount: Int { get }
}

// MARK: The bundle

/// What the agent can learn about the bundle it is running from: the quarantine xattr, the
/// paths, the shipped helper binaries, and PlugInKit's view of the extension.
public protocol BundleInspecting: Sendable {
    var bundleURL: URL { get }
    var executableURL: URL { get }
    /// `Contents/Resources/helper/`, where the tier-2 binaries ship.
    var helperResourcesURL: URL? { get }
    /// `com.apple.quarantine`'s value, or nil.
    func quarantineValue(atPath path: String) -> String?
    /// `pluginkit -m -A -i <id>`'s line, or nil when it printed nothing.
    func plugInRegistration(bundleID: String) -> String?
    /// Every path LaunchServices holds a record for under `bundleID`, read out of
    /// `lsregister -dump`. A second record, for a copy of the app somewhere else, is what
    /// blocks the registration of the installed one (measured on macOS 27.0, 2026-09-23).
    func launchServicesRecordPaths(bundleID: String) -> [String]
    /// `lsregister -u <path>`, which drops one record. Answers whether it exited 0.
    func unregisterLaunchServicesRecord(atPath path: String) -> Bool
    /// Rebuilds the bundle's LaunchServices record with `lsregister -f -R -trusted`.
    /// Answers whether the command ran and exited 0.
    func forceLaunchServicesRegistration() -> Bool
    /// The running OS, for `doctor`'s minimum-version check.
    var operatingSystemVersion: (major: Int, minor: Int, patch: Int) { get }
    /// Whether a bundle at a path is a complete, readable replacement carrying our own
    /// identifier, which is what the upgrade handover checks before it hands over.
    func inode(ofPath path: String) -> UInt64?
    func bundleIdentifier(atPath path: String) -> String?
    /// "readable" means the file is there and this process can open it, which is half of
    /// what stops a handover to a half-copied bundle.
    func isReadable(path: String) -> Bool
}

// MARK: The transport

/// One location's live connection, as everything above the transport sees it.
///
/// `SSHBackedTransport` is the only implementation that ships; a test hands out a double
/// over the same `SFTPTransport` surface, and `execMaster` is nil there, which is exactly
/// what "no exec channel" already means everywhere in change detection.
public protocol LiveConnection: SFTPTransport, Sendable {
    var budget: ChannelBudget { get }
    var probe: ServerProbe.Result { get }
    var transfersShareMetadataChannel: Bool { get }
    var uploadTag: String { get }
    /// Every extension name the handshake recorded, for the capability report.
    var extensionNames: [String] { get async }
    /// The master an exec channel is opened on: the tier-1 sweep, the `id` probe and the
    /// helper's stream. Nil where there is no real `ssh`, which reads as "no exec channel".
    var execMaster: (any RemoteMaster)? { get }
    /// The metadata channel's client, for the one caller that addresses a path outside
    /// every location root: the helper's deployment (docs/design/change-detection.md).
    var metadataTransport: RealSFTPTransport? { get }
    func shutdown() async
    func isMasterAlive() async -> Bool
}

/// What spawns `/usr/bin/ssh` (docs/design/ssh.md). `SSHTransportLauncher` in
/// `Apps/Agent` is the real one; `ServerModel.FakeSSH` and the in-process doubles stand
/// in on Linux.
public protocol TransportLauncher: Sendable {
    /// `capabilityCache` is the calling agent's `capabilities.json`, which the connection
    /// reads its cached channel budget from and records what it probed in.
    func connect(
        location: Location, askpassPath: String?, askpass: (any AskpassTokenProviding)?,
        uploadTag: String, reprobeChannels: Bool, capabilityCache: CapabilityCache
    ) async throws -> any LiveConnection
}

// MARK: The terminal

/// The CLI, as the agent sees it: a line for the terminal while a long
/// command runs, and one prompt answered on it. Nothing the extension or a timer does can
/// reach a terminal, so this only ever exists while a CLI command of the user's own making
/// is in flight.
public protocol TerminalRelaying: AnyObject, Sendable {
    func note(_ text: String)
    func prompt(kind: String, prompt text: String, detail: String, secret: Bool) -> String?
}

// MARK: The endpoint

/// The agent's XPC listener, as the parts above it need it. `Apps/Agent` holds the
/// `NSXPCListener`; a Linux harness holds an in-process loopback.
public protocol AgentEndpoint: Sendable {
    /// Stop serving and exit with this status. The real one calls `exit`; a harness
    /// records the status, which is why this does not return `Never` -
    /// `terminationShutsEveryMasterAndExitsZero` asserts that SIGTERM exits **0**, and an
    /// assertion cannot be made about a process that is gone.
    func terminate(status: Int32)
}

// MARK: The clock

/// Time, injected, as `AgentCore`'s clock-taking types already take it. `now()` is the
/// wall clock, seconds since 1970, and the agent reads it only for what it stores or shows
/// as a time of day. Every interval it decides on is measured on `uptime()`, where a sleep
/// should not count, or on `continuousTime()`, where it should, because NTP and the user
/// step the wall clock. Every reading is answered here so a scenario can drive them
/// together.
///
/// `now()`, `continuousTime()` and the two sleeps are `SSHProcess.TimeSource`'s, which is
/// what lets the same clock reach the deadline loops and the read deadlines in
/// `AgentCore`, `SSHProcess` and `SFTP` that cannot see this module. `continuousTime()`
/// less `uptime()` is how long the Mac has slept, which no step of the wall clock can
/// move. A sleep returns early when its task is cancelled.
public protocol AgentClock: TimeSource {
    /// Monotonic seconds that stop while the Mac sleeps, which is what the breaker's
    /// backoff is measured in.
    func uptime() -> Double
    /// The boot `uptime()` and `continuousTime()` count from. Two readings taken under one
    /// identifier can be subtracted, in this process or a later one; a reading from another
    /// boot cannot, because both clocks start again at every boot. The index stores it
    /// beside every reading it keeps (`StoredTime`).
    func bootIdentifier() -> String
}

public extension AgentClock {
    /// The three readings the index stores for a moment it measures from later.
    func storedTime() -> StoredTime {
        StoredTime(wall: now(), continuous: continuousTime(), boot: bootIdentifier())
    }
}

/// The system clock, and the only implementation that ships. Its two monotonic readings
/// are one clock read two ways (`BootClocks`).
public struct SystemAgentClock: AgentClock {
    public init() {}
    public func now() -> Double { Date().timeIntervalSince1970 }
    public func uptime() -> Double { BootClocks.uptime() }
    public func continuousTime() -> Double { BootClocks.continuous() }
    public func bootIdentifier() -> String { BootClocks.bootIdentifier }
    public func sleep(seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
    /// `ContinuousClock` is the clock `continuousTime()` reads: `CLOCK_MONOTONIC_RAW` on
    /// Darwin and `CLOCK_BOOTTIME` on Linux.
    public func sleep(continuousSeconds seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(for: .seconds(seconds), clock: .continuous)
    }
}

// MARK: The environment

/// Every seam in one value, handed down from `main.swift` to the runtimes.
///
/// It is a struct of protocol existentials rather than a set of singletons because the
/// scenarios need two agents in one process: `DomainManager` is constructed with one of
/// these, and everything it makes carries it.
public struct AgentEnvironment: Sendable {
    public var replica: any ReplicaControlling
    public var secrets: any SecretsStore
    public var loginItem: any LoginItemControlling
    public var launchd: any LaunchdControlling
    public var power: any PowerObserving
    public var network: any NetworkPathObserving
    public var presence: any PresenceReporting
    public var screenLock: any ScreenLockObserving
    public var peers: any PeerIdentifying
    public var readerPeers: any IndexReaderPeering
    public var bundle: any BundleInspecting
    public var keychain: any KeychainDiagnosing
    public var launcher: any TransportLauncher
    public var endpoint: any AgentEndpoint
    /// The app-group container the agent keeps `config.json` and every location's files
    /// in. It has no default: the agent's is the app group's own, a scenario's is a
    /// directory of its own, and anything else would be a container the agent was not
    /// given.
    public var container: GroupContainer
    public var clock: any AgentClock
    /// Where the agent's control sockets live, and so the one directory the orphan sweep
    /// and the stray-master sweep may act on. Those two kill processes by what they find
    /// there, so a harness points this at a directory of its own: the real one is shared
    /// with an installed agent's masters on the same Mac.
    public var controlSocketDirectory: String

    public init(
        replica: any ReplicaControlling,
        secrets: any SecretsStore,
        loginItem: any LoginItemControlling,
        launchd: any LaunchdControlling,
        power: any PowerObserving,
        network: any NetworkPathObserving,
        presence: any PresenceReporting,
        screenLock: any ScreenLockObserving,
        peers: any PeerIdentifying,
        readerPeers: any IndexReaderPeering,
        bundle: any BundleInspecting,
        keychain: any KeychainDiagnosing,
        launcher: any TransportLauncher,
        endpoint: any AgentEndpoint,
        container: GroupContainer,
        clock: any AgentClock = SystemAgentClock(),
        controlSocketDirectory: String = ControlSocket.temporaryDirectory()
    ) {
        self.replica = replica
        self.secrets = secrets
        self.loginItem = loginItem
        self.launchd = launchd
        self.power = power
        self.network = network
        self.presence = presence
        self.screenLock = screenLock
        self.peers = peers
        self.readerPeers = readerPeers
        self.bundle = bundle
        self.keychain = keychain
        self.launcher = launcher
        self.endpoint = endpoint
        self.container = container
        self.clock = clock
        self.controlSocketDirectory = controlSocketDirectory
    }
}

// MARK: The keychain, as `doctor` and the debug hooks ask about it

/// Two questions about the keychain that are not "store this secret": can the agent reach
/// it at all, and does one `SecItemAdd`/`CopyMatching`/`Delete` round trip work under the
/// shared access group (docs/design/components.md)?
///
/// They are a seam of their own rather than methods on `SecretsStore` because both answer
/// `OSStatus` detail that only Darwin has, and neither is on any path that stores or reads
/// a secret; off Darwin they answer for the in-memory store instead.
public protocol KeychainDiagnosing: Sendable {
    /// `doctor`'s "keychain" line: reachability, never contents.
    func reachability() -> (ok: Bool, detail: String)
    /// `sshdrive debug keychain`: one round trip, field by field.
    func roundTrip(account: String, value: String) -> [String: Any]
}
