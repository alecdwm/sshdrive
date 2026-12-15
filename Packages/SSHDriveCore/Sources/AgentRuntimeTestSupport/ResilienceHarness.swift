import AgentCore
import AgentRuntime
import Config
import Foundation
import Index
import Logging
import SFTP
import SSHProcess
import ServerModel

/// One agent, one location, one `FakeRemoteHost`, and a driven clock that only moves when
/// the scenario says so (docs/design/testing.md).
///
/// The agent is wired the way `DomainManager.start()` wires it - the system observers, the
/// runtime, the domain, the change detector and the eviction loop - except that the
/// launcher connects through `FakeHostLauncher`, so every connect runs the real
/// `SSHBackedTransport.establish` against the fake server, and the helper's binaries come
/// from a fixture the fake server knows how to run.
///
/// Time is virtual throughout. `run(for:)` advances the clock to each next deadline in
/// turn, never more than `maxStep` at once, and lets everything that woke run to a
/// standstill before the next step. A run reads no real time: how long it waits for the
/// agent to go quiet, and how long it may go on before it throws `Stuck` with the state
/// it stopped in, are counts of its own looks at the agent (`settle()`). A machine that
/// stalls, or starves the test process, makes a run slower and fails none of it.
///
/// `AgentRuntimeBootstrap.install` and the log capture are process-wide, so scenarios using
/// this are serialized, and `tearDown()` must be called at the end of each.
public final class ResilienceHarness: @unchecked Sendable {

    /// A run that did not reach its virtual end inside its budget of looks.
    public struct Stuck: Error, CustomStringConvertible {
        public let description: String
    }

    public let base: AgentHarness
    public let host: FakeRemoteHost
    public let launcher: FakeHostLauncher
    public var clock: VirtualAgentClock { base.clock }
    /// `capabilities.json` in this harness's container.
    public var capabilityCache: CapabilityCache { base.capabilityCache }
    public var replica: FakeReplica { base.replica }
    public var network: ScriptedNetwork { base.network }
    public var power: ScriptedPower { base.power }
    /// Where the fixture helper lives, or nil for a build that ships none.
    public let helperResources: URL?
    /// The fixture helper's manifest entry, when one ships.
    public let helperBinary: HelperManifest.Binary?

    private let lock = NSLock()
    private var _manager: DomainManager
    private var _location: Location?
    private var _unsettledSteps = 0
    private var probeCounter = 0
    /// Journal entries at or past this index are the scenario's; the ones before are the
    /// seeding, and the helper check's probe files are taken out by name.
    private var journalStart = 0

