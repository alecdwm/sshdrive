import AgentCore
import AgentRuntime
import Config
import Foundation
import Index
import Logging
import SFTP
import Secrets
import XPCProtocols

/// One agent, wired to the in-memory seams, with a group container of its own.
///
/// This is what a scenario in `Tests/AgentRuntimeTests` starts from: an `AgentEnvironment`
/// whose every member is a fake it can drive, a `DomainManager` built on it, and a
/// temporary directory standing in for
/// `~/Library/Group Containers/RWGDZAYBM8.org.shirls.sshdrive/`. Nothing here reaches
/// macOS, the network, a keychain or a real clock.
///
/// The container is per-harness because `Config.GroupContainer` is process-wide: each
/// harness installs its own locator when it is made and the next one replaces it, so the
/// suites that use this are `.serialized`.
///
/// The container is removed by `removeContainers()`, which the agent scenarios run when
/// each test ends, and not when the harness is released: a harness that something still
/// holds - a closure the scenario handed one of its fakes, a task parked on the virtual
/// clock - is never released, and a removal left to `deinit` would never run.
public final class AgentHarness: @unchecked Sendable {
    public let container: URL
    public let replica: FakeReplica
    public let secretsStore: InMemorySecretsStore
    public let loginItem: FakeLoginItem
    public let launchd: FakeLaunchd
    public let power: ScriptedPower
    public let network: ScriptedNetwork
    public let presence: ScriptedPresence
    public let screenLock: ScriptedScreenLock
    public let readerPeers: RecordingReaderPeers
    public let bundle: FakeBundle
    public let launcher: FakeTransportLauncher
    public let endpoint: RecordingEndpoint
    public let clock: VirtualAgentClock
    public let environment: AgentEnvironment
    public let manager: DomainManager

