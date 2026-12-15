import Foundation
import AgentCore
import Config
import Index
import SFTP
import SSHProcess
import XPCProtocols
import Logging
import ProviderCore

/// Owns the File Provider domain lifecycle and the per-location runtimes.
///
/// The agent changes domain state through NSFileProviderManager, and so does the
/// extension in one case: it calls `disconnect(reason:)` on its own domain when it cannot
/// reach the agent, and `reconnect()` when it next can (docs/design/extension.md). The
/// agent disconnects a domain whose location has stopped on something only the user can
/// end, and reconnects any domain the system holds disconnected once that no longer holds
/// (`settleDomainConnection`, docs/design/offline.md).
public actor DomainManager {
    /// The process-wide one, set by `AgentRuntimeBootstrap.install` from `main.swift`. It exists
    /// because the XPC command layer is reached from an object per connection and has
    /// nothing else to hold; every runtime, detector, evictor and gate carries the
    /// environment it was made with instead, which is what lets a scenario run two agents
    /// in one process.
    nonisolated(unsafe) public static var shared = DomainManager(
        environment: AgentEnvironment.unconfigured)

    /// Every seam this agent was built with (docs/design/testing.md).
    public let environment: AgentEnvironment
    /// The keychain and the askpass broker (docs/design/secrets.md).
    public let secrets: AgentSecrets

    /// config.json, reached through a serial queue of its own. Nothing that blocks on a
    /// file ever runs on this actor's executor: see `ConfigAccess`.
    private let config: ConfigAccess?
    private var runtimes: [String: LocationRuntime] = [:]
    /// The circuit breaker and reconnection, one per `.sftp` location. Held here rather
    /// than inside the runtime because sleep, wake, a path change and a screen unlock all
    /// arrive for every location at once and none of them wants the index actor.
    private var gates: [String: ConnectionGate] = [:]
    /// The network path as the last change reported it, and that change's number. A gate
    /// built later starts from the first; the second is how a path change that was
    /// overtaken while it awaited a gate knows to stop (`networkPathChanged`).
    private var networkPathAvailable = true
    private var networkPathGeneration = 0
    /// Change detection, one per location. Held here rather than inside the runtime
    /// because a cycle must never queue behind an `item(for:)` fallback or a three-minute
    /// sweep of a large tree.
    private var detectors: [String: ChangeDetector] = [:]
    /// The TTL eviction loop, one per location. Held here for the same reason as the
    /// detector: an eviction pass makes a File Provider call per file and must never queue
    /// behind the index.
    private var evictors: [String: CacheEvictor] = [:]
    /// A location whose runtime is being started, so a second caller waits for the same
    /// start rather than building a second gate and runtime, and the gate's connected hook
    /// - which can fire while `start()` is still connecting - waits until the runtime and
    /// the detector both exist.
    private var starting: [String: Task<LocationRuntime, Error>] = [:]
    /// Why a location's last start failed, until a start succeeds or the runtime is
    /// dropped. A location that did not start has no runtime to say so, and it is not
    /// idle: the next request or command naming it starts it again.
    private var startFailures: [String: String] = [:]
    /// The reconnect sequence running or queued per location: each one waits for the one
    /// before it (`ReconnectSequence`).
    private var sequences: [String: Task<Void, Never>] = [:]
    /// The end of a reconcile walk and `sshdrive debug reconcile --force`'s hold, running or
    /// queued per location: each waits for the one before it (`inReconcileTurn`).
    private var reconcileTurns: [String: Task<Void, Never>] = [:]
    /// Budget re-checks in a row that came back inconclusive on a master that was still
    /// running, per location, for the connection `generation` names.
    private var inconclusiveBudgetRechecks: [String: (generation: Int, count: Int)] = [:]

    /// The re-check of a connection that came up with an unanswered server probe or an
    /// inconclusive channel budget, one per location and per connection.
    private var rechecks: [String: Task<Void, Never>] = [:]
    /// The sentence each domain this agent disconnected was given, for as long as the
    /// agent believes the system still holds it disconnected (`settleDomainConnection`).
    private var disconnectReasons: [String: String] = [:]
    /// The locations whose domain connection is being settled, and those asked again while
    /// it was: one settle runs at a time per location, and the last request is always
    /// answered from the state after it.
    private var settling: Set<String> = []
    private var settleAgain: [String: Bool] = [:]
    private var started = false

    /// The agent's own look at its clocks, for a sleep no power message announced, and the
    /// timer that takes it (`WakeWatch`). Both exist once the system observers do.
    private var wakeWatch: WakeWatch?
    private var wakeWatchTimer: Task<Void, Never>?
    /// The look at the system's domains that lifts a disconnect the agent did not make
    /// (`lookAtTheDomains`), started with the system observers.
    private var domainLookTimer: Task<Void, Never>?
    /// How often the wake path has run, and the last time it did and why, for
    /// `sshdrive debug power`.
    private var wakePathRuns = 0
    private var lastWake: (trigger: String, at: Double)?

    public init(
        environment: AgentEnvironment, secrets: AgentSecrets? = nil,
        config: ConfigAccess? = nil
    ) {
        self.environment = environment
        self.secrets = secrets
            ?? AgentSecrets(
                store: environment.secrets,
                askpassPath: AskpassEnvironment.askpassPath(
                    forExecutableAt: environment.bundle.executableURL))
        self.config = config ?? (try? ConfigAccess(container: environment.container))
    }

    /// Loads config.json and brings up a runtime, and a domain, for every mounted
    /// location. Called once, when the launchd-started agent comes up.
    public func start() async {
        guard !started else { return }
        started = true
        guard let config else {
            Log.agent.error("no app group container; the agent cannot serve any location")
            return
        }
        // Sleep and wake, the network path gate, and the screen-unlock re-arm. Started
        // before any location, so a wake landing during the first connect is not missed.
        installSystemObservers()

        // Orphans are not adopted. A master left behind by a crashed agent still owns
        // its socket, and `ControlMaster=yes` against an existing socket disables
        // multiplexing, so later mux clients would attach to the orphan.
        let swept = ControlSocket.sweepOrphans(
            environment: await AgentSSHEnvironment.shared.environment(),
            in: environment.controlSocketDirectory)
        if !swept.isEmpty {
            Log.ssh.notice("swept \(swept.count, privacy: .public) orphaned control socket(s)")
        }
        // A master whose socket is already gone leaves the sweep above nothing to iterate
        // over, so the command line is the other way in. Nothing of ours is connected yet.
        let strays = ControlSocket.killStrayMasters(in: environment.controlSocketDirectory)
        if !strays.isEmpty {
            Log.ssh.notice("killed \(strays.count, privacy: .public) stray ssh master(s) at start")
        }
        await startLocations(config)
    }

    /// The config walk of `start()`: clears the domains no location owns, then brings up a
    /// runtime and a domain for every mounted location. Separate so a harness can run it
    /// without the login-shell snapshot and the orphan sweep, which reach the real Mac.
    public func startLocations(_ config: ConfigAccess) async {
        do {
            let file = try await config.load()
            await removeStrandedDomains(keeping: file.locations)
            await removeStrandedIndexDirectories(config)
            for location in file.locations where location.mounted {
                do {
                    let started = try await runtime(for: location, walksOwedReconcile: false)
                    try await addDomain(for: location)
                    // A domain whose working set answered `.serverUnreachable` often
                    // enough is left throttled by fileproviderd, and a signalled
                    // enumerator is re-scheduled rather than un-throttled: only
                    // `signalErrorResolved` clears it. The agent starting is the one
                    // moment it can be cleared for a domain whose extension has not been
                    // able to run a successful enumeration to clear it itself.
                    await signalErrorResolved(locationID: location.id)
                    // The replica walk needs the domain to exist before
                    // `getUserVisibleURL` and `getIdentifierForUserVisibleFile(at:)` can
                    // answer, so it runs here rather than inside `start()`. It clears
                    // `meta.reconciling`, which lifts the extension's stall.
                    await finishReconcile(started, locationID: location.id)
                } catch {
                    Log.agent.error(
                        "cannot start location \(location.id, privacy: .public): \(error, privacy: .public)")
                }
            }
            Log.agent.notice("agent ready with \(file.locations.count) location(s)")
        } catch {
            // The file is there and could not be read: a permission refusal, a file cut
            // short, or a schema from a newer build after a downgrade. None of that says the
            // locations are gone, and removing their domains would take the replica and
            // every pending upload with them, so every domain is left in place. A missing
            // file never reaches here: `load()` answers it with a fresh, empty config, and
            // the stranded-domain pass above then removes every domain of ours - which is
            // the `brew zap` case (docs/design/packaging.md).
            Log.agent.error(
                "cannot read config.json; every File Provider domain is left in place: \(error, privacy: .public)")
        }
    }

    /// On its first launch the app removes every domain whose identifier is not in
    /// `config.json`, and every domain of ours when the container is gone too.
    ///
    /// `zap` runs after Homebrew has already deleted the app, so by then there is no
    /// `sshdrive` and no provider left to call `NSFileProviderManager.remove(domain)`, and
    /// domain removal cannot be automated from the cask at all. This is where that debt is
    /// paid: the next install's first start clears whatever the last uninstall stranded.
    ///
    /// `NSFileProviderManager.domains()` only ever returns our own provider's domains, so
    /// nothing here can reach another app's.
    private func removeStrandedDomains(keeping locations: [Location]) async {
        let known = Set(locations.map(\.id))
        let replica = environment.replica
        guard let domains = try? await Deadline.run("listing the File Provider domains", clock: environment.clock, {
            try await replica.domains()
        }) else { return }
        for domain in domains where !known.contains(domain.identifier) {
            do {
                try await Deadline.run("removing a stranded File Provider domain", clock: environment.clock) {
                    _ = try await replica.removeDomain(domain, mode: .removeAll)
                }
                Log.agent.notice(
                    "removed stranded domain \(domain.identifier, privacy: .public) (\(domain.displayName, privacy: .public)): no such location in config.json"
                )
            } catch {
                Log.agent.error(
                    "could not remove stranded domain \(domain.identifier, privacy: .public): \(error, privacy: .public)"
                )
            }
        }
    }

    /// Deletes each `domains/<id>` directory whose id no location in `config.json` has: the
    /// index, its backup and the per-location state files of a location that is gone.
    /// `remove --keep-files` leaves its directory behind, and so does a removal the agent
    /// never saw, such as a stranded domain cleared by the pass above.
    ///
    /// The listing and the deletes run on the config queue, after the read and before any
    /// later save. Every path that creates one of these directories (`add`, `set`, `mount`)
    /// saves its location first, so a directory created concurrently belongs to a location
    /// this pass already sees. Only names that parse as a UUID are touched, because a
    /// location id is one and the container is not ours alone to tidy.
    private func removeStrandedIndexDirectories(_ config: ConfigAccess) async {
        guard let parent = try? environment.container.domainsURL() else { return }
        let removed: [String]
        do {
            removed = try await config.withLoaded { file in
                let known = Set(file.locations.map { $0.id.uppercased() })
                let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
                var removed: [String] = []
                for name in names where UUID(uuidString: name) != nil && !known.contains(name.uppercased()) {
                    if (try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))) != nil {
                        removed.append(name)
                    }
                }
                return removed.sorted()
            }
        } catch {
            return
        }
        for name in removed {
            Log.agent.notice(
                "removed the index directory of \(name, privacy: .public): no such location in config.json")
        }
    }

    /// Sleep and wake, the network path gate, and the screen-unlock re-arm, all pointed
    /// at this agent, and the agent's own two looks: at its clocks, and at the system's
    /// domains.
    ///
    /// Named and separate because it is the whole of the wiring between the three system
    /// observers and the three handlers, and because a harness installs it without paying
    /// for the rest of `start()` - the login-shell snapshot, the orphan sweep and the
    /// config walk (docs/design/testing.md).
    public func installSystemObservers() {
        environment.power.start(
            willSleep: { [weak self] in await self?.willSleep() },
            didWake: { [weak self] in await self?.poweredOn() })
        environment.network.start(
            changed: { [weak self] available in
                await self?.networkPathChanged(available: available)
            })
        environment.screenLock.start(
            unlocked: { [weak self] in await self?.screenUnlocked() },
            locked: {})
        startWakeWatch()
        startDomainLook()
    }

    public func configuration() async throws -> ConfigFile {
        guard let config else { throw GroupContainer.ContainerError.unavailable }
        return try await config.load()
    }

    public func location(named name: String) async throws -> Location {
        guard let config else { throw GroupContainer.ContainerError.unavailable }
        let location = try await config.location(named: name)
        // A touch, for the change-detection cadence: a File Provider request that was not
        // a system request, **or a CLI command naming it**. Every user-facing command
        // resolves through here, so this is the one place that rule needs to live. It
        // matters more than it looks: a folder is enumerated once ever, so a user watching
        // a mount from a terminal produces no File Provider traffic at all, and without
        // this the location would sit at the ten-minute cadence while someone was plainly
        // working on it.
        await detectors[location.id]?.noteTouch()
        await gates[location.id]?.noteUserAtTerminal()
        return location
    }

    /// The identifier of the location `name` resolves to, without the touch
    /// `location(named:)` makes, or nil when it names none.
    public func locationID(named name: String) async -> String? {
        try? await config?.location(named: name).id
    }

    /// A CLI command is someone at the Mac: for a while, a call it makes may connect a
    /// location that depends on a key agent with the screen locked. `location(named:)`
    /// does this for every command naming an existing location; `add`, and a command that
    /// starts the runtime it named, call it once the gate exists.
    public func noteUserAtTerminal(locationID: String) async {
        await gates[locationID]?.noteUserAtTerminal()
    }

    @discardableResult
    public func mutateConfiguration(_ body: @escaping (inout ConfigFile) throws -> Void) async throws
        -> ConfigFile
    {
        guard let config else { throw GroupContainer.ContainerError.unavailable }
        return try await config.mutate(body)
    }

    /// The runtime for a location, started on first use. Concurrent callers share one
    /// start.
    ///
    /// A start that leaves the replica walk owed runs the walk once the runtime is up, in a
    /// task of its own, for a mounted location: one whose start at launch failed and that a
    /// request or a command then started, say. Until the walk has run, every request for
    /// the location is refused. The launch (`startLocations`) and `mount` pass
    /// `walksOwedReconcile: false`, because they add the domain before the walk.
    public func runtime(
        for location: Location, walksOwedReconcile: Bool = true
    ) async throws -> LocationRuntime {
        if let existing = runtimes[location.id] { return existing }
        if let pending = starting[location.id] { return try await pending.value }
        let task = Task { try await self.startRuntime(for: location) }
        starting[location.id] = task
        let runtime: LocationRuntime
        do {
            runtime = try await task.value
            starting[location.id] = nil
            startFailures[location.id] = nil
        } catch {
            starting[location.id] = nil
            startFailures[location.id] = error.localizedDescription
            throw error
        }
        if walksOwedReconcile, location.mounted, await runtime.isReconciling {
            finishReconcileLater(runtime, locationID: location.id)
        }
        return runtime
    }

    /// The walk a start left owed, in a task of its own, for a location whose domain
    /// exists: `mount` asks for it once `addDomain` has returned.
    public func finishReconcileLater(_ runtime: LocationRuntime, locationID: String) {
        Task { await self.finishReconcileAfterLateStart(runtime, locationID: locationID) }
    }

    /// The walk a start outside the launch left owed, then the signal that has the system
    /// retry what it was refused while the location was down or walking.
    private func finishReconcileAfterLateStart(
        _ runtime: LocationRuntime, locationID: String
    ) async {
        guard await finishReconcile(runtime, locationID: locationID) != nil else { return }
        await signalErrorResolved(locationID: locationID)
    }

    private func startRuntime(for location: Location) async throws -> LocationRuntime {
        try environment.container.createDomainDirectory(locationID: location.id)
        let transport: any SFTPTransport
        var startedGate: ConnectionGate?
        // The `<mac8>` in an upload temp file's name: the first eight hex digits of the
        // identifier minted once per install, so every temp file says which Mac made it.
        let macID = String(((try? await config?.load())??.macID ?? "00000000").prefix(8))
        var connectionGate: ConnectionGate?
        switch location.backend {
        case .fake:
            transport = FakeTransport(root: location.remotePath ?? "/srv/fake")
        case .sftp:
            // The breaker, not the connection, is what a location is made of. The gate
            // holds the `SSHBackedTransport` when there is one and answers every call
            // while there is not, so a location whose server is down still mounts, still
            // serves the replica and still queues writes (docs/design/offline.md).
            let gate = ConnectionGate(
                location: location,
                askpassPath: secrets.askpassPath,
                askpass: secrets.broker,
                uploadTag: macID,
                environment: environment,
                networkPathAvailable: networkPathAvailable)
            gates[location.id] = gate
            startedGate = gate
            await gate.setOnConnected { [weak self] id, connected in
                await self?.connectionCameUp(locationID: id, connected: connected)
            }
            await gate.setOnDisconnected { [weak self] id, reason in
                Log.agent.notice(
                    "\(id, privacy: .public) is offline: \(reason, privacy: .public)")
                // The helper's exec channel went with the master. Letting the stream find
                // out for itself leaves a dead channel held until its next read or ping,
                // and `status` claiming a tier that is not running.
                await self?.connectionWentAway(locationID: id, reason: reason)
            }
            await gate.setOnStopChanged { [weak self] id in
                await self?.settleDomainConnection(locationID: id)
            }
            transport = ReconnectingTransport(gate: gate, locationID: location.id)
            connectionGate = gate
        }
        let runtime: LocationRuntime
        do {
            runtime = try LocationRuntime(
                location: location,
                transport: transport,
                indexURL: try environment.container.indexURL(locationID: location.id),
                backupURL: try environment.container.indexBackupURL(locationID: location.id),
                macID: macID,
                environment: environment)
            // Before the first attempt, which `start()` makes: the root is checked against
            // the index's record on every connection, and recorded by the first
            // (`RootCheck`).
            await connectionGate?.setRootCheck { [weak runtime] resolved in
                guard let runtime else { throw SFTPError.noConnection }
                return try await runtime.checkRoot(resolved)
            }
            try await runtime.start()
        } catch {
            // A location that did not start leaves no gate behind to answer a wake or a
            // path change with a connection nothing uses: the next start makes its own.
            if let gate = startedGate, gates[location.id] === gate {
                gates[location.id] = nil
                await gate.shutdown()
            }
            // The next request is what starts it again, and a domain someone else left
            // disconnected - the extension while no agent answered, an agent that was
            // killed - has every request answered by the system, so it is reconnected
            // here as a start that succeeds would.
            await settleDomainConnection(locationID: location.id, askingTheSystem: true)
            throw error
        }
        runtimes[location.id] = runtime

        // Change detection starts with the location and runs whether or not the server is
        // reachable: the first cycle after a reconnect is the full sweep that catches
        // everything done while we were away.
        let detector = ChangeDetector(
            locationID: location.id, runtime: runtime, location: location,
            capabilities: await DomainManager.capabilities(of: runtime, location: location),
            environment: environment)
        detectors[location.id] = detector
        await runtime.setWatchTier(await detector.currentTier().rawValue)
        // A location that starts with `meta.reconciling` set owes the walk, which runs
        // after `add(domain)`. Its change detection is held from the first cycle until the
        // walk has cleared the flag (`finishReconcile`).
        if await runtime.isReconciling { await detector.holdForReconcile() }
        await detector.start()

        // The eviction loop runs on a timer of its own, from the moment the location is
        // up. A `cacheTTL` of `never` still starts it; the pass then decides nothing and
        // costs one enumeration every five minutes, which is what makes
        // `sshdrive set <name> cache-ttl` take effect without a restart.
        let evictor = CacheEvictor(
            locationID: location.id, runtime: runtime, ttl: location.cacheTTL,
            environment: environment)
        evictors[location.id] = evictor
        await evictor.start()

        // The index's own upkeep: the anchors pruned now and once a day after that
        // (docs/design/item-index.md).
        await runtime.startIndexUpkeep()

        // The system may hold the domain disconnected: by the agent before this one, by
        // this one before a `set` replaced the runtime, or by the extension while no agent
        // answered. The new gate has no stop until its first attempt fails, so the domain
        // is made to agree with the gate here (`settleDomainConnection`).
        await settleDomainConnection(locationID: location.id, askingTheSystem: true)
        return runtime
    }

    public func evictor(locationID: String) -> CacheEvictor? { evictors[locationID] }

    /// `sshdrive set <name> cache-ttl <value>`, applied to the running eviction loop.
    public func applyCacheTTL(locationID: String, ttl: CacheTTL) async {
        await evictors[locationID]?.setTTL(ttl)
    }

    /// What the change-detection ladder decides on: whether there is an exec channel at
    /// all, what `find` the probe found there, and whether the server looks able to run
    /// the helper.
    ///
    /// "Looks able" is the honest word. `auto` "tries the tiers from the top", so the
    /// helper is offered whenever the probe leaves it possible - a supported `uname`, a
    /// writable executable directory, a channel that can be held open, a binary in this
    /// build - and the deployment is what refutes it, with the real sentence, on the first
    /// cycle. Deciding it here from the probe alone would either refuse servers that work
    /// or claim the tier before anything had been uploaded.
    public static func capabilities(of runtime: LocationRuntime, location: Location) async
        -> ChangeDetectionLadder.ServerCapabilities
    {
        let probe = await runtime.probeForSweep()
        let exec = await runtime.allowsExecChannel() && (probe?.hasShellAccess ?? false)
        var capabilities = ChangeDetectionLadder.ServerCapabilities(
            hasExecChannel: exec,
            hasFind: exec && !(probe?.findFlavour ?? "").isEmpty,
            takesCmin: probe?.findTakesCmin ?? false,
            takesPrintf: probe?.findTakesPrintf ?? false,
            helperAvailable: false,
            helperEnabledForLocation: location.helper,
            serverProbed: probe != nil)
        guard exec, let probe else { return capabilities }
        let persistent = await runtime.allowsPersistentExecChannel()
        guard persistent else {
            capabilities.helperBlockReason =
                "the server will not give the helper a channel of its own (MaxSessions 2)"
            return capabilities
        }
        guard !probe.cacheDirectory.isEmpty else {
            capabilities.helperBlockReason =
                probe.cacheNote.isEmpty ? "no writable directory for helper" : probe.cacheNote
            return capabilities
        }
        guard let manifest = HelperDeployer.manifest() else {
            capabilities.helperBlockReason = "this build ships no helper binaries"
            return capabilities
        }
        guard manifest.binary(forUname: probe.uname) != nil else {
            capabilities.helperBlockReason =
                "helper unsupported: \(probe.uname.isEmpty ? "unknown" : probe.uname)"
            return capabilities
        }
        capabilities.helperAvailable = true
        return capabilities
    }

    public func detector(locationID: String) -> ChangeDetector? { detectors[locationID] }

    /// The reconcile walk a location owes, and what follows it: the working set is
    /// signalled so the system asks again for what it was refused, and change detection,
    /// held for the walk, runs one full sweep at once. Nil when no walk was owed. A walk
    /// that could not clear `meta.reconciling` leaves change detection held, as it leaves
    /// every request refused.
    @discardableResult
    public func finishReconcile(
        _ runtime: LocationRuntime, locationID: String
    ) async -> [String: Any]? {
        guard let report = await runtime.finishReconcileIfOwed() else { return nil }
        Log.agent.notice(
            "\(locationID, privacy: .public): reconciled against the replica: \(String(describing: report), privacy: .public)"
        )
        await signalWorkingSet(locationID: locationID)
        let detector = detectors[locationID]
        await inReconcileTurn(locationID: locationID) {
            if !(await runtime.isReconciling) { await detector?.releaseAfterReconcile() }
        }
        return report
    }

    /// `sshdrive debug reconcile --force`: change detection is held, and a cycle already
    /// listing finishes, before the flag goes up, so nothing lists beside the walk. False,
    /// with the flag left as it was, while a walk runs (`markReconciling`): the end of that
    /// walk releases the hold.
    @discardableResult
    public func holdAndMarkReconciling(
        _ runtime: LocationRuntime, locationID: String
    ) async throws -> Bool {
        let detector = detectors[locationID]
        let outcome: Result<Bool, Error> = await inReconcileTurn(locationID: locationID) {
            await detector?.holdForReconcile()
            do {
                return .success(try await runtime.markReconciling())
            } catch {
                // A flag that is still set is a walk's, running or owed, and the end of
                // that walk releases the hold.
                if !(await runtime.isReconciling) { await detector?.releaseAfterReconcile() }
                return .failure(error)
            }
        }
        return try outcome.get()
    }

    /// Runs `body` once every earlier turn of the location has finished. A walk's end reads
    /// the flag and, with no walk owed, releases change detection; `holdAndMarkReconciling`
    /// holds change detection and then sets the flag. Run beside each other, a hold taken
    /// after a walk ended, with the flag set after that walk's end had read it, would be
    /// taken by the walk's release, and the forced walk would run with cycles beside it.
    private func inReconcileTurn<T: Sendable>(
        locationID: String, _ body: @escaping @Sendable () async -> T
    ) async -> T {
        let previous = reconcileTurns[locationID]
        let turn = Task { () -> T in
            await previous?.value
            return await body()
        }
        let finished = Task { _ = await turn.value }
        reconcileTurns[locationID] = finished
        let value = await turn.value
        if reconcileTurns[locationID] == finished { reconcileTurns[locationID] = nil }
        return value
    }

    public func runtime(domainIdentifier: String) async throws -> LocationRuntime {
        if let existing = runtimes[domainIdentifier] { return existing }
        guard let config else { throw GroupContainer.ContainerError.unavailable }
        let file = try await config.load()
        guard let location = file.locations.first(where: { $0.id == domainIdentifier }) else {
            throw SSHDriveAgentError.unknownDomain.asNSError("No location \(domainIdentifier).")
        }
        return try await runtime(for: location)
    }

    /// Every runtime that is already up. A cancel goes to all of them
    /// (docs/design/extension.md) and must never be the thing that connects a location.
    public func startedRuntimes() -> [LocationRuntime] { Array(runtimes.values) }

    /// The runtime for a location **only if it is already up**. `list`, `show` and
    /// `status` use this rather than `runtime(for:)`: a status command that dialled every
    /// server would take a minute on a laptop with no network, and `status --probe` is
    /// the way to ask for a connection on purpose.
    public func startedRuntime(locationID: String) -> LocationRuntime? { runtimes[locationID] }

    /// Why the location's last start failed, when it did and nothing has started it since.
    /// `status` prints it as the location's last error.
    public func startFailure(locationID: String) -> String? { startFailures[locationID] }

    public func gate(locationID: String) -> ConnectionGate? { gates[locationID] }

    /// Whether the location's connection has a recheck scheduled (`startRecheck`). A
    /// dropped connection's goes when `connectionWentAway` runs, from a task the drop does
    /// not wait for, so a scenario that counts the clock's sleepers waits for it to go.
    public func recheckIsScheduled(locationID: String) -> Bool { rechecks[locationID] != nil }

    /// Every gate that is up, for a caller that has to ask all of them something -
    /// whether any location is still running the reconnect sequence, say.
    public func startedGates() -> [ConnectionGate] { Array(gates.values) }

    /// Forgets the canonical root recorded for a location whose runtime is not running, so
    /// its next connection records the root anew (`RootCheck`). `set` calls it when a
    /// change points the location at another server or account and keeps its index: the
    /// same path can resolve somewhere else there. A failure is logged, and the next
    /// connection then stops on the old record, which `set <name> remote-path` clears.
    public func forgetRecordedRoot(locationID: String) {
        guard runtimes[locationID] == nil,
            let url = try? environment.container.indexURL(locationID: locationID),
            FileManager.default.fileExists(atPath: url.path)
        else { return }
        let clock = environment.clock
        do {
            let index = try IndexWriter(path: url.path, clock: { clock.storedTime() })
            try index.setMeta(IndexSchema.MetaKey.remoteRoot, "")
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): could not forget the recorded root: \(error, privacy: .public)"
            )
        }
    }

    public func dropRuntime(locationID: String) async {
        startFailures[locationID] = nil
        rechecks.removeValue(forKey: locationID)?.cancel()
        // Counted against the gate's connection generations, which the next gate numbers
        // from one again: kept, a run of inconclusive re-checks on this gate's first
        // connection would stop the next gate's first connection asking at all.
        inconclusiveBudgetRechecks[locationID] = nil
        // What this agent believed about the domain goes with the gate it came from. The
        // next runtime asks the system (`startRuntime`), and a removed domain has nothing
        // left to settle.
        disconnectReasons[locationID] = nil
        if let detector = detectors.removeValue(forKey: locationID) { await detector.stop() }
        if let evictor = evictors.removeValue(forKey: locationID) { await evictor.stop() }
        if let gate = gates.removeValue(forKey: locationID) { await gate.shutdown() }
        guard let runtime = runtimes.removeValue(forKey: locationID) else { return }
        await runtime.stopIndexUpkeep()
        // `-O exit` on the master and the channel with it, so removing a location does
        // not leave an `ssh` behind.
        await runtime.shutdownTransport()
        await runtime.closeIndex()
    }

    /// Everything this agent started on a server, shut down, before the process exits.
    ///
    /// `sshdrive agent stop` must not reply and exit while a location's `ssh -N` master
    /// is still running: the next start's orphan sweep unlinks the stale socket but has no
    /// pid to kill, so the old `ssh` would hold a connection open for ever against a
    /// socket nothing can reach. `remove` does the same for one location through
    /// `dropRuntime`. The sweep's kill (`ControlSocket.sweepOrphans`) is the other half -
    /// this is the clean exit, that is the crash.
    ///
    /// Runs the locations concurrently, and each `-O exit` is bounded by `Spawn`'s own
    /// timeout, so a server that has stopped answering cannot hold the exit open.
    ///
    /// - Returns: what it took down, so `terminationShutsEveryMasterAndExitsZero` can
    ///   assert from the agent's side that the shutdown reached **every** location and then
    ///   ran the argv sweep - the second master a restarted location can hold, the one with
    ///   no socket at all, is invisible to anything else, and a master whose socket was
    ///   already unlinked cannot be reached by `-O exit`. Counting is all a caller may do
    ///   with it: the kill itself is `ControlSocket`'s, and the orphan-sweep and
    ///   `agent stop` scenarios in Tests/ServerModelTests/MasterScenarios.swift defend it.
    @discardableResult
    public func shutdownAll() async -> ShutdownSummary {
        // A domain this agent disconnected is reconnected before it exits. Left as it is,
        // it would go on showing a reason nobody is acting on, and while the system holds a
        // domain disconnected it starts no extension, so the extension could not say the
        // agent is not running either. The next agent's gate starts with no stop and
        // disconnects it again if its first attempt meets the same refusal.
        for locationID in disconnectReasons.keys.sorted() {
            await reconnectDomain(locationID: locationID, why: "the agent is exiting")
        }
        disconnectReasons.removeAll()
        let detectors = Array(self.detectors.values)
        let evictors = Array(self.evictors.values)
        let gates = Array(self.gates.values)
        let runtimes = Array(self.runtimes.values)
        self.detectors.removeAll()
        self.evictors.removeAll()
        self.gates.removeAll()
        self.runtimes.removeAll()
        for recheck in rechecks.values { recheck.cancel() }
        rechecks.removeAll()
        wakeWatchTimer?.cancel()
        wakeWatchTimer = nil
        domainLookTimer?.cancel()
        domainLookTimer = nil

        await withTaskGroup(of: Void.self) { group in
            for detector in detectors { group.addTask { await detector.stop() } }
            for evictor in evictors { group.addTask { await evictor.stop() } }
            for runtime in runtimes { group.addTask { await runtime.stopIndexUpkeep() } }
        }
        await withTaskGroup(of: Void.self) { group in
            for gate in gates { group.addTask { await gate.shutdown() } }
            for runtime in runtimes { group.addTask { await runtime.shutdownTransport() } }
        }
        for runtime in runtimes { await runtime.closeIndex() }
        // And whatever is left. `SSHMaster.shutdown()` kills the child it spawned, so this
        // finds only masters the agent had lost track of - a restarted location can hold
        // two, and the second has no socket for the sweep to find on the next start. Safe
        // here and only here, because every transport above is down.
        let strays = ControlSocket.killStrayMasters(in: environment.controlSocketDirectory)
        if !strays.isEmpty {
            Log.ssh.notice("killed \(strays.count, privacy: .public) stray ssh master(s) on exit")
        }
        Log.agent.notice(
            "shut down \(runtimes.count, privacy: .public) location(s) before exiting")
        return ShutdownSummary(
            locations: runtimes.count, gates: gates.count, detectors: detectors.count,
            evictors: evictors.count, straySweepRan: true, strayMastersKilled: strays.count)
    }

    /// What one shutdown took down.
    public struct ShutdownSummary: Sendable, Equatable {
        public var locations: Int
        public var gates: Int
        public var detectors: Int
        public var evictors: Int
        /// Whether the argv sweep for stray masters ran at all. It is unconditional and
        /// runs **after** every transport is down, which is the only place it is safe: a
        /// master this agent still means to use looks exactly like a stray one.
        public var straySweepRan: Bool
        public var strayMastersKilled: Int
    }

    // MARK: Sleep and wake, the network path gate, the deadline re-arm

    /// `kIOMessageSystemWillSleep`: `-O exit` on every master before the Mac abandons the
    /// connection. Runs them together, because the acknowledgement the system is waiting
    /// for cannot be serialised behind eight `ssh` shutdowns.
    public func willSleep() async {
        wakeWatch?.willSleep(at: clockReading())
        let all = Array(gates.values)
        await withTaskGroup(of: Void.self) { group in
            for gate in all { group.addTask { await gate.willSleep() } }
        }
    }

    /// `kIOMessageSystemHasPoweredOn`: the wake path, unless a look at the clocks has
    /// already run it for this sleep (`WakeWatch`).
    public func poweredOn() async {
        if var watch = wakeWatch {
            let runs = watch.didWake(at: clockReading())
            wakeWatch = watch
            guard runs else {
                Log.agent.notice(
                    "wake from sleep: the wake path has already run for this sleep, which the clocks saw first")
                return
            }
        }
        await runWakePath(trigger: "wake from sleep")
    }

    /// The wake path, run by hand (`sshdrive debug power did-wake`). It runs whatever the
    /// clocks say, and counts as the run for the sleep they last saw.
    public func didWake(trigger: String) async {
        wakeWatch?.wakePathRan(at: clockReading())
        await runWakePath(trigger: trigger)
    }

    /// The same path a returning network path takes: every gate resets its breaker and
    /// checks or restores its connection - the masters were dropped at the will-sleep
    /// message, if there was one - and every location sweeps.
    private func runWakePath(trigger: String) async {
        wakePathRuns += 1
        lastWake = (trigger, environment.clock.now())
        for gate in gates.values { await gate.didWake(trigger: trigger) }
        // A full sweep on the way back from any outage, so changes made while the Mac was
        // asleep are caught rather than waiting for a file to be touched.
        for detector in detectors.values { await detector.requestFullSweep(reason: trigger) }
    }

    /// Starts the look at the clocks, once. The timer counts sleep, so the look a sleep
    /// made due goes off as soon as the Mac wakes, dark wake included; one on uptime would
    /// still owe the rest of its interval.
    private func startWakeWatch() {
        guard wakeWatchTimer == nil else { return }
        let watch = WakeWatch(at: clockReading())
        wakeWatch = watch
        let clock = environment.clock
        let interval = watch.lookSeconds
        wakeWatchTimer = Task { [weak self] in
            while !Task.isCancelled {
                await clock.sleep(continuousSeconds: interval)
                guard !Task.isCancelled, let self else { return }
                await self.lookAtTheClocks()
            }
        }
    }

    /// One look: a sleep long enough to matter runs the wake path, whether or not a power
    /// message announced it. A dark wake delivers none (measured on macOS 27.2, 2026-12-04).
    private func lookAtTheClocks() async {
        guard var watch = wakeWatch else { return }
        let asleep = watch.look(at: clockReading())
        wakeWatch = watch
        guard let asleep else { return }
        let trigger = "wake from a \(Int(asleep.rounded())) s sleep, seen on the clocks"
        Log.agent.notice("\(trigger, privacy: .public)")
        await runWakePath(trigger: trigger)
    }

    private func clockReading() -> ChangeDetectionLadder.ClockReading {
        ChangeDetectionLadder.ClockReading(
            continuous: environment.clock.continuousTime(), uptime: environment.clock.uptime())
    }

    /// What the wake path has done, for `sshdrive debug power`: how often it ran, how
    /// many sleeps the clocks saw, how many did-wake messages found it already run, and
    /// the last run's trigger and wall-clock time.
    public func wakeReport() -> [String: Any] {
        var report: [String: Any] = [
            "runs": wakePathRuns,
            "sleepsSeenOnClocks": wakeWatch?.sleepsSeen ?? 0,
            "messagesAlreadyAnswered": wakeWatch?.messagesAlreadyAnswered ?? 0,
        ]
        if let lastWake {
            report["lastTrigger"] = lastWake.trigger
            report["lastAt"] = lastWake.at
        }
        return report
    }

    /// `NWPathMonitor` reported a change: every gate learns the path, a lost path drops
    /// every master, and a path that came back reconnects and sweeps.
    ///
    /// Two changes can overlap. Losing the path drops every master, each `-O exit` is a
    /// suspension, and the actor takes the next change in the middle of it. So every gate
    /// records the path before any gate acts on it, and a change stops at its next
    /// suspension once a newer one has started: carrying on would put the older answer
    /// back on every gate after the one it was waiting on, with the Mac's path satisfied
    /// and no further change coming to correct it.
    public func networkPathChanged(available: Bool) async {
        networkPathGeneration += 1
        let generation = networkPathGeneration
        networkPathAvailable = available
        var recorded: [(gate: ConnectionGate, had: Bool)] = []
        for gate in gates.values {
            guard generation == networkPathGeneration else { return }
            recorded.append((gate, await gate.recordNetworkPath(available)))
        }
        for (gate, had) in recorded {
            guard generation == networkPathGeneration else { return }
            await gate.actOnNetworkPath(available, had: had)
        }
        guard available, generation == networkPathGeneration else { return }
        // The poll schedule runs a cycle immediately on network-up.
        for detector in detectors.values {
            await detector.requestFullSweep(reason: "network up")
            await detector.noteTouch()
        }
    }

    /// `com.apple.screenIsUnlocked`: one re-armed attempt per location stopped by the
    /// authentication deadline (docs/design/secrets.md).
    public func screenUnlocked() async {
        for gate in gates.values { await gate.screenUnlocked() }
    }

    /// Every File Provider request that reaches the agent for this domain. The second
    /// re-arm trigger for the authentication deadline, behind the presence test and its
    /// once-a-minute rule, so this is cheap enough to sit on the hot path.
    @discardableResult
    public nonisolated func noteFileProviderRequest(
        domainIdentifier: String, method: String = "request", subject: String = "",
        isSystemRequest: Bool = false
    ) -> CallTiming {
        Task { [self] in await fileProviderRequestArrived(domainIdentifier) }
        // The change-detection cadence rides on the same call: a request that is not the
        // system's own is a touch, and a touched domain is polled every 60 s rather than
        // every 10 minutes.
        noteDomainTouched(domainIdentifier, isSystemRequest: isSystemRequest)
        return CallTiming(domain: domainIdentifier, method: method, subject: subject)
    }

    private func fileProviderRequestArrived(_ domainIdentifier: String) async {
        guard let gate = gates[domainIdentifier] else { return }
        // A disconnected domain's requests are answered by the system and never reach
        // us (measured on macOS 27.2, 2026-12-09), so one that does says the domain
        // is connected after all, and the system is asked again.
        if disconnectReasons[domainIdentifier] != nil {
            await settleDomainConnection(locationID: domainIdentifier, askingTheSystem: true)
        }
        await gate.fileProviderRequestArrived()
    }

    /// The change-detection cadence: every 60 s while the user has touched the domain in
    /// the last 10 minutes (a File Provider request for it that was not a system request,
    /// or a CLI command naming it), every 10 min otherwise. A system request - the eager
    /// download of a pinned subtree, a Spotlight pass - is deliberately not a touch, or a
    /// background index of a large mount would hold every location at the fast cadence.
    public nonisolated func noteDomainTouched(
        _ domainIdentifier: String, isSystemRequest: Bool = false
    ) {
        guard !isSystemRequest else { return }
        Task { [self] in await touch(domainIdentifier) }
    }

    private func touch(_ domainIdentifier: String) async {
        await detectors[domainIdentifier]?.noteTouch()
    }

    /// The extension told us the system's materialized set moved - and it is also the
    /// re-assert net for pins, because a kept file turning dataless without our handler
    /// having run arrives here and nowhere else.
    ///
    /// The enumeration is made once and handed to both: it is the system's own replica
    /// walk and there is no reason to pay for it twice.
    public func materializedItemsChanged(locationID: String) async {
        let identifiers = await environment.replica.materializedIdentifiers(
            locationID: locationID)
        await detectors[locationID]?.materializedChanged(identifiers: identifiers)
        guard let runtime = runtimes[locationID] else { return }
        // A location with no detector still publishes it: `status` is the third reader of
        // this set and the one that must not walk the replica for itself.
        runtime.materialized.record(identifiers, at: environment.clock.continuousTime())
        let reasserted =
            (try? await runtime.reassertKeptItems(materializedIdentifiers: identifiers)) ?? []
        guard !reasserted.isEmpty else { return }
        // The pin is re-asserted, not read as an unpin: the metadata versions have moved,
        // so one working-set signal is what makes the system re-apply the eager policy and
        // fetch the content again (docs/design/pinning.md).
        await signalWorkingSet(locationID: locationID)
    }

    /// The extension handed out a fresh working-set anchor, or a connection came back:
    /// either way one full sweep at once (docs/design/change-detection.md).
    private func connectionWentAway(locationID: String, reason: String) async {
        rechecks.removeValue(forKey: locationID)?.cancel()
        await detectors[locationID]?.connectionWentAway(reason: reason)
    }

    public func requestFullSweep(locationID: String, reason: String) async {
        await detectors[locationID]?.requestFullSweep(reason: reason)
    }

    /// The extension answered `.syncAnchorExpired` and handed the system a fresh anchor
    /// (docs/design/item-index.md, "Pruning and expiry"). Expiry alone is lossy: what
    /// changed between the expired anchor and the fresh one is in no listing the system
    /// will ask for. So it is treated like a reconnect: the detector's next cycle is a full
    /// sweep, and the catch-up walk of the root set runs at once, so the fresh anchor is
    /// never left waiting for the cadence. Every difference becomes an anchor after the
    /// fresh one.
    ///
    /// A change the index already held when its anchor was pruned is no difference, so
    /// after the walk every row the system holds is anchored again
    /// (`LocationRuntime.anchorEveryRow`), whether the walk finished or not: the re-anchor
    /// needs nothing from the server. The working set is signalled for both. A deletion
    /// whose anchor was pruned has no row to anchor, so the mount is walked after that for
    /// every item the index no longer holds, and the working set is signalled again for
    /// what it anchors (`LocationRuntime.anchorItemsWithoutRows`). Answers how many changes
    /// the catch-up walk made.
    ///
    /// Not isolated to this actor, like the XPC call it answers: the walk lists every root,
    /// and nothing on this actor waits for it.
    @discardableResult
    public nonisolated func workingSetAnchorExpired(
        locationID: String, freshAnchor: String
    ) async throws -> Int {
        let runtime = try await runtime(domainIdentifier: locationID)
        await requestFullSweep(locationID: locationID, reason: "working-set anchor expired")
        var failure: Error?
        var changes = 0
        do {
            changes = try await runtime.runCatchUpSweep()
        } catch {
            failure = error
        }
        var reanchored = 0
        do {
            reanchored = try await runtime.anchorEveryRow()
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): could not anchor every row again after an anchor expiry: \(error, privacy: .public)"
            )
            failure = failure ?? error
        }
        Log.agent.notice(
            "\(locationID, privacy: .public): the catch-up sweep after an anchor expiry (fresh anchor \(freshAnchor, privacy: .public)) found \(changes, privacy: .public) change(s); \(reanchored, privacy: .public) row(s) anchored again"
        )
        if changes > 0 || reanchored > 0 { await signalWorkingSet(locationID: locationID) }
        // After the signal, so the rows the system holds are not kept waiting for a walk
        // of the whole mount.
        if await runtime.anchorItemsWithoutRows() > 0 {
            await signalWorkingSet(locationID: locationID)
        }
        if let failure { throw failure }
        return changes
    }

    /// What happens when the network returns, and the only place it lives.
    ///
    /// On success: re-derive the location's identity, channel budget and root row from the
    /// connection that just came up, then tell the system its error is resolved - which is
    /// the cue to retry pending uploads and fetches - and signal the working set.
    /// `signalErrorResolved` is the call that wakes the flush; `signalEnumerator` is sent
    /// either way, since it costs one call and the working set needs it regardless.
    ///
    /// The gate calls this on a task of its own for every connection it brings up, so two
    /// can be in flight at once. Each waits for the one before it, and runs only for as
    /// long as its connection is the gate's (`ReconnectSequence`): a sequence for a
    /// connection that has already gone must not apply that connection's probe or budget
    /// over the next one's.
    private func connectionCameUp(locationID: String, connected: ConnectionGate.Connected) async {
        rechecks.removeValue(forKey: locationID)?.cancel()
        let previous = sequences[locationID]
        let sequence = Task {
            await previous?.value
            await self.runReconnectSequence(locationID: locationID, connected: connected)
        }
        sequences[locationID] = sequence
        await sequence.value
        if sequences[locationID] == sequence { sequences[locationID] = nil }
    }

    private func runReconnectSequence(
        locationID: String, connected: ConnectionGate.Connected
    ) async {
        // The hook can fire while `runtime(for:)` is still inside `start()`, before the
        // runtime and the detector are in their maps; the sequence is for both.
        if let pending = starting[locationID] { _ = try? await pending.value }
        guard let gate = gates[locationID] else { return }
        let suppressed = await gate.suppressRecoverySignals
        if suppressed {
            Log.agent.notice(
                "\(locationID, privacy: .public): recovery signals suppressed by a debug hook")
        }
        // `ReconnectSequence` in `AgentCore` owns the order, and the order is load-bearing:
        // the helper stream runs on an exec channel opened against the master the SFTP
        // channels sit on, so it is re-opened *after* `applyConnection`, and it is
        // re-opened *here* rather than left to the next poll cycle. Left to the poll cycle
        // it costs a reconnected location up to ten minutes with no push detection.
        for step in ReconnectSequence.steps {
            guard ReconnectSequence.mayRun(
                generation: connected.generation, current: await gate.connectionGeneration)
            else {
                Log.agent.notice(
                    "\(locationID, privacy: .public): connection \(connected.generation, privacy: .public) went away before \(step.rawValue, privacy: .public); the next connection's sequence does the rest"
                )
                return
            }
            switch step {
            case .applyConnection:
                guard let runtime = runtimes[locationID],
                    let live = await gate.connection(generation: connected.generation)
                else { continue }
                // The connection `start()` brought up was applied there, in full.
                guard await !runtime.hasApplied(live) else { continue }
                do {
                    try await runtime.applyConnection(live)
                } catch {
                    // The budget and the probe are recorded before anything in there can
                    // fail, so the ladder below still decides on this connection.
                    Log.agent.error(
                        "\(locationID, privacy: .public): could not apply the new connection: \(error, privacy: .public)"
                    )
                }
            case .applyCapabilities:
                guard let runtime = runtimes[locationID], let detector = detectors[locationID]
                else { continue }
                // A server can come back as a different one - a NAS whose busybox replaced
                // a GNU find - so the ladder is re-evaluated from the new probe first.
                await detector.applyCapabilities(
                    await DomainManager.capabilities(of: runtime, location: runtime.location),
                    watchMode: runtime.location.watchMode)
            case .reopenHelperStream:
                guard let detector = detectors[locationID] else { continue }
                // On reconnect after any outage every tier first runs one full sweep so
                // changes made while disconnected are caught, then resumes streaming.
                // Both halves live in `connectionCameUp`.
                await detector.connectionCameUp()
                await runtimes[locationID]?.setWatchTier(await detector.currentTier().rawValue)
            case .reconnectDomain:
                // Not suppressed with the signals: the debug hook exists to tell the two
                // signals apart, and a domain left disconnected under a connection that is
                // up would answer every request itself.
                await settleDomainConnection(locationID: locationID, askingTheSystem: true)
            case .signalErrorResolved:
                guard !suppressed else { continue }
                await signalErrorResolved(locationID: locationID)
                // And `.cannotSynchronize`, which the system never retries on its own,
                // when the pending set lists an operation that may be waiting on one.
                await detectors[locationID]?.connectionResolved()
            case .signalWorkingSet:
                guard !suppressed else { continue }
                await signalWorkingSet(locationID: locationID)
            }
        }
        Log.agent.notice(
            "\(locationID, privacy: .public): connection \(connected.generation, privacy: .public) is applied")
        // A `set <name> helper off` made while the location had no connection owes the
        // removal it could not make, and this connection makes it.
        startOwedHelperRemoval(locationID: locationID, generation: connected.generation)
        // A probe refused a session says the budget on record may be wrong. It is marked
        // suspect for the next connect, and measured again on this one.
        startRecheck(
            locationID: locationID, generation: connected.generation,
            probe: connected.probe.unanswered,
            budget: !connected.budget.conclusive || connected.probe.sessionRefused)
    }

    /// Asks again, on the connection that is up, what it came up without a clear answer
    /// to, and what it answered that keeps the location below its best tier.
    ///
    /// - An unanswered server probe (it stalled, or met a dying channel) and a channel
    ///   budget a probe could not settle are asked again 30 s after the connection came
    ///   up, doubling to 10 minutes, until both are answered or the connection goes
    ///   (docs/design/offline.md).
    /// - Answers that hold the location below the tier its `watchMode` asks for - no
    ///   shell, a `noexec` or unwritable cache directory, an unsupported `uname`, a budget
    ///   with no channel to hold for the helper - are facts about the server that can stop
    ///   being true while the connection stays up. Every
    ///   `ChangeDetectionLadder.permanentRecheckSeconds` the probe runs again, and the
    ///   budget too while it is below unrestricted, and the ladder decides on the result
    ///   (docs/design/change-detection.md).
    ///
    /// The probe is one exec channel; the budget is two SFTP opens, and a clear answer
    /// with room for more channels than the connection holds is the one case that drops
    /// and reconnects it, because a channel cannot be added to a connection that is up.
    ///
    /// The fast schedule is a retry backoff and waits on uptime, like the breaker's. The
    /// 30 minutes are how long a fact about the server is believed, and the server runs on
    /// while the Mac sleeps, so they wait on the clock that counts sleep, as the ladder's
    /// permanent hold does: one connection that stays up through a long sleep asks again
    /// at the wake.
    private func startRecheck(locationID: String, generation: Int, probe: Bool, budget: Bool) {
        rechecks[locationID]?.cancel()
        let clock = environment.clock
        rechecks[locationID] = Task { [weak self] in
            var owed = (probe: probe, budget: budget)
            var attempt = 0
            while !Task.isCancelled {
                if owed.probe || owed.budget {
                    await clock.sleep(seconds: ReconnectSequence.recheckDelay(attempt: attempt))
                    guard !Task.isCancelled, let self else { return }
                    guard let left = await self.recheck(
                        locationID: locationID, generation: generation, owed: owed)
                    else { return }
                    owed = left
                    attempt += 1
                    continue
                }
                await clock.sleep(continuousSeconds: ChangeDetectionLadder.permanentRecheckSeconds)
                guard !Task.isCancelled, let self,
                    let verdict = await self.verdictOwed(locationID: locationID, generation: generation)
                else { return }
                // One pass on the slow schedule. What it cannot settle is asked again in
                // another 30 minutes, not on the fast schedule an unanswered probe gets.
                guard await self.recheck(
                    locationID: locationID, generation: generation, owed: verdict) != nil
                else { return }
            }
        }
    }

    /// What the 30-minute pass asks again on this connection, or nil when the location is
    /// at the tier its `watchMode` asks for (or the connection has gone) and there is
    /// nothing to ask.
    private func verdictOwed(locationID: String, generation: Int) async -> (probe: Bool, budget: Bool)? {
        guard let gate = gates[locationID], let runtime = runtimes[locationID],
            let live = await gate.connection(generation: generation)
        else { return nil }
        let location = runtime.location
        let capabilities = await DomainManager.capabilities(of: runtime, location: location)
        guard DomainManager.serverHoldsTierDown(capabilities, location: location) else { return nil }
        return (
            probe: true,
            budget: live.budget.concurrentChannels < ChannelBudget.unrestricted.concurrentChannels)
    }

    /// Whether the server's answers - the probe and the channel budget - keep the location
    /// below the tier its `watchMode` asks for. The user's own settings and a build with no
    /// helper binaries are not the server's to change, and do not count.
    static func serverHoldsTierDown(
        _ capabilities: ChangeDetectionLadder.ServerCapabilities, location: Location
    ) -> Bool {
        let sweepCanStart = capabilities.hasExecChannel && capabilities.hasFind
        let helperWanted = location.helper && HelperDeployer.manifest() != nil
        let helperCanStart = capabilities.hasExecChannel && capabilities.helperAvailable
        switch location.watchMode {
        case .poll: return false
        case .sweep: return !sweepCanStart
        case .helper: return helperWanted && !helperCanStart
        case .auto: return helperWanted ? !helperCanStart : !sweepCanStart
        }
    }

    /// One re-check. Nil when there is nothing more to do on this connection: it went, or
    /// it is being replaced by one with a bigger budget.
    private func recheck(
        locationID: String, generation: Int, owed: (probe: Bool, budget: Bool)
    ) async -> (probe: Bool, budget: Bool)? {
        guard let gate = gates[locationID], let runtime = runtimes[locationID],
            let live = await gate.connection(generation: generation)
        else { return nil }
        var left = owed
        if left.budget, inconclusiveBudgetRechecks[locationID].map({
            $0.generation == generation
                && $0.count >= ReconnectSequence.inconclusiveBudgetRecheckLimit
        }) == true {
            left.budget = false
        }
        if left.budget {
            if let ssh = live as? SSHBackedTransport {
                if let answer = await ssh.recheckChannelBudget() {
                    inconclusiveBudgetRechecks[locationID] = nil
                    environment.capabilityCache.store(answer, locationID: locationID)
                    left.budget = false
                    switch ReconnectSequence.budgetRecheckAction(
                        current: live.budget.concurrentChannels,
                        found: answer.concurrentChannels,
                        transferInFlight: await runtime.hasTransferInFlight())
                    {
                    case .keep:
                        break
                    case .reconnect:
                        Log.ssh.notice(
                            "\(locationID, privacy: .public): the server has room for \(answer.concurrentChannels, privacy: .public) channels; reconnecting to use them"
                        )
                        await gate.drop(
                            generation: generation,
                            reason: "the channel budget re-check found room for more channels")
                        return nil
                    case .deferReconnect:
                        Log.ssh.notice(
                            "\(locationID, privacy: .public): the server has room for \(answer.concurrentChannels, privacy: .public) channels; a transfer is running, so the reconnect waits for the next re-check"
                        )
                        left.budget = true
                    }
                } else if await live.isMasterAlive() {
                    // Neither opened nor refused, on a master that is still there. A few
                    // of those in a row is wording nobody has seen, and asking again on
                    // this connection will not change it.
                    var misses = inconclusiveBudgetRechecks[locationID]
                    if misses?.generation != generation { misses = (generation, 0) }
                    misses?.count += 1
                    inconclusiveBudgetRechecks[locationID] = misses
                    if let misses, misses.count >= ReconnectSequence.inconclusiveBudgetRecheckLimit {
                        Log.ssh.notice(
                            "\(locationID, privacy: .public): \(misses.count, privacy: .public) channel budget re-checks in a row were inconclusive; not asking again on this connection"
                        )
                        left.budget = false
                    }
                }
            } else {
                left.budget = false
            }
        }
        if left.probe {
            if await runtime.allowsExecChannel() {
                guard await gate.connection(generation: generation) != nil else { return nil }
                if await runtime.rerunServerProbe(on: live) {
                    left.probe = false
                    Log.agent.notice(
                        "\(locationID, privacy: .public): the server probe answered on the re-check")
                    await reapplyCapabilities(locationID: locationID, runtime: runtime)
                } else if environment.capabilityCache.channelBudgetIsSuspect(
                    locationID: locationID)
                {
                    // Refused a session: the budget is measured again on the next pass.
                    left.budget = true
                }
            } else if !left.budget {
                // A clear budget with no exec channel to spare: there is no shell to ask,
                // and that is the answer.
                left.probe = false
            }
        }
        return left
    }

    /// The ladder re-decided on a probe that answered after the connection came up. Only
    /// a change of tier re-opens the stream: an answer that agrees with the one the ladder
    /// already had - from `capabilities.json`, or from the last 30-minute pass - leaves a
    /// running helper, and every hold the ladder keeps, alone.
    private func reapplyCapabilities(locationID: String, runtime: LocationRuntime) async {
        guard let detector = detectors[locationID] else { return }
        let capabilities = await DomainManager.capabilities(of: runtime, location: runtime.location)
        let before = await detector.currentTier()
        await detector.applyCapabilities(capabilities, watchMode: runtime.location.watchMode)
        let after = await detector.currentTier()
        guard before != after else { return }
        await detector.connectionCameUp()
        await runtime.setWatchTier(await detector.currentTier().rawValue)
    }

    /// `NSFileProviderManager.signalErrorResolved(.serverUnreachable)`: the system's cue to
    /// retry the uploads and fetches it queued while we were failing fast.
    public nonisolated func signalErrorResolved(locationID: String) async {
        let replica = environment.replica
        do {
            try await Deadline.run("signalling that serverUnreachable is resolved", clock: environment.clock) {
                try await replica.signalErrorResolved(locationID: locationID)
            }
            Log.agent.notice(
                "signalled errorResolved(serverUnreachable) for \(locationID, privacy: .public)")
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): signalErrorResolved failed: \(error, privacy: .public)")
        }
    }

    // MARK: Disconnecting a domain

    /// Makes the system's view of the domain agree with the location's gate: disconnected,
    /// with the gate's sentence, while the location is stopped on something only the user
    /// can end (`ConnectionGate.disconnectionReason`), and connected otherwise
    /// (docs/design/offline.md).
    ///
    /// The system is asked only when the answer may have moved under the agent - the
    /// agent starting a runtime, an `add(domain)` (which lifts a disconnect), a connection
    /// coming up, a request arriving for a domain the agent disconnected, the agent's look
    /// at the domains finding one in a state the agent did not put it in - or when what the
    /// gate wants differs from what the agent last did. Each failed attempt asks the gate,
    /// and nothing more while the answer stays the same.
    ///
    /// A domain disconnected with another sentence is reconnected first: Finder
    /// keeps drawing the first sentence a domain was disconnected with until it
    /// is reconnected.
    public func settleDomainConnection(locationID: String, askingTheSystem: Bool = false) async {
        if settling.contains(locationID) {
            settleAgain[locationID] = (settleAgain[locationID] ?? false) || askingTheSystem
            return
        }
        settling.insert(locationID)
        var ask = askingTheSystem
        while true {
            await settleOnce(locationID: locationID, askingTheSystem: ask)
            guard let again = settleAgain.removeValue(forKey: locationID) else { break }
            ask = again
        }
        settling.remove(locationID)
    }

    private func settleOnce(locationID: String, askingTheSystem: Bool) async {
        let wanted = await gates[locationID]?.disconnectionReason
        let believed = disconnectReasons[locationID]
        guard askingTheSystem || wanted != believed else { return }
        let replica = environment.replica
        let domains: [ReplicaDomain]
        do {
            domains = try await Deadline.run(
                "listing the File Provider domains", clock: environment.clock
            ) {
                try await replica.domains()
            }
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): cannot read the domain list to settle its connection: \(error, privacy: .public)"
            )
            return
        }
        // No domain yet - the first start of a location, before `add(domain)` - or none
        // any more: the add settles it again.
        guard let domain = domains.first(where: { $0.identifier == locationID }) else {
            disconnectReasons[locationID] = nil
            return
        }
        guard let wanted else {
            disconnectReasons[locationID] = nil
            if domain.isDisconnected {
                await reconnectDomain(locationID: locationID, why: "the location may connect")
            }
            return
        }
        if domain.isDisconnected, believed == wanted { return }
        if domain.isDisconnected {
            await reconnectDomain(locationID: locationID, why: "its reason changed")
        }
        let reason = wanted
        do {
            try await Deadline.run(
                "disconnecting the File Provider domain", clock: environment.clock
            ) {
                try await replica.disconnect(locationID: locationID, reason: reason)
            }
            disconnectReasons[locationID] = reason
            Log.agent.notice(
                "\(locationID, privacy: .public): disconnected the domain: \(reason, privacy: .public)")
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): disconnect(reason:) failed: \(error, privacy: .public)")
        }
    }

    /// How often the agent asks the system for its domains (`lookAtTheDomains`).
    public static let domainLookSeconds: Double = 60

    /// Starts the look at the domains, once. Its timer counts sleep, as the wake watch's
    /// does.
    private func startDomainLook() {
        guard domainLookTimer == nil else { return }
        let clock = environment.clock
        domainLookTimer = Task { [weak self] in
            while !Task.isCancelled {
                await clock.sleep(continuousSeconds: Self.domainLookSeconds)
                guard !Task.isCancelled, let self else { return }
                await self.lookAtTheDomains()
            }
        }
    }

    /// One look at the system's domains, which settles every domain of a running location
    /// the system holds in a state the agent did not put it in.
    ///
    /// The extension disconnects its domain when a call to the agent fails, and nothing
    /// else tells the agent: the system starts no extension for a disconnected domain, so
    /// no request arrives, and a connection that never dropped runs no reconnect sequence.
    /// Such a disconnect is lifted here while the location's gate has no stop that
    /// disconnects; the agent's own is left as it is, and one of the agent's that the
    /// system no longer holds is made again.
    public func lookAtTheDomains() async {
        let replica = environment.replica
        let domains: [ReplicaDomain]
        do {
            domains = try await Deadline.run(
                "listing the File Provider domains", clock: environment.clock
            ) {
                try await replica.domains()
            }
        } catch {
            Log.agent.error(
                "cannot read the domain list to look for a disconnect: \(error, privacy: .public)")
            return
        }
        for domain in domains where gates[domain.identifier] != nil {
            let disconnectedByUs = disconnectReasons[domain.identifier] != nil
            guard domain.isDisconnected != disconnectedByUs else { continue }
            await settleDomainConnection(locationID: domain.identifier, askingTheSystem: true)
        }
    }

    private func reconnectDomain(locationID: String, why: String) async {
        let replica = environment.replica
        do {
            try await Deadline.run(
                "reconnecting the File Provider domain", clock: environment.clock
            ) {
                try await replica.reconnect(locationID: locationID)
            }
            Log.agent.notice(
                "\(locationID, privacy: .public): reconnected the domain: \(why, privacy: .public)")
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): reconnect() failed: \(error, privacy: .public)")
        }
    }

    // MARK: Domains

    /// One domain per location, identified by the location's UUID (docs/design/locations.md).
    ///
    /// The display name is the bare nickname. The system prepends the app name to the
    /// mount directory and to the sidebar label itself, so passing "SSH Drive - nas" would
    /// read as "SSH Drive - SSH Drive - nas".
    public nonisolated func addDomain(
        for location: Location, testingModes: [String] = []
    ) async throws {
        // `testingModes` is only ever set by `sshdrive debug fake add --testing-modes`:
        // `always` skips the user's approval, `interactive` hands the scheduler to
        // `listAvailableTestingOperations`, and the appex's
        // com.apple.developer.fileprovider.testing-mode entitlement is what allows either.
        // A real location never asks for them.
        //
        // The adapter also clears `supportsSyncingTrash`, which defaults to YES: with it
        // the system draws a `.Trash` in the mount, syncs it to the extension, and loops
        // on materializing a container we do not serve; anything that stats `.Trash`, such
        // as `ls -la`, waits on that loop.
        let domain = ReplicaDomain(identifier: location.id, displayName: location.displayName)
        let replica = environment.replica
        do {
            try await Deadline.run("adding the File Provider domain", clock: environment.clock) {
                try await replica.addDomain(domain, testingModes: testingModes)
            }
        } catch {
            // `add(domain)` on an identifier the system already holds is how a location is
            // renamed, and it is also what runs on every start. Both reach fileproviderd
            // while it is re-reading its domain list, and the reply can be lost even though
            // the call landed: `NSCocoaErrorDomain 4099, "The connection to service named
            // com.apple.FileProvider was invalidated"`. Seen during `set nickname` and
            // again on the first location start after an upgrade (2026-09-05). The domain
            // list is the authority, so ask it before believing the error; only a domain
            // that really is not there is a failure.
            let domains = (try? await replica.domains()) ?? []
            guard domains.contains(where: {
                $0.identifier == location.id && $0.displayName == location.displayName
            }) else { throw error }
            Log.agent.notice(
                "add(domain) for \(location.id, privacy: .public) reported \(error.localizedDescription, privacy: .public), but the domain is present as \(location.displayName, privacy: .public)"
            )
            await settleDomainConnection(locationID: location.id, askingTheSystem: true)
            return
        }
        Log.agent.notice(
            "added domain \(location.id, privacy: .public) as \(location.displayName, privacy: .public)")
        // `add(domain)` lifts a disconnect, so a location that is still stopped is
        // disconnected again.
        await settleDomainConnection(locationID: location.id, askingTheSystem: true)
    }

    /// Removes the location's domain. Under `.preserveDownloadedUserData` the answer is
    /// the folder the system moved the downloaded files to, or nil if it kept none.
    @discardableResult
    public nonisolated func removeDomain(
        for location: Location, mode: DomainRemovalMode = .removeAll
    ) async throws -> String? {
        let domain = ReplicaDomain(identifier: location.id, displayName: location.displayName)
        let replica = environment.replica
        let preserved = try await Deadline.run("removing the File Provider domain", clock: environment.clock) {
            try await replica.removeDomain(domain, mode: mode)
        }
        if let preserved {
            Log.agent.notice(
                "removed domain \(location.id, privacy: .public); downloaded files kept at \(preserved, privacy: .public)"
            )
        } else {
            Log.agent.notice("removed domain \(location.id, privacy: .public)")
        }
        return preserved
    }

    /// Tells the system to re-ask for the working set, which is how every change the
    /// agent found reaches Finder (docs/design/change-detection.md).
    public nonisolated func signalWorkingSet(locationID: String) async {
        await signalEnumerator(locationID: locationID, container: .workingSet)
    }

    /// The same call for one container. Reporting a new row through the working set is not
    /// enough to make the system ingest an item whose parent it has never enumerated: a
    /// pin on such a path sits idle until something looks the chain up. Signalling each
    /// new ancestor's own enumerator is how the agent asks for that listing.
    public nonisolated func signalEnumerator(
        locationID: String, container: ProviderItemIdentifier
    ) async {
        let replica = environment.replica
        do {
            try await Deadline.run("signalling an enumerator", clock: environment.clock) {
                try await replica.signalEnumerator(locationID: locationID, container: container)
            }
            // At the default level, and not `debug`: this is the last thing the agent
            // does with a change it found, and when nothing reaches Finder the question
            // is always whether the signal went out at all.
            Log.agent.notice(
                "\(locationID, privacy: .public): signalled \(container.rawValue, privacy: .public)"
            )
        } catch {
            Log.agent.error(
                "\(locationID, privacy: .public): signalEnumerator failed: \(error, privacy: .public)")
        }
    }

    /// Every domain the system currently has for our provider, as "<name> (<id>)".
    ///
    /// The descriptions rather than the domains themselves, because the whole call runs
    /// under a deadline and `NSFileProviderDomain` is not `Sendable`.
    public func existingDomainDescriptions() async throws -> [String] {
        let replica = environment.replica
        return try await Deadline.run("listing the File Provider domains", clock: environment.clock) {
            try await replica.domains().map { "\($0.displayName) (\($0.identifier))" }
        }
    }
}