    /// The longest single advance. Every parked timer fires at its own deadline whatever
    /// this is; the step only bounds how late a timer can fire whose task had not parked
    /// yet when the step was taken, which `settle()` makes rare.
    public var maxStep: Double = 5
    /// The longest advance while a location is brought up, and while the helper check
    /// waits for its probe file. `settle()` sees no work it has no counter for, and on a
    /// loaded machine that includes a task waiting for a processor: a settle that ends
    /// during such a wait moves the clock a step towards deadlines the agent would have
    /// met. Two five-second steps are the channel probe's ten-second handshake and one is
    /// the helper check's three seconds; in these steps it takes ten and twelve such
    /// settles in a row.
    static let connectStep: Double = 1
    static let deliveryStep: Double = 0.25
    /// Consecutive quiet looks that count as "everything that woke has finished". A look
    /// is three scheduler turns, a pause of `quietWindowNanoseconds` of real time, and a
    /// reading of every counter `activity()` covers.
    public var quietWindows = 3
    public var quietWindowNanoseconds: UInt64 = 1_000_000
    /// How many looks one settle may take before the step is taken anyway and counted in
    /// `unsettledSteps`. A step that never settles is a hot loop: something the agent does
    /// moves a counter at every look.
    ///
    /// The limit is a count of looks, never real time, because a stall is not a hot loop.
    /// A machine that stalls takes no looks while it stalls, and in a test process starved
    /// of a processor the looks slow down with the agent's work, so that work spans no
    /// more looks than on an idle machine. The build VM's test process has logged nothing
    /// for 19.2 s while `dasd` started background work (macOS 27.2, 2026-12-15). Two
    /// thousand looks take two seconds or more on an idle machine: the 1 ms pause takes
    /// about 1.1 ms on Linux and 2 ms on the build VM. The longest settle of the suite, a
    /// poll cycle over 256 folders, took 431 looks, and 149 with the test process starved
    /// (Linux, Swift 6.3.3, 2026-12-15).
    public var settleLookLimit = 2000
    /// The pause in each look. `Task.sleep` for `quietWindowNanoseconds` unless a scenario
    /// of the harness itself puts a stall in it.
    public var settlePause: @Sendable (UInt64) async -> Void = { nanoseconds in
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    /// Every line the agent logs while this harness is up, kept out of stderr. A line is
    /// activity for `settle()`, and a failing scenario prints the tail.
    public let log = LogCapture()
    private let statements = Counter()

    /// The prefix of the probe files `converged()` writes for the helper check.
    public static let probePrefix = ".resilience-probe-"

    public var manager: DomainManager { lock.withLock { _manager } }
    public var location: Location {
        guard let location = lock.withLock({ _location }) else {
            preconditionFailure("ResilienceHarness.start() has not run")
        }
        return location
    }
    /// Steps that were taken without the system settling first.
    public var unsettledSteps: Int { lock.withLock { _unsettledSteps } }

    /// - Parameters:
    ///   - profile: the server. `.debian` by default: OpenSSH 9.2, GNU `find`,
    ///     `sha256sum`, `Linux aarch64`.
    ///   - shipsHelper: whether this build carries a helper for the server's `uname`.
    ///   - deadlineTick: how often each SFTP client looks for requests past their
    ///     deadline. Five seconds keeps a 20 s request deadline within five seconds of its
    ///     value and lets the clock take five-second steps while a connection is up.
    public init(
        profile: ServerProfile = .debian, shipsHelper: Bool = true,
        clock: VirtualAgentClock = VirtualAgentClock(), deadlineTick: Duration = .seconds(5)
    ) throws {
        let host = FakeRemoteHost(profile: profile, clock: clock)
        let launcher = FakeHostLauncher(host: host, clock: clock, deadlineTick: deadlineTick)
        self.host = host
        self.launcher = launcher
        base = try AgentHarness(clock: clock, containerParent: Self.scratchDirectory) {
            environment in
            environment.launcher = launcher
        }
        base.replica.clock = clock
        _manager = base.manager

        if shipsHelper, let target = HelperTarget(uname: profile.unameSM) {
            let fixture = try Self.helperFixture(target: target)
            helperResources = fixture.directory
            helperBinary = fixture.binary
            host.registerHelperBinary(
                fixture.bytes, version: fixture.version, os: target.os, arch: target.arch)
            base.bundle.helperResourcesURL = fixture.directory
        } else {
            helperResources = nil
            helperBinary = nil
            base.bundle.helperResourcesURL = nil
        }
        // `HelperDeployer` reads the manifest from a process-wide directory that only the
        // bootstrap sets. `tearDown()` puts it back.
        AgentRuntimeBootstrap.install(environment: base.environment)
        log.install()
    }

    // MARK: Bringing the agent up

    /// A small tree on the server (`README.txt`, `notes.txt`, `old.txt` and `docs/`
    /// with two files in it), the location in `config.json`, and the agent brought up
    /// the way `sshdrive add` brings one up: the runtime (which connects), the
    /// domain, the root enumerated as Finder does when the mount opens, and one file
    /// opened, so the root is a `materialized` root as well and stays in the set
    /// whatever the `viewed` cap evicts. Then it runs until the location is at the
    /// best tier the server supports - the helper's stream up, where it can be - or
    /// `within` virtual seconds pass, and answers which.
    @discardableResult
    public func start(
        nickname: String = "nas", agentDependent: Bool = false, within: Double = 120
    ) async throws -> Bool {
        host.makeDirectory("docs")
        host.writeFile("README.txt", text: "hello\n")
        host.writeFile("notes.txt", text: "first draft\n")
        host.writeFile("old.txt", text: "to be deleted\n")
        host.writeFile("docs/a.txt", text: "alpha\n")
        host.writeFile("docs/b.txt", text: "bravo\n")
        journalStart = host.journal.count
        // `add` is made by someone at the Mac. A location that depends on a key agent
        // attempts nothing while the screen is locked, and the harness's default reading
        // is a Mac nobody is at.
        if agentDependent { base.presence.setPresent() }

        let location = try await base.addLocation(
            nickname: nickname, backend: .sftp, host: host.hostName, remotePath: host.root,
            watchMode: .auto, agentDependent: agentDependent)
        lock.withLock { _location = location }
        try await bringUp(enumerate: true)

        let runtime = try await currentRuntime()
        let readme = try await runtime.identifier(forPath: "README.txt").identifier
        replica.setMaterialized([readme], locationID: location.id)
        await manager.materializedItemsChanged(locationID: location.id)
        let wanted = expectedTier
        return try await run(
            until: { [self] in
                if wanted == .helper { return await self.helperIsRunning() }
                return await self.detectorStatus()["tier"] as? String == wanted.rawValue
            },
            within: within)
    }

    /// `DomainManager.start()`'s per-location body, plus the observers. With `enumerate`
    /// the root is listed as Finder lists it when the mount first opens; a restarted agent
    /// gets no such listing, because a folder is enumerated once ever.
    private func bringUp(enumerate: Bool) async throws {
        let manager = self.manager
        let location = self.location
        await manager.installSystemObservers()
        let saved = maxStep
        maxStep = min(maxStep, Self.connectStep)
        defer { maxStep = saved }
        try await perform("bringing the location up") {
            let runtime = try await manager.runtime(for: location, walksOwedReconcile: false)
            if enumerate {
                manager.noteFileProviderRequest(
                    domainIdentifier: location.id, method: "enumerateItems")
                _ = try await runtime.enumerateItems(
                    container: IndexWriter.rootIdentifier, pageToken: nil)
            }
            // The index's statements are work `settle()` cannot otherwise see.
            let statements = self.statements
            await runtime.observeStatements { _, _ in statements.bump() }
            try await manager.addDomain(for: location)
            await manager.signalErrorResolved(locationID: location.id)
            await manager.finishReconcile(runtime, locationID: location.id)
        }
    }

    /// Shuts this agent down the way `sshdrive agent restart` does - every master `-O exit`
    /// first - and brings a new `DomainManager` up over the same group container, index
    /// and `capabilities.json`. Nothing in memory survives: the gate, the breaker and the
    /// ladder start again. The index does, and the `viewed` roots in it.
    ///
    /// `whileStopped` runs between the two, once the old agent has closed the index:
    /// where a scenario changes what the next agent finds on disk.
    public func restartAgent(whileStopped: (() throws -> Void)? = nil) async throws {
        let old = manager
        try await perform("shutting the agent down") { _ = await old.shutdownAll() }
        try whileStopped?()
        let fresh = DomainManager(environment: base.environment)
        lock.withLock { _manager = fresh }
        try await bringUp(enumerate: false)
    }

    /// The Mac restarts: `restartAgent` with the Mac off for `downFor` seconds in between.
    /// The wall clock, and the server's with it, runs on through the downtime; uptime and
    /// the clock that counts sleep start again under a new boot identifier
    /// (`VirtualAgentClock.reboot`), so no reading the old agent stored on them means
    /// anything to the new one.
    public func rebootMac(downFor seconds: Double) async throws {
        let old = manager
        try await perform("shutting the agent down") { _ = await old.shutdownAll() }
        clock.reboot(downFor: seconds)
        let fresh = DomainManager(environment: base.environment)
        lock.withLock { _manager = fresh }
        try await bringUp(enumerate: false)
    }

    /// Stops everything this harness started and puts the process-wide helper directory
    /// back. Call it at the end of every scenario.
    public func tearDown() async {
        let manager = self.manager
        let finished = Flag()
        Task {
            _ = await manager.shutdownAll()
            finished.set()
        }
        // The shutdown awaits tasks parked on the driven clock. It gets ten seconds of
        // real time, and one that has not finished by then is left behind.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if finished.isSet { break }
            if !(await clock.advanceToNextDeadline(settleTurns: 5)) {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        host.tearDown()
        log.uninstall()
        base.bundle.helperResourcesURL = nil
        AgentRuntimeBootstrap.install(environment: base.environment)
        if let helperResources { try? FileManager.default.removeItem(at: helperResources) }
    }

    // MARK: Driving the clock

    /// Advances virtual time by `seconds`, a step at a time.
    public func run(for seconds: Double) async throws {
        let end = clock.uptime() + seconds
        _ = try await drive(until: nil, end: end, what: "run(for: \(seconds))")
    }

    /// Advances virtual time until `condition` holds or `within` seconds have passed.
    /// Answers whether the condition held.
    @discardableResult
    public func run(
        until condition: @escaping @Sendable () async -> Bool, within seconds: Double
    ) async throws -> Bool {
        let end = clock.uptime() + seconds
        return try await drive(until: condition, end: end, what: "run(until:within: \(seconds))")
    }

    /// Runs `body` on a task of its own while driving the clock, for anything that waits
    /// on model time: a bring-up, a shutdown, a command.
    @discardableResult
    public func perform<T: Sendable>(
        _ what: String, within seconds: Double = 300,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let box = ResultBox<T>()
        let task = Task {
            do { box.set(.success(try await body())) } catch { box.set(.failure(error)) }
        }
        let done = try await run(until: { box.isSet }, within: seconds)
        guard done, let result = box.value else {
            task.cancel()
            throw Stuck(description: "\(what) did not finish within \(Int(seconds)) virtual seconds")
        }
        return try result.get()
    }

    private func drive(
        until condition: (@Sendable () async -> Bool)?, end: Double, what: String
    ) async throws -> Bool {
        let virtualSpan = max(0, end - clock.uptime())
        // Every look pauses for at least `quietWindowNanoseconds`, so on an idle machine
        // the budget lasts at least `20 + virtualSpan / 4` seconds of real time.
        let lookBudget = Int((20 + virtualSpan / 4) * 1000)
        var looks = 0
        while true {
            looks += await settle()
            if let condition, await condition() { return true }
            let now = clock.uptime()
            if now >= end { return condition == nil }
            guard looks < lookBudget else {
                throw Stuck(description: """
                    \(what) did not reach its end within \(lookBudget) looks: \
                    stopped \(Int(end - now)) virtual s short, \(clock.sleeperCount) sleeper(s) \
                    parked, next deadline \(clock.nextDeadline.map { String($0 - now) } ?? "none"), \
                    \(unsettledSteps) unsettled step(s)
                    """)
            }
            var target = min(end, now + maxStep)
            if let next = clock.nextDeadline, next < target { target = max(next, now) }
            clock.advance(target - now)
        }
    }

    /// Waits, in real time, until nothing the agent or the host does changes anything
    /// for `quietWindows` looks in a row, or counts the step in `unsettledSteps` once
    /// `settleLookLimit` looks have passed without that. Answers how many looks it took.
    private func settle() async -> Int {
        let pause = settlePause
        let window = quietWindowNanoseconds
        let (settled, looks) = await Self.settle(
            quietLooks: quietWindows, lookLimit: settleLookLimit, activity: { self.activity() },
            pause: { await pause(window) })
        if !settled { lock.withLock { _unsettledSteps += 1 } }
        return looks
    }

    /// Reads `activity` once, then looks again - three scheduler turns, `pause`, a
    /// reading - until `quietLooks` readings in a row equal the one before them, and
    /// answers whether that happened inside `lookLimit` looks and how many it took. Real
    /// time is read nowhere: however long a pause takes, it is one look.
    public static func settle(
        quietLooks: Int, lookLimit: Int, activity: () -> [Int], pause: () async -> Void
    ) async -> (settled: Bool, looks: Int) {
        var last = activity()
        var stable = 0
        var looks = 0
        while looks < lookLimit {
            for _ in 0 ..< 3 { await Task.yield() }
            await pause()
            looks += 1
            let now = activity()
            if now == last {
                stable += 1
                if stable >= quietLooks { return (true, looks) }
            } else {
                stable = 0
                last = now
            }
        }
        return (false, looks)
    }

    /// Everything the harness can see the agent do: sleeps asked for and released, bytes
    /// and channels on the fake server, File Provider calls, log lines and index
    /// statements. Real work that touches none of them - a JSON file written, a long
    /// computation - is invisible, and the clock can move under it.
    private func activity() -> [Int] {
        [clock.activity, host.activity, replica.calls.count, log.count, statements.value]
    }

    // MARK: Faults the harness owns

    /// `NWPathMonitor`'s answer. Separate from the host's link: a path can be satisfied
    /// over a network that does not reach the server, and a link can die with the path
    /// still up.
    public func setNetworkPath(_ available: Bool) async throws {
        let network = self.network
        try await perform("changing the network path") { await network.setAvailable(available) }
    }

    /// The Mac goes to sleep. With `willSleep` the agent is told first and drops every
    /// master; without it the connections are simply left behind, half-open, the way a
    /// lid closed on a Mac that did not deliver the message leaves them.
    public func sleepMac(willSleep: Bool = true) async throws {
        if willSleep {
            let power = self.power
            try await perform("the will-sleep message") { await power.sleepNow() }
        } else {
            host.stallLiveConnections()
        }
    }

    /// The Mac wakes.
    public func wakeMac() async throws {
        let power = self.power
        try await perform("the wake message") { await power.wake() }
    }

    /// Time passing while the Mac is asleep, as macOS sleeps: the wall clock runs on, and
    /// the server's clock with it, and so does the clock that counts sleep, while uptime
    /// stops. Nothing runs in between and nothing on uptime comes due: the breaker's
    /// backoff, the detector's and the eviction loop's waits, every deadline, the agent's
    /// heartbeats and `ServerAliveInterval` all still owe the rest of their interval at the
    /// wake. The look at the clocks, which counts sleep, goes off at the first step after
    /// it and runs the wake path for a sleep of 45 s or more, whether or not `wakeMac`
    /// delivers the message as well (docs/design/offline.md). The server's timers are on
    /// the same driven clock and wait too, so what the server did meanwhile is the
    /// scenario's to say. Pair it with `sleepMac` and `wakeMac`.
    public func passTimeAsleep(_ seconds: Double) {
        clock.advanceAsleep(seconds)
    }

    /// The Mac's wall clock jumps while the server's does not: an NTP correction after a
    /// long sleep. The monotonic clock is untouched.
    public func jumpMacWallClock(by seconds: Double) {
        clock.jumpWallClock(by: seconds)
        host.serverClockOffset -= seconds
    }

    /// The Mac sleeps for `seconds` with no power message on either side - the way it goes
    /// in and out of a dark wake (measured on macOS 27.2, 2026-12-04) - over connections
    /// that are left as they were: `passTimeAsleep` with no `sleepMac` before it and no
    /// `wakeMac` after.
    public func sleepUnannounced(for seconds: Double) {
        passTimeAsleep(seconds)
    }

    // MARK: What a scenario reads

    public func currentRuntime() async throws -> LocationRuntime {
        try await manager.runtime(for: location)
    }

    public func detectorStatus() async -> [String: Any] {
        await manager.detector(locationID: location.id)?.status() ?? [:]
    }

    /// The location's row of `sshdrive status`, built by this agent's command layer.
    public func statusRow() async throws -> [String: Any] {
        let name = location.displayName
        let data = try await AgentCommandContext.with(manager) {
            try await ControlCommands.run(command: "status", arguments: ["name": name])
        }
        let reply = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (reply["locations"] as? [[String: Any]])?.first ?? [:]
    }

    public func gateReport() async -> [String: Any] {
        await manager.gate(locationID: location.id)?.report() ?? [:]
    }

    /// When each `signalErrorResolved` for this location was made, wall clock.
    public var resolvedSignalTimes: [Double] {
        replica.timedCalls.compactMap {
            if case .signalErrorResolved = $0.call { return $0.at }
            return nil
        }
    }

    /// The index row for a path relative to the location root, or nil.
    public func indexRow(_ path: String) async -> IndexItem? {
        guard let runtime = await manager.startedRuntime(locationID: location.id) else { return nil }
        return try? await runtime.identifier(forPath: path).row
    }

    public func helperIsRunning() async -> Bool {
        let status = await detectorStatus()
        let helper = status["helper"] as? [String: Any]
        return status["tier"] as? String == "helper" && helper?["state"] as? String == "running"
            && host.runningHelperCount > 0
    }

    // MARK: The truth about the server

    /// The channel budget the server really allows.
    public var expectedBudget: ChannelBudget { .forConcurrentChannels(min(3, host.maxSessions)) }

    /// The best tier this server supports for this build.
    public var expectedTier: ChangeDetectionLadder.Tier {
        let profile = host.profile
        guard profile.hasShellAccess, host.maxSessions >= 2 else { return .poll }
        guard host.maxSessions >= 3, host.cacheDirectoryState == .exec,
            helperBinary != nil, location.helper
        else { return .sweep }
        return .helper
    }

    // MARK: Convergence

    /// Limits for `converged()`'s bounded-effort check.
    public struct Effort: Sendable {
        /// The most connect attempts any 60 virtual seconds may hold.
        public var attemptsPerMinute: Int
        /// Only attempts at or after this server time count towards the rate, for a
        /// scenario whose fault phase is judged against its own triggers and whose quiet
        /// period is held to the ordinary limit.
        public var since: Double?
        public init(attemptsPerMinute: Int = 8, since: Double? = nil) {
            self.attemptsPerMinute = attemptsPerMinute
            self.since = since
        }
    }

    /// The convergence checks, as a list of sentences; empty means converged. Each
    /// sentence starts with the name of the check that failed:
    ///
    /// - `connection:` the gate is connected and the breaker is not stopped;
    /// - `tier:` the tier is the best the server supports, with no permanent downgrade
    ///   in force;
    /// - `helper:` exactly one helper runs, and a file written on the server reaches the
    ///   index through a helper event within 3 s, with no sweep;
    /// - `index:` every change made on the server during the fault is in the index;
    /// - `resolved signal:` `signalErrorResolved` was sent after the last connect;
    /// - `capabilities:` `capabilities.json` holds the server's true channel budget
    ///   and probe;
    /// - `sessions:` one master, holding the SFTP sessions its budget allows and one exec
    ///   session for the helper, and never two helpers on one connection;
    /// - `effort:` connect attempts stayed within the effort bound, and none were made
    ///   once connected.
    ///
    /// The helper check changes the server: it writes a probe file into a watched
    /// directory, runs up to three virtual seconds for it to reach the index through a
    /// helper event, then deletes it and waits for that too.
    public func converged(effort: Effort = Effort(), requireResolvedSignal: Bool = true) async
        -> [String]
    {
        var violations: [String] = []
        let locationID = location.id
        let status = await detectorStatus()
        let gate = await gateReport()

        // connection
        if gate["connected"] as? Bool != true {
            violations.append(
                "connection: the gate is not connected (\(gate["state"] ?? "?"); last failure: \(gate["lastFailure"] ?? "none"))")
        }
        if gate["stopped"] as? Bool == true {
            violations.append("connection: the breaker is stopped (\(gate["lastClassification"] ?? "?"))")
        }

        // tier
        let expected = expectedTier
        let tier = status["tier"] as? String ?? "?"
        if tier != expected.rawValue {
            violations.append(
                "tier: the tier is \(tier), the server supports \(expected.rawValue) (note: \(status["note"] ?? "none"))")
        }
        if expected == .helper {
            let permanent = (status["downgrades"] as? [[String: Any]] ?? []).filter {
                $0["permanence"] as? String == "permanent"
            }
            for downgrade in permanent {
                violations.append(
                    "tier: a permanent downgrade is in force against a server that can run the helper: \(downgrade["reason"] ?? "?")")
            }
        }

        // helper
        if expected == .helper {
            violations += await checkHelperDelivers(status: status)
        }

        // index
        violations += await checkJournalInIndex()

        // resolved signal
        // On the monotonic clock: a scenario that jumps the Mac's wall clock back would
        // otherwise put a signal sent after the connect before it.
        if requireResolvedSignal, let lastConnect = launcher.connectedUptimes.last {
            let sent = replica.monotonicCalls.compactMap { entry -> Double? in
                if case .signalErrorResolved = entry.call { return entry.uptime }
                return nil
            }
            if !sent.contains(where: { $0 >= lastConnect }) {
                violations.append(
                    "resolved signal: no signalErrorResolved after the last connect (uptime \(lastConnect)); sent at uptimes \(sent)")
            }
        }

        // capabilities
        let budget = expectedBudget
        if let cached = capabilityCache.channelBudget(locationID: locationID) {
            if cached != budget {
                violations.append(
                    "capabilities: the cached channel budget is \(cached.concurrentChannels) channel(s), the server allows \(budget.concurrentChannels)")
            }
        } else {
            violations.append("capabilities: there is no trustworthy cached channel budget (missing or suspect)")
        }
        violations += checkCachedProbe()

        // sessions
        violations += checkSessions(budget: budget, tier: expected)
        let peak = host.peakHelpersOnOneConnection
        if peak.count > 1 {
            violations.append(
                "sessions: at one point master \(peak.master) ran \(peak.count) helpers at once")
        }

        // effort
        violations += checkEffort(effort, connected: gate["connected"] as? Bool == true)

        if !host.unrecognisedScripts.isEmpty {
            violations.append(
                "harness: the fake host did not recognise \(host.unrecognisedScripts.count) script(s)")
        }
        return violations
    }

    private func checkHelperDelivers(status: [String: Any]) async -> [String] {
        let helper = status["helper"] as? [String: Any] ?? [:]
        guard helper["state"] as? String == "running" else {
            return ["helper: the helper stream is not running (\(helper["state"] ?? "no stream"): \(helper["reason"] ?? status["note"] ?? "no reason"))"]
        }
        guard host.runningHelperCount == 1 else {
            return ["helper: the server runs \(host.runningHelperCount) helper(s), not one (on masters \(host.helperConnections), live \(host.liveMasters.map(\.ordinal)))"]
        }
        guard let runtime = await manager.startedRuntime(locationID: location.id),
            let set = try? await runtime.currentRootSet()
        else { return ["helper: no runtime"] }
        let watched = set.sweepRoots()
        guard let directory = (watched.shallow + watched.recursive).sorted(by: { $0.count < $1.count }).first
        else { return ["helper: the root set is empty, so nothing on the server is watched"] }

        probeCounter += 1
        let prefix = String(decoding: directory, as: UTF8.self)
        let name = (prefix.isEmpty ? "" : prefix + "/") + "\(Self.probePrefix)\(probeCounter).txt"
        let contents = "probe \(probeCounter)\n"
        let sweepsBefore = host.sweepCount
        let eventsBefore = helper["events"] as? Int ?? 0
        var out: [String] = []
        let saved = maxStep
        maxStep = min(maxStep, Self.deliveryStep)
        defer { maxStep = saved }

        host.writeFile(name, text: contents)
        let arrived = (try? await run(
            until: { [self] in await self.indexRow(name)?.size == Int64(contents.utf8.count) },
            within: 3)) ?? false
        let eventsAfter = (await detectorStatus()["helper"] as? [String: Any])?["events"] as? Int ?? 0
        if !arrived {
            out.append(
                "helper: \(name) was written on the server and was not in the index 3 s later (helper events \(eventsBefore) -> \(eventsAfter))")
        } else {
            if eventsAfter <= eventsBefore {
                out.append("helper: \(name) reached the index without a helper event")
            }
            if host.sweepCount != sweepsBefore {
                out.append("helper: \(name) reached the index through a sweep, not a helper event")
            }
        }
        host.delete(name)
        let gone = (try? await run(
            until: { [self] in await self.indexRow(name) == nil }, within: 3)) ?? false
        if arrived, !gone {
            out.append("helper: \(name) was deleted on the server and was still in the index 3 s later")
        }
        return out
    }

    /// Every path the scenario changed on the server, compared with the index wherever
    /// the agent watches the directory it is in.
    private func checkJournalInIndex() async -> [String] {
        guard let runtime = await manager.startedRuntime(locationID: location.id),
            let set = try? await runtime.currentRootSet()
        else { return ["index: no runtime"] }
        let roots = set.sweepRoots()
        // What the helper watches: an exclusion prunes the walk of the recursive root it
        // sits in, so a path whose directory is at or under one is seen only through a
        // root of its own (`RootSet::prunes` in `helper/src/paths.rs`).
        func isWatched(_ path: String) -> Bool {
            let bytes = Data(path.utf8)
            let parent = bytes.lastIndex(of: 0x2F).map { Data(bytes[bytes.startIndex ..< $0]) } ?? Data()
            if roots.shallow.contains(parent) { return true }
            // A root's own deletion is seen wherever its parent is: through the parent's
            // watch, or through the root's own watch or the sweep's `gone` record.
            if roots.shallow.contains(bytes) || roots.recursive.contains(bytes) { return true }
            return roots.recursive.contains { root in
                let under = root.isEmpty || bytes == root || RootSet.isStrictlyUnder(bytes, root: root)
                let pruned = set.exclusions.contains { exclusion in
                    RootSet.isStrictlyUnder(exclusion, root: root)
                        && (parent == exclusion || RootSet.isStrictlyUnder(parent, root: exclusion))
                }
                return under && !pruned
            }
        }
        var paths: [String] = []
        for entry in host.journal.dropFirst(journalStart) {
            for path in [entry.path] + (entry.from.map { [$0] } ?? [])
            where !path.contains(Self.probePrefix) && !path.hasPrefix("/") && !paths.contains(path) {
                paths.append(path)
            }
        }
        var out: [String] = []
        for path in paths where isWatched(path) {
            let node = host.node(path)
            let row = await indexRow(path)
            switch (node, row) {
            case (nil, nil):
                continue
            case (nil, .some):
                out.append("index: \(path) is gone from the server and still in the index")
            case (.some, nil):
                out.append("index: \(path) is on the server and not in the index")
            case let (.some(node), .some(row)):
                if node.type == .file,
                    row.size != Int64(node.contents.count) || row.mtime != node.mtime
                {
                    out.append(
                        "index: \(path) is \(node.contents.count) bytes at \(node.mtime) on the server and \(row.size) bytes at \(row.mtime) in the index")
                }
            }
        }
        return out
    }

    private func checkCachedProbe() -> [String] {
        guard let cached = capabilityCache.probe(locationID: location.id)?.probe else {
            return ["capabilities: capabilities.json holds no probe"]
        }
        let profile = host.profile
        var out: [String] = []
        if cached.hasShellAccess != profile.hasShellAccess {
            out.append(
                "capabilities: capabilities.json says shell access \(cached.hasShellAccess) (\(cached.failure)), the server says \(profile.hasShellAccess)")
        }
        guard profile.hasShellAccess, host.maxSessions >= 2 else { return out }
        if cached.uname != profile.unameSM {
            out.append("capabilities: capabilities.json says uname '\(cached.uname)', the server says '\(profile.unameSM)'")
        }
        let wantCache = host.cacheDirectoryState == .exec ? host.cacheDirectory : ""
        if cached.cacheDirectory != wantCache {
            out.append(
                "capabilities: capabilities.json says the cache directory is '\(cached.cacheDirectory)' (\(cached.cacheNote)), the server's is '\(wantCache)'")
        }
        if cached.findTakesCmin != profile.findFlavour.takesCmin {
            out.append("capabilities: capabilities.json says -cmin \(cached.findTakesCmin), the server's find says \(profile.findFlavour.takesCmin)")
        }
        return out
    }

    private func checkSessions(budget: ChannelBudget, tier: ChangeDetectionLadder.Tier) -> [String] {
        let live = host.liveMasters
        var out: [String] = []
        if live.count != 1 {
            out.append("sessions: the server holds \(live.count) live connection(s), not one")
        }
        for master in live {
            let counts = master.sessionCounts
            let wantSFTP = budget.hasBulkChannel ? 2 : 1
            let wantExec = tier == .helper ? 1 : 0
            if counts.sftp != wantSFTP || counts.exec != wantExec {
                out.append(
                    "sessions: connection \(master.ordinal) holds \(counts.sftp) SFTP and \(counts.exec) exec session(s) \(master.openExecKinds.map(\.rawValue)), not \(wantSFTP) and \(wantExec)")
            }
        }
        return out
    }

    private func checkEffort(_ effort: Effort, connected: Bool) -> [String] {
        let attempts = host.attempts
        var out: [String] = []
        let (worst, worstAt) = Self.busiestMinute(
            attempts.filter { $0.serverAt >= (effort.since ?? -.infinity) })
        if worst > effort.attemptsPerMinute {
            out.append(
                "effort: \(worst) connect attempts in the minute from \(worstAt), more than \(effort.attemptsPerMinute)")
        }
        if connected, let last = attempts.lastIndex(where: \.succeeded), last != attempts.count - 1 {
            out.append(
                "effort: \(attempts.count - 1 - last) connect attempt(s) after the connection came up")
        }
        if unsettledSteps > 0 {
            out.append("effort: \(unsettledSteps) step(s) never settled: something is busy without waiting on the clock")
        }
        return out
    }

    /// The most attempts any 60 s of server time holds, and where that minute starts.
    public static func busiestMinute(_ attempts: [FakeRemoteHost.Attempt]) -> (count: Int, at: Double) {
        let sorted = attempts.sorted { $0.serverAt < $1.serverAt }
        var worst = 0
        var worstAt = 0.0
        for (index, attempt) in sorted.enumerated() {
            let inWindow = sorted[index...].prefix { $0.serverAt < attempt.serverAt + 60 }.count
            if inWindow > worst { worst = inWindow; worstAt = attempt.serverAt }
        }
        return (worst, worstAt)
    }

    // MARK: Files

    /// Where the group container and the helper fixture live: `/dev/shm` where there is
    /// one. The agent writes `capabilities.json`, `config.json` and the index
    /// synchronously, and on a busy disk one of those writes can take 80 ms - work
    /// `settle()` cannot see, during which the clock would run on for a dozen steps and
    /// fire deadlines the agent never really missed. On tmpfs the same write takes a
    /// tenth of a millisecond.
    public static var scratchDirectory: URL {
        let shm = URL(fileURLWithPath: "/dev/shm", isDirectory: true)
        if FileManager.default.isWritableFile(atPath: shm.path) { return shm }
        return FileManager.default.temporaryDirectory
    }

    // MARK: The helper fixture

    /// A manifest and one binary for `target`, in a directory of their own. The bytes are
    /// not a program; the fake host recognises them by their digest and runs them as the
    /// helper.
    public static func helperFixture(target: HelperTarget, version: String = "0.1.0") throws
        -> (directory: URL, binary: HelperManifest.Binary, bytes: Data, version: String)
    {
        let directory = scratchDirectory
            .appendingPathComponent("sshdrive-resilience-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var bytes = Data("#!fake sshdrive-helper \(version) \(target.os)/\(target.arch)\n".utf8)
        var state: UInt32 = 0x1234_5678
        for _ in 0 ..< 4096 {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        let file = "sshdrive-helper-\(version)-\(target.os)-\(target.arch)"
        try bytes.write(to: directory.appendingPathComponent(file))
        let binary = HelperManifest.Binary(
            os: target.os, arch: target.arch, file: file, sha256: SHA256Digest.hex(bytes),
            size: Int64(bytes.count))
        let manifest = HelperManifest(version: version, binaries: [binary])
        try JSONEncoder().encode(manifest).write(
            to: directory.appendingPathComponent(HelperManifest.fileName))
        return (directory, binary, bytes, version)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?
    func set(_ result: Result<T, Error>) { lock.withLock { stored = result } }
    var value: Result<T, Error>? { lock.withLock { stored } }
    var isSet: Bool { value != nil }
}