    public init(
        clock: VirtualAgentClock = VirtualAgentClock(),
        launchdProbesBeforeGone: Int = 0,
        secrets: AgentSecrets? = nil,
        containerParent: URL? = nil,
        configure: (inout AgentEnvironment) -> Void = { _ in }
    ) throws {
        container = (containerParent ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("sshdrive-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: container, withIntermediateDirectories: true)
        Self.unremoved.add(container)
        GroupContainer.locator = FixedGroupContainerLocator(container)

        replica = FakeReplica(mountRoot: container.appendingPathComponent("CloudStorage"))
        secretsStore = InMemorySecretsStore()
        loginItem = FakeLoginItem()
        launchd = FakeLaunchd(probesBeforeGone: launchdProbesBeforeGone)
        power = ScriptedPower()
        network = ScriptedNetwork()
        presence = ScriptedPresence()
        screenLock = ScriptedScreenLock()
        readerPeers = RecordingReaderPeers()
        bundle = FakeBundle()
        launcher = FakeTransportLauncher()
        endpoint = RecordingEndpoint()
        self.clock = clock

        var environment = AgentEnvironment(
            replica: replica,
            secrets: secretsStore,
            loginItem: loginItem,
            launchd: launchd,
            power: power,
            network: network,
            presence: presence,
            screenLock: screenLock,
            peers: ScriptedPeers(),
            readerPeers: readerPeers,
            bundle: bundle,
            keychain: InMemoryKeychainDiagnostics(store: secretsStore),
            launcher: launcher,
            endpoint: endpoint,
            clock: clock,
            // The stray-master sweep in `shutdownAll()` kills every `ssh` whose argv names
            // a control path in this directory. The real one holds the masters of an
            // installed agent and of every other suite running alongside.
            controlSocketDirectory: container.appendingPathComponent("sockets").path)
        configure(&environment)
        self.environment = environment
        // `config.json` in this container, through a writer `configWritable` can stop.
        let configWrites = ConfigWrites()
        self.configWrites = configWrites
        let config = ConfigAccess(
            store: ConfigStore(url: try GroupContainer.configURL()) { data, url in
                try configWrites.check()
                try ConfigStore.atomicWrite(data, to: url)
            })
        // The askpass broker and keychain (docs/design/secrets.md). The default one is
        // built from the environment's own store with no askpass program and no `ssh` to
        // resolve with, which is right for every scenario that never spawns one; a
        // scenario that drives `add` end to end hands in its own (see `AddFlowScenarios`).
        self.manager = DomainManager(environment: environment, secrets: secrets, config: config)
    }

    private let configWrites: ConfigWrites

    /// Whether a save of `config.json` succeeds. A scenario turns it off to see what a
    /// command does when the file cannot be written, as on a full disk: every save fails
    /// and reads go on answering what was last saved. A read-only container would not do,
    /// because the release workflow runs the suite as root.
    public var configWritable: Bool {
        get { configWrites.writable }
        set { configWrites.writable = newValue }
    }

    /// The containers of the harnesses made since `removeContainers()` last ran.
    private static let unremoved = Containers()

    /// Removes the group container of every harness made since the last call, released
    /// or not. The agent scenarios call it as each test ends (`AgentScenarios`), when no
    /// harness of that test is used again.
    ///
    /// Deliberately **not** `GroupContainer.resetLocator()`: a task the test left parked
    /// would then find the default locator, which on a Mac is the real app-group
    /// container an installed agent uses. The locator stays the last harness's until the
    /// next `AgentHarness` replaces it, and answers no container once its directory has
    /// gone (`FixedGroupContainerLocator`), so such a task fails its lookup rather than
    /// create the container again.
    public static func removeContainers() {
        for container in unremoved.takeAll() {
            try? FileManager.default.removeItem(at: container)
        }
    }

    /// A location in `config.json`, mounted, with whichever backend the scenario wants.
    /// `.fake` gets `SFTP.FakeTransport` straight through `LocationRuntime`; `.sftp` goes
    /// through `ReconnectingTransport` and the gate, which is what the reconnect,
    /// sleep/wake and re-arm scenarios need.
    @discardableResult
    public func addLocation(
        nickname: String, backend: LocationBackend = .sftp, host: String = "example",
        remotePath: String = "/srv/fake", cacheTTL: CacheTTL = .oneHour,
        watchMode: WatchMode = .auto, agentDependent: Bool = false
    ) async throws -> Location {
        var location = Location(
            nickname: nickname, host: host, remotePath: remotePath, cacheTTL: cacheTTL,
            mounted: true, backend: backend)
        location.watchMode = watchMode
        location.agentDependent = agentDependent
        let created = location
        try await manager.mutateConfiguration { file in
            file.locations.removeAll { $0.id == created.id }
            file.locations.append(created)
        }
        return created
    }

    /// A runtime over a transport the scenario holds, so it can change the server under
    /// the agent without going through a debug hook that also runs a sweep.
    public func makeRuntime(
        location: Location, transport: any SFTPTransport
    ) throws -> LocationRuntime {
        try GroupContainer.createDomainDirectory(locationID: location.id)
        return try LocationRuntime(
            location: location,
            transport: transport,
            indexURL: try GroupContainer.indexURL(locationID: location.id),
            backupURL: try GroupContainer.indexBackupURL(locationID: location.id),
            environment: environment)
    }

    /// The index for a location, opened directly, for a scenario that seeds rows.
    public func indexWriter(locationID: String) throws -> IndexWriter {
        try GroupContainer.createDomainDirectory(locationID: locationID)
        return try IndexWriter(path: GroupContainer.indexURL(locationID: locationID).path)
    }

    /// Runs a command through the XPC command layer against **this** agent, which is what
    /// binds `AgentCommandContext` for the duration.
    public func control(
        _ command: String, _ arguments: [String: String] = [:]
    ) async throws -> [String: Any] {
        let data = try await AgentCommandContext.with(manager) {
            try await ControlCommands.run(command: command, arguments: arguments)
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// The same call with a terminal attached: `add`, a re-keying `set` and `auth` are the
    /// three commands that relay a prompt to the CLI (docs/design/secrets.md), and
    /// `TerminalRelaying` is the seam they reach it through.
    public func control(
        _ command: String, _ arguments: [String: String], relay: any TerminalRelaying
    ) async throws -> [String: Any] {
        let data = try await AgentCommandContext.with(manager) {
            try await ControlCommands.run(
                command: command, arguments: arguments, relay: relay)
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Sleep and wake, the network path gate and the screen-unlock re-arm, wired to this
    /// agent the way `DomainManager.start()` wires them - without paying for the rest of
    /// `start()`, which takes a login-shell snapshot and sweeps `$TMPDIR` for orphaned
    /// control sockets.
    public func installSystemObservers() async {
        await manager.installSystemObservers()
    }

    /// Waits until the agent has touched a server with nothing new for a few scheduler
    /// windows: the two timers a mounted location carries can have a cycle in flight when
    /// a scenario stops them, and a transport call from that cycle legitimately connects.
    /// A scenario that is about what one *event* did quiesces first.
    ///
    /// **Connect attempts are not the whole of the activity.** Everything the reconnect
    /// sequence does - the identity, the channel budget, the rename-semantics probe and
    /// its two temp files, the root row - happens on a connection that is already up and
    /// reaches the launcher not at all, so attempts alone would call an agent quiet in
    /// the middle of its setup: `F5` then finds the probe's temp files in the listing it
    /// asserts is empty, and the call after its drop connects the gate it has just put
    /// into a backoff, taking the attempt it is measuring.
    ///
    /// **A window is a real millisecond, not a handful of scheduler turns.** Yielding
    /// hands the executor on; it does not hand a background task the CPU it needs to make
    /// progress, so on a loaded box six windows of yields can pass inside one step of the
    /// reconnect sequence and the harness would call that quiet.
    public func quiesceConnects(windows: Int = 6, timeoutSeconds: Double = 5) async {
        var stable = 0
        var last = activity
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while stable < windows, Date() < deadline {
            for _ in 0 ..< 5 { await Task.yield() }
            try? await Task.sleep(nanoseconds: 1_000_000)
            let recovering = await someGateIsRecovering()
            let now = activity
            if recovering || now != last {
                stable = 0
                last = now
            } else {
                stable += 1
            }
        }
    }

    /// Everything the agent has asked of a server, as one number: the attempts to connect
    /// plus every call answered by every connection those attempts produced.
    private var activity: Int {
        launcher.attempts + launcher.connections.reduce(0) { $0 + $1.callCount }
    }

    /// Whether any location is still running the reconnect sequence a successful attempt
    /// starts. It is dispatched on a task of its own and its steps are seconds of remote
    /// work, so a connection reported as up is not an agent that has finished.
    private func someGateIsRecovering() async -> Bool {
        for gate in await manager.startedGates() {
            if await gate.recoveriesInFlight > 0 { return true }
        }
        return false
    }

    /// Lets whatever the last call started run to a standstill.
    ///
    /// The agent's own schedules are on the virtual clock, so nothing here waits for a
    /// timer; what this waits for is Swift's, which hands a detached `Task` to whichever
    /// thread it likes. It polls a millisecond at a time and gives up rather than hanging
    /// a suite.
    public func settle(
        timeoutSeconds: Double = 5, until condition: @Sendable () async -> Bool = { true }
    ) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var settled = false
        while Date() < deadline {
            for _ in 0 ..< 5 { await Task.yield() }
            if await condition() { settled = true; break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        // One more pass either way, so a caller that passed no condition still gets the
        // few turns the default promises.
        if !settled { for _ in 0 ..< 20 { await Task.yield() } }
    }
}

/// `AgentHarness.configWritable`, behind a lock: the config queue reads it.
private final class ConfigWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var _writable = true

    var writable: Bool {
        get { lock.withLock { _writable } }
        set { lock.withLock { _writable = newValue } }
    }

    func check() throws {
        guard writable else { throw CocoaError(.fileWriteOutOfSpace) }
    }
}

/// The containers `AgentHarness.removeContainers()` has yet to remove, behind a lock.
private final class Containers: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func add(_ url: URL) { lock.withLock { urls.append(url) } }

    func takeAll() -> [URL] {
        lock.withLock {
            defer { urls.removeAll() }
            return urls
        }
    }
}
