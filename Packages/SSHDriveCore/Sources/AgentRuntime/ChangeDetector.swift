import Foundation
import AgentCore
import Config
import Index
import Logging
import SFTP
import SSHProcess

/// One location's change detection: the poll cadence, the tier ladder, and the cycle that
/// tiers 0 and 1 share (docs/design/change-detection.md).
///
/// Separate from `LocationRuntime` because the runtime is the index's writer and every
/// call on it serialises behind the index; a detector that lived there would put a
/// three-minute sweep of a large tree in front of every `item(for:)` fallback and every
/// fetch. This actor holds the schedule and the tier, calls into the runtime for the parts
/// that touch the index, and holds nothing while it waits.
///
/// The schedule - the cadence, the touch window, the insurance pass, the sweep's timeout
/// backoff - and the ladder's holds are measured on the clock that counts sleep
/// (`AgentClock.continuousTime()`): the time the Mac slept has passed for the server and
/// for the user, and a step of the wall clock, by NTP or by hand, moves none of them. What
/// measures time awake - how long a tier has run, how long a cycle took, how long `add`
/// waits for the helper - is on uptime. The wall clock is read only for what is stored in
/// the index or shown as a time of day.
public actor ChangeDetector {
    /// How often `settleHelper` looks again while `add` is waiting. On the injected
    /// clock, so the wait is bounded in model time and costs a scenario nothing.
    public static let settlePollSeconds: Double = 0.1

    public let locationID: String
    private let runtime: LocationRuntime
    private let environment: AgentEnvironment
    private var ladder: ChangeDetectionLadder
    private var watchMode: WatchMode

    private var loop: Task<Void, Never>?
    /// The loop's current sleep, so a transient hold can end it early (`nudge`).
    private var sleeper: Task<Void, Never>?
    /// The cadence: every 60 s while the user has touched the domain in the last 10
    /// minutes, every 10 min otherwise. A touch is a File Provider request that was not a
    /// system request, or a CLI command naming the location. Both times are on the clock
    /// that counts sleep, and both are nil until there is one.
    private var lastTouch: Double?
    private var lastCycle: Double?
    /// When this detector last ran a full pass, on the clock that counts sleep: what the
    /// 30-minute insurance pass is measured from. Nil until the first cycle, which is
    /// always a full one. The index keeps the wall-clock time as well, for `status`.
    private var lastFullSweepAt: Double?
    private var cycles = 0
    /// What has asked for a full sweep since the last one, in the order it asked and each
    /// reason once (`requestFullSweep`). On reconnect after any outage every tier first
    /// runs one full sweep, so changes made while disconnected are caught, and so does
    /// the first cycle.
    private var fullSweepReasons = ["first cycle"]
    private var lastOutcome: [String: Any] = [:]
    private var cycleInProgress = false
    /// Set by `requestCycleNow`: the next loop turn runs a cycle at once.
    private var cycleRequested = false
    /// When the system is told that a `.cannotSynchronize` failure may have gone.
    private var cannotSynchronizeRetry = CannotSynchronizeRetry()
    /// Set while the index is reconciled against the replica, and from the detector's
    /// creation for a location that starts with `meta.reconciling` set. A cycle that comes
    /// due lists nothing and stores nothing, and the helper's events wait in
    /// `queuedBatches`, until `releaseAfterReconcile`. The events are let go first and the
    /// cycles once they have been applied.
    private var heldForReconcile = false
    private var eventsHeldForReconcile = false
    /// Bumped by every hold, so a release whose drain a new hold overtook leaves the cycles
    /// to that hold's own release.
    private var reconcileHoldSerial = 0
    /// Cycles that came due while held, for `status`.
    private var cyclesHeldForReconcile = 0
    /// Callers of `holdForReconcile` waiting for a cycle or a batch under way to finish.
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// `sshdrive debug watch --clock-skew <seconds>`: shifts the sweep's own reference,
    /// which is the only way to exercise the sweep's server-clock window from a
    /// container that shares the host's clock (testbed/README.md). Applied to the stored
    /// timestamp, never to what the server said, so what is under test is the window the
    /// agent computes rather than the value it reads.
    private var clockSkewSeconds: Int64 = 0
    /// `sshdrive debug watch --pause`: stops the loop without stopping the location, so
    /// single cycles can be driven by hand.
    private var paused = false

    // MARK: Tier 2

    /// The live stream, or nil while the location is not at tier 2. Owned here rather than
    /// by `LocationRuntime` for the same reason the detector is: the runtime serialises
    /// behind the index, and a stream that lived there would hold it open.
    private var helper: HelperStream?
    /// What the last deployment did, for `status`.
    private var helperDeployment: HelperDeployer.Deployment?
    /// Why the helper is not running, when the ladder needs to say so.
    private var helperNote: String?
    /// How long the last cycle took. A cycle that consumed most of its own interval backs
    /// the schedule off.
    private var lastCycleSeconds: Double = 0
    /// Consecutive sweep timeouts, and the cycles that poll instead while they last.
    private var sweepBackoff = SweepTimeoutBackoff()
    /// Serialises `ensureHelper` against itself, since a cycle, a reconnect and `add`'s
    /// settle can all ask for it. Set before the first suspension, so two callers can
    /// never both get past it: one stream per connection.
    private var helperStarting = false
    /// A reconnect asked for a stream while an attempt was already in flight. That
    /// attempt may be running on the connection that just went, so `ensureHelper` makes
    /// one more pass when it finishes.
    private var helperRestartRequested = false
    /// The stream `ensureHelper` is starting, so a reconnect or `stop()` can end its wait
    /// for `ready` on a connection that is no longer the one that matters.
    private var startingStream: HelperStream?
    /// The cycle waiting in `bringUpHelper` for a start under way or for the reconnect that
    /// makes one. One at most, since one cycle runs at a time.
    private var helperWaiter: CheckedContinuation<Void, Never>?
    /// Counts what `helperWaiter` waits for, so that news arriving between the cycle's look
    /// and its wait ends the wait before it starts.
    private var helperNews = 0
    /// The longest a cycle waits there, awake, once a connection is up. A helper already on
    /// the server was ready within 4 s of the connection in each of 58 starts on a real Mac
    /// (2026-12-23). An upload, or the walk of a very large root set, can take longer, and
    /// the cycle then sweeps without it.
    static let helperStartWait: TimeInterval = 10
    /// Which stream `helper` is, so a death reported by one that has since been replaced
    /// is not taken for the running one's.
    private var streamSerial = 0
    private var helperSerial = 0
    /// Bumped by `stop()`. An attempt that was in flight when the detector stopped
    /// stops its stream rather than installing it; a scenario that stops the loop and
    /// then drives cycles by hand still starts streams of its own.
    private var stopCount = 0
    /// The helper's batches in the order they came, applied one at a time by
    /// `applyQueuedEvents`. They wait here while the walk holds change detection.
    private var queuedBatches: [[HelperEvent]] = []
    private var queuedEvents = 0
    private var applyingQueue = false
    /// The most helper events kept waiting. Past it they are dropped and one full sweep
    /// answers for them, as for an `overflow` the helper reports itself.
    static let queuedEventCap = 10_000

    public init(locationID: String, runtime: LocationRuntime, location: Location,
         capabilities: ChangeDetectionLadder.ServerCapabilities,
         environment: AgentEnvironment = .unconfigured) {
        self.locationID = locationID
        self.runtime = runtime
        self.environment = environment
        self.watchMode = location.watchMode
        self.ladder = ChangeDetectionLadder(
            watchMode: location.watchMode, capabilities: capabilities,
            now: environment.clock.continuousTime())
    }

    /// The clock the schedule and the ladder are measured on.
    private var continuousNow: Double { environment.clock.continuousTime() }

    // MARK: Lifecycle

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if await self.sleepUnlessACycleIsDue() { continue }
                _ = await self.runCycle()
            }
        }
        Log.agent.notice(
            "\(self.locationID, privacy: .public): change detection started at tier \(self.ladder.tier.rawValue, privacy: .public)"
        )
    }

    /// Cancels the loop and returns when the cycle it was running has finished.
    ///
    /// The wait is the point. `Task.cancel()` only asks, and a cycle already inside
    /// `runCycle` keeps listing, keeps writing rows and keeps calling the transport -
    /// which `DomainManager.dropRuntime` shuts down on the next line, and which a
    /// scenario has often just dropped. A cycle that outlives the call re-connects a gate
    /// a scenario has put into its backoff, and the stray attempt takes the one the
    /// scenario is measuring.
    public func stop() async {
        stopCount += 1
        let running = loop
        loop = nil
        running?.cancel()
        sleeper?.cancel()
        sleeper = nil
        let stream = helper
        let starting = startingStream
        helper = nil
        startingStream = nil
        noteHelperNews()
        Task {
            await stream?.stop()
            await starting?.stop()
        }
        await running?.value
    }

    /// Reads the schedule and, unless a cycle is due now, sleeps until one is or until
    /// `nudge()` ends the sleep. Answers false when the cycle is due, and true when the
    /// loop is to look again: after the sleep, or at once when it has been cancelled.
    ///
    /// The look and the start of the sleep are one turn on the actor, with nothing between
    /// them that suspends. Whatever wakes the loop - a hold the ladder records, a cycle
    /// asked for - is recorded on the actor as well, so it lands either before the look,
    /// which reads it, or after the sleep has started, which `nudge()` ends. A wake-up
    /// landing between a look and a sleep started on a later turn would be in neither: the
    /// schedule was read without it and `nudge()` finds no sleep to end, so the loop would
    /// sleep out a minute where a dead helper's hold is 4 s.
    ///
    /// The sleep is a task of its own, so that `nudge()` ends it without ending the loop,
    /// and a task of its own does not inherit the loop's cancellation. `stop()` can run
    /// between the loop's check for cancellation and this turn: so a cancelled loop starts
    /// no sleep, and a loop cancelled during one passes the cancellation on. Otherwise
    /// `stop()` waits out the interval, up to a minute with `DomainManager` waiting on it.
    /// A cancelled sleep on the agent's clock returns at once.
    private func sleepUnlessACycleIsDue() async -> Bool {
        guard !Task.isCancelled else { return true }
        let wait = secondsUntilNextCycle()
        guard wait > 0 else { return false }
        let clock = environment.clock
        let task = Task<Void, Never> {
            await clock.sleep(seconds: min(wait, 60))
        }
        sleeper = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        sleeper = nil
        return true
    }

    /// Ends the loop's current sleep so the schedule is re-read now.
    ///
    /// A transient tier hold is two seconds, and the loop is normally asleep for the rest
    /// of a 60 s (or 10 min) poll interval when one is recorded. Without this the backoff
    /// is right and nothing is awake to act on it: a 2 s hold measured 21 s of climb back
    /// to tier 2.
    private func nudge() {
        sleeper?.cancel()
        sleeper = nil
    }

    /// Makes the loop run a cycle as soon as it is awake, whatever the schedule says.
    func requestCycleNow() {
        cycleRequested = true
        nudge()
    }

    /// On the clock that counts sleep, and slept on uptime, which runs with it while the
    /// Mac is awake: a cycle that fell due while it slept runs within one turn of the
    /// loop after the wake.
    private func secondsUntilNextCycle() -> Double {
        guard !paused else { return 5 }
        if cycleRequested { return 0 }
        let now = continuousNow
        var due = PollSchedule.nextFire(
            lastCycle: lastCycle, lastTouch: lastTouch, now: now,
            lastCycleSeconds: lastCycleSeconds)
        // A transient downgrade is held for seconds, not for a poll interval, so the loop
        // wakes when the hold expires rather than at the next 60 s (or 10 min) boundary.
        // Without this the 2 s backoff would be read as "some time in the next ten
        // minutes". A permanent one is decided again after 30 minutes, on the same rule.
        if let expires = ladder.nextClimbBackAt { due = min(due, expires) }
        return max(0, due - now)
    }

    // MARK: Triggers

    /// Records a touch, which is what paces the poll cadence. `continuousNow` is a reading
    /// of the clock that counts sleep, for a scenario that places the touch itself.
    public func noteTouch(continuousNow: Double? = nil) {
        lastTouch = continuousNow ?? self.continuousNow
    }

    /// A reconnect, a returning network path, a wake, the extension handing out a fresh
    /// working-set anchor, or the helper's stream starting, ending or losing events. Every
    /// one of them means "run one full sweep at once", and that sweep names every reason
    /// asked for since the last one, so two triggers before one cycle are both on record.
    public func requestFullSweep(reason: String) {
        if !fullSweepReasons.contains(reason) { fullSweepReasons.append(reason) }
    }

    /// Runs the next cycle now when a full sweep is asked for and no cycle is under way to
    /// take it. A cycle under way takes the request, or looks for it as it ends.
    private func runRequestedSweepNow() {
        guard !cycleInProgress, !fullSweepReasons.isEmpty else { return }
        requestCycleNow()
    }

    /// The connection came up. Called by `DomainManager` from the gate's connected hook,
    /// **after** `LocationRuntime.applyConnection` has re-derived the identity, the channel
    /// budget and the SFTP channels, because the helper's exec channel is opened on the
    /// same master those channels sit on and a stream started before them would be started
    /// on the connection that is going away.
    ///
    /// The helper's stream is per connection, so the reconnect is exactly when it has to
    /// be re-opened. Leaving it to the next poll cycle would be up to 60 s away on a
    /// touched location and up to 10 min on an idle one, and on a location a transient
    /// failure had dropped to sweep, never. The full sweep that covers the outage runs now
    /// for the same reason.
    public func connectionCameUp() async {
        if ladder.noteConnected(now: continuousNow) {
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the connection is back; climbing to \(self.ladder.tier.rawValue, privacy: .public)"
            )
            await runtime.setWatchTier(ladder.tier.rawValue)
        }
        // The stream that died with the old connection is not reusable, whatever it still
        // says about itself, and an attempt still waiting for `ready` on it is ended now
        // rather than at its deadline.
        await dropStreams()
        requestFullSweep(reason: "reconnect")
        guard ladder.tier == .helper else {
            noteHelperNews()
            runRequestedSweepNow()
            return
        }
        // Started on this actor but not awaited by the caller: `DomainManager` is the
        // agent's serialisation point and every File Provider request passes through it,
        // while a deployment plus the helper's `ready` handshake is seconds of remote work
        // with a 120 s deadline behind it. `helperStarting` keeps it single; an attempt
        // already in flight sees `helperRestartRequested` and makes one more pass on this
        // connection when it finishes.
        helperRestartRequested = true
        Task { [weak self] in await self?.ensureHelper() }
        // The cycle waits for that start before it sweeps (`bringUpHelper`).
        runRequestedSweepNow()
    }

    /// The connection went away. The stream went with it; nothing is a tier failure here,
    /// because the reconnect is what answers an outage.
    public func connectionWentAway(reason: String) async {
        let hadStream = helper != nil || startingStream != nil
        await dropStreams()
        noteHelperNews()
        guard hadStream else { return }
        helperNote = "the connection went away (\(reason)); the stream restarts on reconnect"
    }

    /// Stops the running stream and any attempt to start one.
    private func dropStreams() async {
        let running = helper
        let starting = startingStream
        helper = nil
        startingStream = nil
        await running?.stop()
        await starting?.stop()
    }

    /// A new connection may be a different server: a NAS that came back with a busybox
    /// `find` where there was GNU, or an account that lost its shell.
    public func applyCapabilities(
        _ capabilities: ChangeDetectionLadder.ServerCapabilities, watchMode: WatchMode
    ) {
        self.watchMode = watchMode
        ladder.applyCapabilities(capabilities, watchMode: watchMode, now: continuousNow)
    }

    /// `materializedItemsDidChange` from the extension. The root set's `materialized`
    /// reason comes from `enumeratorForMaterializedItems()`, refreshed on this call, so the
    /// set is rebuilt at once rather than at the next cycle: a file that was just
    /// downloaded should be watched from now, not from up to ten minutes from now.
    public func materializedChanged() async {
        let identifiers = await environment.replica.materializedIdentifiers(
            locationID: locationID)
        await materializedChanged(identifiers: identifiers)
    }

    /// The same, with the enumeration already made. `DomainManager` walks the replica once
    /// and gives the answer to the root set and to the pin re-assert safety net together.
    public func materializedChanged(identifiers: [String]?) async {
        // Published for `sshdrive status`, which needs the same set for its Cache and Pins
        // lines and has no business draining the replica a third time.
        runtime.materialized.record(identifiers, at: continuousNow)
        _ = try? await runtime.refreshRootSet(materializedIdentifiers: identifiers)
    }

    /// The reason a full cycle run by `sshdrive debug watch --full` gives.
    public static let forcedSweepReason = "debug watch --full"

    /// The reason a full sweep gives when a batch of helper events or a full sweep at
    /// tier 2 asked for it because the connection failed one of its listings
    /// (`askAgainForLostListings`).
    public static let lostListingReason = "a listing the connection failed"

    public func setClockSkew(seconds: Int64) { clockSkewSeconds = seconds }
    public func setPaused(_ value: Bool) { paused = value }

    // MARK: One cycle

    /// One cycle. The wall-clock time goes only on what the cycle stores in the index -
    /// root rows, held deletions and their re-checks, the last full sweep - because what
    /// is stored outlives the agent; the schedule and the ladder are read from the clock
    /// that counts sleep.
    @discardableResult
    public func runCycle(forceFull: Bool = false) async -> LocationRuntime.ChangeApplication {
        guard !cycleInProgress else { return LocationRuntime.ChangeApplication() }
        cycleInProgress = true
        cycleRequested = false
        let clock = environment.clock
        defer {
            cycleInProgress = false
            lastCycle = clock.continuousTime()
            resumeIdleWaiters()
        }
        // Nothing lists while the index is reconciled against the replica. A listing could
        // delete the row of an item the server has deleted and the system still shows,
        // because the system is refused the working set until the walk ends; the walk
        // would then write the row back from the replica, and the stamp the sweep stored
        // would keep the deletion from being seen again. The full sweep this cycle would
        // have run is still asked for, and `releaseAfterReconcile` runs it at once.
        if heldForReconcile {
            cyclesHeldForReconcile += 1
            if forceFull { requestFullSweep(reason: Self.forcedSweepReason) }
            return LocationRuntime.ChangeApplication()
        }
        let now = clock.now()
        let elapsedNow = continuousNow

        // A transient failure holds the tier down for a bounded backoff and not beyond
        // it; the cycle is where the hold is noticed to have expired.
        if ladder.climbBack(now: elapsedNow) {
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the transient failure has expired; climbing back to \(self.ladder.tier.rawValue, privacy: .public)"
            )
            await runtime.setWatchTier(ladder.tier.rawValue)
        }
        // A tier that has been running long enough to be believed forgets the failures
        // that preceded it, so the next backoff starts at 2 s again. Running is time awake:
        // a helper the Mac slept through may already be gone on the server.
        if let running = await helper?.runningSinceUptime,
            clock.uptime() - running >= ChangeDetectionLadder.stabilitySeconds
        {
            ladder.noteTierHealthy(now: elapsedNow)
        }

        // The cycle's own stopwatch, on the agent's clock like every other time here: a
        // cycle's duration is what paces the next interval, and a scenario that asserts
        // the pacing has to be able to make a cycle take 56.8 s without taking 56.8 s.
        // Monotonic, so a Mac that slept through a cycle does not read the sleep as a
        // slow server and stretch the interval to the 30-minute cap.
        let started = environment.clock.uptime()

        // The mass-deletion guard needs the pending set, and the root set needs the
        // materialized one. Both are the system's answers, taken before anything is listed.
        let pending = await environment.replica.pendingItems(locationID: locationID)
        let materialized = await environment.replica.materializedIdentifiers(
            locationID: locationID)
        runtime.materialized.record(materialized, at: elapsedNow)
        // A download does not hold a deletion. The pending set lists one that has not
        // finished as well as an edit (measured on macOS 27.2, 2026-12-08), and one
        // under a directory deleted on the server never finishes while the row is
        // there, so a hold for it would last for ever.
        let unsent = (pending ?? []).filter(\.awaitsUpload).map(\.identifier)
        await runtime.setPendingPaths(await runtime.paths(forIdentifiers: unsent))
        _ = try? await runtime.refreshRootSet(materializedIdentifiers: materialized, now: now)

        var application = LocationRuntime.ChangeApplication()
        var tierUsed = ladder.tier
        var sweepNote: String?

        // A stream that starts asks for the full sweep that covers what changed on the
        // server before it was watching, and this cycle's sweep can answer it: so the
        // stream is brought up before the cycle decides whether it is a full one.
        if ladder.tier == .helper { await bringUpHelper() }

        // Every full sweep asked for until now is this cycle's to answer. One asked for
        // while the cycle lists - a reconnect or a wake in the middle of it - is the next
        // cycle's, because this cycle's listing may have run before what it was asked to
        // catch, and the next cycle runs as soon as this one ends.
        var reasons = fullSweepReasons
        fullSweepReasons.removeAll()
        if forceFull, !reasons.contains(Self.forcedSweepReason) {
            reasons.append(Self.forcedSweepReason)
        }
        // "a sweep still runs every 30 min as insurance against missed events."
        if reasons.isEmpty,
            PollSchedule.insuranceDue(lastFullSweep: lastFullSweepAt ?? -.infinity, now: elapsedNow)
        {
            reasons = ["30-minute insurance sweep"]
        }
        let full = !reasons.isEmpty
        let reason = full ? reasons.joined(separator: "; ") : "cycle"

        var handledByHelper = false
        if ladder.tier == .helper {
            // The helper replaces the schedule with events; a sweep still runs every
            // 30 min as insurance against missed events. So an ordinary cycle
            // at tier 2 costs one root-set refresh and nothing on the wire; only a full
            // pass - reconnect, a fresh anchor, the insurance timer, or an `overflow` the
            // helper reported - runs a sweep.
            if let helper, await helper.state == .running {
                await pushRootsToHelper()
                if full {
                    do {
                        application = try await runSweep(full: true)
                    } catch {
                        // A full sweep that cannot run, whatever asked for it, costs this
                        // cycle a listing of every root at tier 0, which answers the
                        // request; the helper keeps its tier.
                        let text = Self.describe(error)
                        sweepNote = "the full sweep (\(reason)) could not run: \(text)"
                        Log.agent.notice(
                            "\(self.locationID, privacy: .public): \(sweepNote!, privacy: .public)")
                        application = await runtime.runPollCycle(fullSweep: true, now: now)
                    }
                    await askAgainForLostListings(application)
                }
                tierUsed = .helper
                handledByHelper = true
            }
        }

        // A location whose tier is `helper` but whose stream is not up right now - the
        // connection dropped a moment ago, or the deployment is being retried - still gets
        // a cycle. Without this the minute between the stream dying and the next cycle
        // starting it is a minute with no change detection at all, which is worse than the
        // tier it is nominally running.
        if !handledByHelper, ladder.tier >= .sweep, ladder.capabilities.hasFind,
            sweepBackoff.skipsSweep(now: elapsedNow)
        {
            let until = Int(((sweepBackoff.skipUntil ?? elapsedNow) - elapsedNow).rounded(.up))
            sweepNote =
                "\(sweepBackoff.consecutiveTimeouts) sweep(s) in a row timed out; polling for another \(until) s"
            application = await runtime.runPollCycle(fullSweep: full, now: now)
            tierUsed = .poll
        } else if !handledByHelper, ladder.tier >= .sweep, ladder.capabilities.hasFind {
            let standingIn = ladder.tier == .helper
            do {
                application = try await runSweep(full: full)
                sweepBackoff.sweepCompleted()
            } catch {
                if case RemoteSweep.Failure.timedOut = error {
                    sweepBackoff.sweepTimedOut(
                        now: continuousNow,
                        interval: PollSchedule.interval(
                            lastTouch: lastTouch, now: elapsedNow,
                            lastCycleSeconds: environment.clock.uptime() - started))
                }
                let text = Self.describe(error)
                if !standingIn, ChangeDetector.permanence(of: error) == .permanent {
                    // The account has no shell after all: a fact about the server, held for
                    // this connection.
                    ladder.recordRuntimeFailure(
                        reason: text, permanence: .permanent, now: continuousNow)
                    await runtime.setWatchTier(ladder.tier.rawValue)
                    Log.agent.error(
                        "\(self.locationID, privacy: .public): the sweep failed (\(text, privacy: .public)); dropping to \(self.ladder.tier.rawValue, privacy: .public) for this connection"
                    )
                } else {
                    // Everything else costs this cycle and nothing more: the cycle falls
                    // back to a poll and the next one sweeps again, on a schedule the
                    // cycle's own duration paces. A sweep standing in for a helper that
                    // is being restarted never costs the helper tier, whatever it met.
                    sweepNote = "the sweep could not run this cycle: \(text)"
                    Log.agent.notice(
                        "\(self.locationID, privacy: .public): \(sweepNote!, privacy: .public)")
                }
                application = await runtime.runPollCycle(fullSweep: full, now: now)
                tierUsed = .poll
            }
        } else if !handledByHelper {
            application = await runtime.runPollCycle(fullSweep: full, now: now)
            tierUsed = .poll
        }

        // The re-check schedule for anything the mass-deletion guard is holding.
        let rechecks = await runtime.recheckHeldDeletions()
        application.changed += rechecks.changed
        application.deleted += rechecks.deleted
        application.held += rechecks.held
        application.released += rechecks.released
        application.listedDirectories += rechecks.listedDirectories
        application.errors += rechecks.errors
        application.changedIdentifiers.formUnion(rechecks.changedIdentifiers)

        if full {
            lastFullSweepAt = elapsedNow
            await runtime.setLastFullSweep(now)
        }
        cycles += 1

        if !application.isEmpty {
            // Every difference became an anchor as it was written; this is what makes the
            // system come and read them.
            await environment.replica.signalWorkingSet(locationID: locationID)
        }
        // After the signal, so the system has the deletion or the change to read when it
        // retries. The pending set is the one taken at the start, and a download stuck
        // then whose row has gone since - in this cycle, or by a listing or a helper event
        // before it - is what a deletion leaves behind.
        await retryCannotSynchronize(
            .cycleEnded, pending: pending, changed: application.changedIdentifiers)

        var outcome: [String: Any] = [
            "at": environment.clock.now(),
            "tier": tierUsed.rawValue,
            "full": full,
            "reason": reason,
            "seconds": environment.clock.uptime() - started,
            "changed": application.changed,
            "deleted": application.deleted,
            "held": application.held,
            "released": application.released,
            "directoriesListed": application.listedDirectories,
        ]
        if let sweepNote { outcome["note"] = sweepNote }
        Self.report(errors: application.errors, into: &outcome)
        lastOutcome = outcome
        // Only a cycle that actually went to the server paces the schedule; a tier-2 cycle
        // that did nothing but refresh the root set is not evidence of a slow server.
        if PollSchedule.paces(handledByHelper: handledByHelper, ranFullSweep: full) {
            lastCycleSeconds = environment.clock.uptime() - started
        }
        await runtime.recordWatchCycle(outcome)
        // A full sweep asked for after this cycle took its requests runs now, not at the
        // schedule's next turn, which can be ten minutes away. Not where the gate holds no
        // connection: it dropped the connection itself and has decided when to reconnect,
        // and a cycle would only connect against that decision. The reconnect then asks
        // for its own full sweep.
        if !fullSweepReasons.isEmpty, await runtime.holdsConnection() { requestCycleNow() }
        return application
    }

    /// Tells the system that a `.cannotSynchronize` failure may have gone, when
    /// `CannotSynchronizeRetry` says so: the system retries every operation that failed
    /// with one, once, and never on its own (measured on macOS 27.2, 2026-12-08).
    ///
    /// A directory deleted on the server is the case that needs no change to its cause:
    /// the system removes it from the mount only once the eager listing a pin started
    /// under it has finished, and a listing that failed `.cannotSynchronize` - a
    /// subdirectory the account could not read - is one it never retries. Signalled, the
    /// system retries the listing at once, the agent answers `.noSuchItem` and the
    /// directory goes.
    private func retryCannotSynchronize(
        _ trigger: CannotSynchronizeRetry.Trigger, pending: [PendingItem]?,
        changed: Set<String> = []
    ) async {
        guard let pending else { return }
        let downloads = pending.filter { !$0.awaitsUpload }.map(\.identifier)
        let rowless = Set(await runtime.identifiersWithoutRows(downloads))
        guard
            let decision = cannotSynchronizeRetry.decide(
                trigger, pending: pending, rowlessDownloads: rowless, changed: changed,
                now: continuousNow)
        else { return }
        let reasons = decision.reasons.map(\.description).joined(separator: "; ")
        do {
            try await environment.replica.signalCannotSynchronizeResolved(locationID: locationID)
            cannotSynchronizeRetry.signalled(decision, now: continuousNow)
            Log.agent.notice(
                "\(self.locationID, privacy: .public): signalled cannotSynchronize resolved: \(reasons, privacy: .public)"
            )
        } catch {
            cannotSynchronizeRetry.signalFailed(now: continuousNow)
            Log.agent.error(
                "\(self.locationID, privacy: .public): signalErrorResolved(cannotSynchronize) failed: \(error, privacy: .public)"
            )
        }
    }

    /// The reconnect sequence's `signalErrorResolved` step: a connection that came up may
    /// be what an operation that failed `.cannotSynchronize` was waiting for, and a
    /// change made on the server while the agent could not see it is caught by nothing
    /// sooner.
    public func connectionResolved() async {
        await retryCannotSynchronize(
            .reconnected, pending: await environment.replica.pendingItems(locationID: locationID))
    }

    // MARK: Tier 2

    /// Deploys the helper if it is not there, and starts the stream if it is not running.
    ///
    /// Called from every cycle rather than once, because the stream dies with the
    /// connection and the breaker brings the connection back on its own schedule: the
    /// cheapest correct rule is "if the tier is helper and nothing is streaming, start
    /// one", and it costs a comparison on a cycle where it is already up.
    ///
    /// Single by construction: `helperStarting` is taken before anything here waits, so a
    /// cycle, a reconnect and `add`'s settle cannot each start a stream. A reconnect that
    /// lands while an attempt is in flight sets `helperRestartRequested`, and the attempt
    /// makes one more pass when it finishes, on whatever connection is current then.
    private func ensureHelper() async {
        guard !helperStarting else { return }
        helperStarting = true
        await makeHelperStarts()
    }

    /// The starts themselves, for a caller that has taken `helperStarting`.
    ///
    /// A stream that has started owes the sweep of what changed before it was watching. A
    /// cycle that waited for the start makes it; where none did, or the start outlasted the
    /// wait, the next cycle is run for it.
    private func makeHelperStarts() async {
        defer {
            helperStarting = false
            noteHelperNews()
            if helper != nil { runRequestedSweepNow() }
        }
        let stops = stopCount
        repeat {
            helperRestartRequested = false
            await startHelperIfNeeded()
        } while helperRestartRequested && stops == stopCount && ladder.tier == .helper
    }

    /// A cycle's half of `ensureHelper`: returns with the stream running, or once the cycle
    /// is to go on without it.
    ///
    /// A wake, a reconnect and a stream that starts each ask for a full sweep, within a
    /// second or two of one another, and only a sweep that begins after the stream is
    /// watching answers all three. So the cycle waits for the start, its own or one already
    /// under way, on a task of its own so that the wait can end before the start does. It
    /// makes the call its first listing would have made first, which connects, waits for
    /// the attempt in progress or finds a dead connection dead, and only then does
    /// `helperStartWait` begin. On a connection that has just been replaced it waits for
    /// that connection's reconnect sequence, whose `connectionCameUp` starts the stream.
    ///
    /// A start that fails holds the tier down, which ends the wait. So do a connection that
    /// goes, `stop()`, and `helperStartWait`: the sweep then stands in for the helper.
    private func bringUpHelper() async {
        let stops = stopCount
        // A stream is installed before its start has asked for the sweep it owes, so while
        // one is under way only its end says that the request is in.
        if !helperStarting, await helper?.state == .running, !helperStarting { return }
        if !helperStarting {
            helperStarting = true
            Task { [weak self] in await self?.makeHelperStarts() }
        }
        _ = try? await runtime.canonicalRoot()
        let clock = environment.clock
        let deadline = clock.uptime() + Self.helperStartWait
        while !Task.isCancelled, stops == stopCount, ladder.tier == .helper,
            clock.uptime() < deadline
        {
            let seen = helperNews
            if !helperStarting {
                if await helper?.state == .running { return }
                guard await runtime.liveConnection() != nil else { return }
            }
            await waitForHelperNews(since: seen, seconds: deadline - clock.uptime())
        }
    }

    /// Waits until a start ends, a connection comes or goes, or `seconds` awake have
    /// passed. Returns at once when one of them has happened since `seen` was read.
    private func waitForHelperNews(since seen: Int, seconds: TimeInterval) async {
        guard seen == helperNews else { return }
        let clock = environment.clock
        let timer = Task { [weak self] in
            await clock.sleep(seconds: seconds)
            guard !Task.isCancelled else { return }
            await self?.noteHelperNews()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { helperWaiter = $0 }
        } onCancel: {
            Task { [weak self] in await self?.noteHelperNews() }
        }
        timer.cancel()
    }

    private func noteHelperNews() {
        helperNews += 1
        helperWaiter?.resume()
        helperWaiter = nil
    }

    /// One attempt: deploy, start, and install the stream if the connection it was started
    /// on is still the location's connection.
    private func startHelperIfNeeded() async {
        guard ladder.tier == .helper else { return }
        let stops = stopCount
        if let stale = helper {
            if await stale.state == .running { return }
            // A stream that is not running any more is stopped before the next one starts,
            // so nothing of it is left on the connection: one helper per connection.
            if helper === stale { helper = nil }
            await stale.stop()
        }
        // Offline. Not a tier failure and nothing to hold: `connectionCameUp` starts the
        // stream the moment the gate has a connection again.
        guard let connection = await runtime.liveConnection() else { return }
        guard await runtime.allowsExecChannel() else {
            // The ladder offered the helper on capabilities that said there was an exec
            // channel, and the budget says otherwise right now. A retry on the backoff
            // finds out which is true; waiting for the next idle cycle could take ten
            // minutes.
            await holdHelper(reason: "the connection has no exec channel to spare right now")
            return
        }
        // Resolved before the deployment, so a root that is missing for a while (an
        // autofs mount, a locked dataset) costs a retry rather than an upload each time.
        let root: String
        do {
            root = try await runtime.canonicalRoot()
        } catch {
            guard await isCurrent(connection) else { return }
            await holdHelper(reason: "the location root could not be resolved: \(Self.describe(error))")
            return
        }

        let deployment: HelperDeployer.Deployment
        do {
            deployment = try await HelperDeployer.ensureDeployed(
                connection: connection, locationID: locationID, clock: environment.clock)
        } catch {
            // Deployment failures are never fatal: the location continues at the next
            // tier and the status report says why the helper is not running.
            await helperFailed(error, on: connection, what: "deployed")
            return
        }
        helperDeployment = deployment
        helperNote = nil

        streamSerial += 1
        let serial = streamSerial
        let stream = HelperStream(
            locationID: locationID, helperPath: deployment.path, canonicalRoot: root,
            directory: deployment.directory, clock: environment.clock,
            onEvents: { [weak self] events in await self?.handleHelperEvents(events) },
            onDeath: { [weak self] death in await self?.helperDied(death, serial: serial) })
        startingStream = stream
        do {
            guard let master = connection.execMaster else {
                throw RemoteSweep.Failure.noExecChannel("the location has no exec channel")
            }
            try await stream.start(master: master, roots: await currentHelperRoots())
        } catch {
            // `dropStreams` or `stop()` ended the wait. That is not a failure of the
            // tier: the connection it was on has gone, and the reconnect asks for the
            // next attempt.
            guard startingStream === stream else { return }
            startingStream = nil
            await helperFailed(error, on: connection, what: "started")
            return
        }
        guard startingStream === stream else {
            await stream.stop()
            return
        }
        startingStream = nil
        // The connection may have been replaced while the helper walked its roots: a
        // stream on a connection that is no longer the location's is stopped, never
        // installed, and the reconnect (or the pass it asked for) starts the real one.
        guard stops == stopCount, await isCurrent(connection) else {
            await stream.stop()
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the helper started on a connection that has since been replaced; stopped it"
            )
            return
        }
        let previous = helper
        helper = stream
        helperSerial = serial
        await previous?.stop()
        await runtime.setWatchTier(ladder.tier.rawValue)
        // The stream started with the root set as it was then, and a cycle sends a new set
        // only to a stream that is running. A set that changed while the helper walked it -
        // the walk of a rebuild putting the viewed set back, a folder opened - is sent now,
        // not at the next cycle, which can be ten minutes away.
        await pushRootsToHelper()
        // The stream starts watching *now*, and everything that changed on the server
        // before it did is invisible to it. That is exactly the case the reconnect
        // sweep exists for, so one is asked for here rather than assumed.
        requestFullSweep(reason: "the helper stream started")
    }

    /// The deployment or the stream failed. On a connection that is no longer current it
    /// says nothing about the server or the tier; otherwise the permanent list decides
    /// what it costs.
    private func helperFailed(_ error: Error, on connection: any LiveConnection, what: String) async {
        let reason = Self.describe(error)
        guard await isCurrent(connection) else {
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the helper could not be \(what, privacy: .public) on a connection that has since gone - \(reason, privacy: .public)"
            )
            return
        }
        guard ChangeDetector.permanence(of: error) == .permanent else {
            await holdHelper(reason: reason)
            return
        }
        helperNote = reason
        ladder.recordRuntimeFailure(reason: reason, permanence: .permanent, now: continuousNow)
        await runtime.setWatchTier(ladder.tier.rawValue)
        // The loop has to be awake when the 30 minutes are up.
        nudge()
        Log.agent.notice(
            "\(self.locationID, privacy: .public): the helper could not be \(what, privacy: .public) - \(reason, privacy: .public); \(self.ladder.tier.rawValue, privacy: .public) for this connection"
        )
    }

    /// A transient failure of tier 2: the tier is held for the ladder's backoff and the
    /// loop is woken so the retry happens when the hold ends.
    private func holdHelper(reason: String) async {
        helperNote = reason
        if ladder.recordRuntimeFailure(reason: reason, permanence: .transient, now: continuousNow) {
            await runtime.setWatchTier(ladder.tier.rawValue)
        }
        nudge()
        Log.agent.notice(
            "\(self.locationID, privacy: .public): the helper is not running - \(reason, privacy: .public); retrying in \(Int(self.ladder.retryBackoffSeconds), privacy: .public) s"
        )
    }

    /// Whether `connection` is still the location's connection.
    private func isCurrent(_ connection: any LiveConnection) async -> Bool {
        guard let current = await runtime.liveConnection() else { return false }
        return current === connection
    }

    /// An error in its own words, for a cycle's note, the log and the ladder. A failure
    /// that carries `ssh`'s stderr ends in its CRLF, which is trimmed.
    private static func describe(_ error: Error) -> String {
        ((error as? LocalizedError)?.errorDescription ?? "\(error)")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What `sshdrive add` waits for: the first deployment attempt, settled.
    ///
    /// `add` prints one capability report and the user reads it as the truth about this
    /// server, so it must not be written in the window between the ladder choosing tier 2
    /// and the binary arriving. Bounded by `HelperSettle`: a server that never answers
    /// costs `add` a few seconds, and the report then says `deploying` rather than blaming
    /// the server.
    ///
    /// The elapsed time and the poll interval are both the injected clock's, so the
    /// bound is a value a scenario can drive rather than six real seconds in a test
    /// suite: the deployment and its stream end with the connection, which is precisely
    /// the case where nothing settles and this has to give up. Both are on uptime, the
    /// clock the poll interval sleeps on.
    @discardableResult
    public func settleHelper(timeout: TimeInterval = HelperSettle.addSeconds) async -> Bool {
        let clock = environment.clock
        let started = clock.uptime()
        while true {
            var running = false
            if let helper { running = await helper.state == .running }
            let step = HelperSettle.step(
                tierIsHelper: ladder.tier == .helper, streamRunning: running,
                refusal: helperNote, elapsed: clock.uptime() - started,
                timeout: timeout)
            switch step {
            case .done: return running
            case .giveUp: return false
            case .wait:
                if !helperStarting { await ensureHelper() }
                await clock.sleep(seconds: ChangeDetector.settlePollSeconds)
            }
        }
    }

    /// The root set in the helper's spelling, which is the index's: every path relative to
    /// the location root, the location root itself empty, the exclusions from the same
    /// `RootSet` as the roots (docs/design/change-detection.md, the NDJSON protocol).
    /// `excludedSweepPaths()` is spelled `./name` for `find` and is tier 1's alone.
    private func currentHelperRoots() async -> HelperStream.Roots {
        guard let set = try? await runtime.currentRootSet() else { return HelperStream.Roots() }
        let split = set.sweepRoots()
        return HelperStream.Roots(
            shallow: split.shallow, recursive: split.recursive, excluded: set.exclusions)
    }

    private func pushRootsToHelper() async {
        guard let helper else { return }
        await helper.updateRoots(await currentHelperRoots())
    }

    /// One batch of NDJSON events, queued behind any that are waiting and
    /// applied in the order they came.
    private func handleHelperEvents(_ events: [HelperEvent]) async {
        if events.contains(where: { $0.kind == .overflow }) {
            // An overflow means events were lost, and waiting up to a minute for the next
            // cycle to notice is exactly the window the sweep exists to close.
            requestFullSweep(reason: "the helper reported an overflow")
        }
        queuedBatches.append(events)
        queuedEvents += events.count
        if queuedEvents > Self.queuedEventCap {
            Log.agent.notice(
                "\(self.locationID, privacy: .public): dropped \(self.queuedEvents, privacy: .public) waiting helper event(s); a full sweep reads what they said"
            )
            queuedBatches.removeAll()
            queuedEvents = 0
            requestFullSweep(reason: "helper events dropped while waiting")
        }
        await applyQueuedEvents()
    }

    /// Applies the waiting batches one at a time, until none is left or the reconcile walk
    /// holds change detection. One call applies at a time; a batch that arrives meanwhile
    /// waits for the call already applying.
    private func applyQueuedEvents() async {
        guard !applyingQueue else { return }
        applyingQueue = true
        defer {
            applyingQueue = false
            resumeIdleWaiters()
        }
        while !eventsHeldForReconcile, !queuedBatches.isEmpty {
            let batch = queuedBatches.removeFirst()
            queuedEvents -= batch.count
            await apply(batch)
        }
    }

    /// One batch applied to the index and signalled to the system.
    private func apply(_ events: [HelperEvent]) async {
        // At the default level, so `log show` still has it hours later. A mount that
        // takes no server-side change is diagnosed by two facts: did the events arrive,
        // and did applying them change anything.
        let kinds = Dictionary(grouping: events, by: { $0.kind.rawValue })
            .map { "\($0.key)=\($0.value.count)" }
            .sorted()
            .joined(separator: " ")
        // The 15-second heartbeat is the one kind that carries nothing. Logging it at the
        // default level would put four lines a minute per location into everyone's log
        // for ever, and drown the lines that matter.
        let worthLogging = events.contains { $0.kind != .heartbeat }
        let application = await runtime.applyHelperEvents(events)
        await askAgainForLostListings(application)
        if worthLogging {
            Log.agent.notice(
                "\(self.locationID, privacy: .public): applied \(events.count, privacy: .public) helper event(s) [\(kinds, privacy: .public)] -> \(application.changed, privacy: .public) changed, \(application.deleted, privacy: .public) deleted, \(application.held, privacy: .public) held, \(application.listedDirectories, privacy: .public) listed"
            )
        }
        if !application.isEmpty {
            await environment.replica.signalWorkingSet(locationID: locationID)
            cannotSynchronizeRetry.noteChanges(application.changedIdentifiers)
            if application.deleted > 0 {
                // At tier 2 the next cycle can be ten minutes away.
                await retryCannotSynchronize(
                    .helperDeletion,
                    pending: await environment.replica.pendingItems(locationID: locationID))
            }
        }
        // A batch that changed nothing is not a cycle `status` reports, unless it met an
        // error: a batch that could not list what it was told about would otherwise read
        // as one that found nothing to do.
        guard !application.isEmpty || !application.errors.isEmpty else { return }
        var outcome: [String: Any] = [
            "at": environment.clock.now(),
            "tier": "helper",
            "full": false,
            "reason": "helper events",
            "seconds": 0,
            "changed": application.changed,
            "deleted": application.deleted,
            "held": application.held,
            "released": application.released,
            "directoriesListed": application.listedDirectories,
        ]
        Self.report(errors: application.errors, into: &outcome)
        lastOutcome = outcome
        await runtime.recordWatchCycle(outcome)
    }

    /// A full sweep, when the connection failed a listing that a batch of helper events
    /// or a full sweep at tier 2 made. What the listing was for is in no row, and at tier
    /// 2 nothing else goes to the server before the 30-minute insurance sweep, so it runs
    /// at once: a request that missed its deadline takes its SFTP channel and leaves the
    /// master up, so nothing reconnects until an SFTP call finds the channel dead, and the
    /// full sweep's own calls are the first to. Not where the gate holds no connection:
    /// it dropped the connection itself, has decided when to reconnect, and the reconnect
    /// asks for its own.
    private func askAgainForLostListings(_ application: LocationRuntime.ChangeApplication) async {
        guard application.listingsLostToTheConnection > 0 else { return }
        requestFullSweep(reason: Self.lostListingReason)
        if await runtime.liveConnection() != nil { requestCycleNow() }
    }

    /// How many of a cycle's errors its outcome keeps, which is how many `status` prints.
    /// A connection that goes in the middle of a cycle fails every listing after it, one
    /// error each, and a pinned tree can be thousands of directories.
    public static let errorsReported = 3

    /// A cycle's errors as its outcome carries them: the first `errorsReported`, in the
    /// order the cycle met them, and `errorCount`, how many it met in all. Nothing when it
    /// met none.
    static func report(errors: [String], into outcome: inout [String: Any]) {
        guard !errors.isEmpty else { return }
        outcome["errors"] = Array(errors.prefix(errorsReported))
        outcome["errorCount"] = errors.count
    }

    /// The stream ended. A connection that simply went is not a tier failure - the breaker
    /// brings it back and the reconnect starts a new stream - and neither is a helper the
    /// Mac's sleep explains. A helper that died with the connection up and no sleep to
    /// explain it is a transient one, held for the ladder's backoff.
    private func helperDied(_ death: HelperStream.Death, serial: Int) async {
        guard serial == helperSerial, helper != nil else { return }
        helper = nil
        if death.followsSleep {
            await helperStoppedWhileAsleep()
            return
        }
        let reason = death.reason
        helperNote = reason
        let connected = await runtime.isConnected()
        guard connected else {
            // The connection is what took it, so the tier is left where it is and
            // `connectionCameUp` starts a new stream. A master killed abruptly says so to
            // nobody but the channels on it, though, and while the gate still holds it the
            // gate learns of it from the next call that goes through the transport; a
            // cycle now is that call, where waiting for the schedule could leave the
            // location with no detection at all for up to ten minutes. A gate that holds
            // no connection dropped it itself - the will-sleep message, a lost network
            // path, a failed call - and has already decided when to reconnect: a cycle
            // then would only connect against that decision.
            requestFullSweep(reason: "the helper stream ended with the connection")
            if await runtime.liveConnection() != nil { requestCycleNow() }
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the helper stream ended with the connection; it restarts on the reconnect"
            )
            return
        }
        // A stream that died while the connection is still up is a runtime failure of the
        // tier - but a transient one. The permanent list is about the server, and a
        // channel that was killed, a helper that was reaped, a stream that went silent or
        // a wrapper whose heartbeat lapsed says nothing about whether the server can run
        // one.
        if ladder.recordRuntimeFailure(reason: reason, permanence: .transient, now: continuousNow) {
            await runtime.setWatchTier(ladder.tier.rawValue)
            requestFullSweep(reason: "the helper stream died")
            nudge()
            Log.agent.notice(
                "\(self.locationID, privacy: .public): dropping to \(self.ladder.tier.rawValue, privacy: .public) for \(Int(self.ladder.retryBackoffSeconds), privacy: .public) s (\(reason, privacy: .public))"
            )
        }
    }

    /// A stream the Mac's sleep explains: it slept through enough of the agent's
    /// heartbeats for the wrapper on the server to give up on the helper
    /// (`ChangeDetectionLadder.HeartbeatGaps`). Dark wakes and maintenance sleeps deliver
    /// no power message, so a connection brought up in one is still held when the Mac
    /// sleeps again, and the helper on it is killed on the server meanwhile. That says
    /// nothing about the server or the tier, so it costs no downgrade, no hold and no
    /// note. What the stream missed while it was down is still owed: the full sweep.
    private func helperStoppedWhileAsleep() async {
        requestFullSweep(reason: "the helper stopped while the Mac slept")
        guard await runtime.isConnected() else {
            // The connection went too, and `connectionCameUp` starts the next stream. A
            // gate still holding the dead master learns of it from the next call through
            // the transport, which is the cycle asked for here, as for any stream that
            // ended with its connection.
            if await runtime.liveConnection() != nil { requestCycleNow() }
            Log.agent.notice(
                "\(self.locationID, privacy: .public): the helper stopped while the Mac slept; it restarts on the reconnect"
            )
            return
        }
        // At once, on the connection that is up: the cycle starts a new stream and then
        // runs the sweep.
        requestCycleNow()
        Log.agent.notice(
            "\(self.locationID, privacy: .public): the helper stopped while the Mac slept; restarting it"
        )
    }

    /// The permanent list, applied to whatever the deployment, the stream or the sweep
    /// threw. Permanent is a typed fact about the server and nothing else: a deployment
    /// refusal marked permanent, an account with no shell, a sweep failure that says the
    /// same. Everything else - a channel that failed, output that was unusable this time,
    /// a timeout, a stream error, an SFTP error, an error nobody anticipated - is
    /// transient and is retried on the ladder's bounded backoff. A permanent verdict holds
    /// for the connection it was made on (`ChangeDetectionLadder.noteConnected`), and at
    /// most `ChangeDetectionLadder.permanentRecheckSeconds` on one that stays up.
    public static func permanence(of error: Error) -> ChangeDetectionLadder.Permanence {
        if let failure = error as? HelperDeployer.Failure {
            return failure.isPermanent ? .permanent : .transient
        }
        if let failure = error as? SSHProcessError, case .noShellAccess = failure {
            return .permanent
        }
        if let failure = error as? RemoteSweep.Failure, failure.isServerVerdict {
            return .permanent
        }
        return .transient
    }

    /// `sshdrive set <name> helper off`, and `sshdrive remove`: stop the stream and take
    /// the binary off the server. Answers the names of the files removed, and nil when
    /// `removeFromServer` found no connection to remove them over.
    public func shutDownHelper(removeFromServer: Bool) async -> [String]? {
        let stream = helper
        helper = nil
        await stream?.stop()
        guard removeFromServer else { return [] }
        guard let connection = await runtime.liveConnection() else { return nil }
        return await HelperDeployer.remove(connection: connection, locationID: locationID)
    }

    public func helperReport() async -> [String: Any]? {
        guard let helper else {
            guard let note = helperNote else { return nil }
            return ["state": "not running", "reason": note]
        }
        var out = await helper.report()
        if let deployment = helperDeployment {
            out["verifiedBy"] = deployment.verifiedBy
            out["uploadedThisConnection"] = deployment.uploaded
            if !deployment.removedStale.isEmpty { out["removedStale"] = deployment.removedStale }
        }
        return out
    }

    private func runSweep(full: Bool) async throws -> LocationRuntime.ChangeApplication {
        guard await runtime.allowsExecChannel(), let master = await runtime.execMaster() else {
            throw RemoteSweep.Failure.noExecChannel("the location is offline")
        }
        let probe = await runtime.probeForSweep()
        let set = try await runtime.currentRootSet()
        let split = set.sweepRoots()

        // A root whose bytes are not valid UTF-8 cannot travel through `set --`, which is
        // a String pipeline end to end (docs/design/security.md). It is listed at tier 0
        // in the same cycle instead, so it is watched rather than dropped; nothing about
        // the sweep is weakened for the rest of the tree. `SweepPlan.partitionRoots` is
        // the rule itself, so the sweep scenarios and the agent make the same split of the
        // same roots.
        let partition = SweepPlan.partitionRoots(
            shallow: split.shallow, recursive: split.recursive)
        let shallow = partition.shallow
        let recursive = partition.recursive
        let awkward = partition.tierZero

        // The window is elapsed time on **our** clock applied to the **server's** stamp,
        // never the Mac's wall clock measured against a server timestamp: the second form
        // folds the whole clock difference into the window, and a server a few minutes
        // behind would then be swept with a window of nothing. The arithmetic is
        // `SweepWindow.forCycle`'s, which the sweep scenarios in
        // Tests/ServerModelTests/SweepScenarios.swift exercise, and the clock is
        // `sweepServerTimeTaken()`'s.
        let stored = await runtime.sweepServerTime()
        let taken = await runtime.sweepServerTimeTaken()
        let window = SweepWindow.forCycle(
            lastAppliedServerTime: stored, takenAt: taken?.at,
            now: taken?.now ?? environment.clock.now(),
            clockSkewSeconds: clockSkewSeconds, full: full)

        let flavour: FindFlavour
        switch probe?.findFlavour {
        case "gnu": flavour = .gnu
        case "busybox": flavour = .busybox
        default: flavour = .bsd
        }
        // The recursive watch of kept subtrees skips excluded subtrees, which at tier 1
        // is `find`'s own `-path <glob> -prune`. Only exclusions that
        // really sit inside a pinned subtree are sent: one outside a pin prunes nothing
        // and would only lengthen the argv.
        let excluded = (try? await runtime.excludedSweepPaths()) ?? []
        let plan = SweepPlan(
            shallowRoots: shallow, recursiveRoots: recursive, excluded: excluded,
            flavour: flavour,
            takesCmin: probe?.findTakesCmin ?? false,
            takesPrintf: probe?.findTakesPrintf ?? false,
            windowMinutes: full && stored == nil ? nil : window.minutes)

        let root = try await runtime.canonicalRoot()
        let outcome = try await RemoteSweep.run(
            master: master, canonicalRoot: root, plan: plan,
            timeout: full ? 900 : 300, clock: environment.clock,
            locationID: locationID, full: full)

        var application = await runtime.applySweepHits(
            outcome.hits, goneRoots: outcome.goneRoots, unreadable: outcome.unreadable)
        // The server time is stored once the sweep's results have been applied to the
        // index, never before. A truncated sweep stores nothing, so the next window still
        // covers what this one missed, and neither does one with a hit whose listing the
        // connection failed: the change the hit was for is in no row, and a window opened
        // at this sweep's time would never find it again. A directory that failed for a
        // reason of its own holds nothing back, since the index keeps its error until it
        // lists (`LocationRuntime.listOne`).
        if let serverTime = outcome.serverTime, !outcome.truncated {
            let lost = application.listingsLostToTheConnection
            if lost == 0 {
                await runtime.setSweepServerTime(serverTime)
            } else {
                Log.agent.notice(
                    "\(self.locationID, privacy: .public): \(lost, privacy: .public) listing(s) failed on the connection; the sweep's server time is not stored"
                )
            }
        }
        for path in awkward {
            application.absorb(await runtime.listOne(path))
        }
        return application
    }

    // MARK: Status

    /// `continuousNow` is a parameter so a scenario can ask what the schedule says at a
    /// moment of its choosing - eleven minutes after the last touch, say - rather than
    /// living through it. It is a reading of the clock that counts sleep, which the
    /// schedule and the ladder are measured on, and every caller in the agent takes the
    /// default. The history's times are on that clock too and are given as wall-clock
    /// times of day, counted back from the wall clock as it reads now.
    public func status(continuousNow: Double? = nil) async -> [String: Any] {
        let now = continuousNow ?? self.continuousNow
        let wallClock = environment.clock.now()
        let elapsedClock = self.continuousNow
        func timeOfDay(_ moment: Double) -> Double { wallClock - (elapsedClock - moment) }
        var out: [String: Any] = [
            "tier": ladder.tier.rawValue,
            "watchMode": watchMode.rawValue,
            "cycles": cycles,
            "intervalSeconds": PollSchedule.interval(
                lastTouch: lastTouch, now: now,
                lastCycleSeconds: lastCycleSeconds),
            "active": PollSchedule.isActive(lastTouch: lastTouch, now: now),
            "sweepUsesMmin": ladder.sweepUsesMmin,
            "paused": paused,
        ]
        if let backoff = PollSchedule.backoffNote(
            lastTouch: lastTouch, now: now,
            lastCycleSeconds: lastCycleSeconds)
        {
            out["intervalNote"] = backoff
        }
        if let note = ladder.note { out["note"] = note }
        if let note = helperNote, ladder.note == nil { out["note"] = note }
        // The climb-back, so `status` says a downgrade is temporary and when it ends
        // rather than reading as a verdict.
        if let expires = ladder.transientHoldExpiresAt {
            let remaining = max(0, (expires - now).rounded(.up))
            out["retryingHigherTierInSeconds"] = remaining
            // The note the failure wrote counted down from the moment it happened; what a
            // reader wants is the countdown from now.
            if let note = ladder.note, let cut = note.range(of: "; retrying in") {
                out["note"] = String(note[..<cut.lowerBound]) + "; retrying in \(Int(remaining)) s"
            }
        }
        // A permanent verdict is decided again when it expires or the next connection
        // comes up, whichever is first; `status` says when the first of those is due.
        if let expires = ladder.permanentHoldExpiresAt {
            out["permanentRecheckInSeconds"] = max(0, (expires - now).rounded(.up))
        }
        if clockSkewSeconds != 0 { out["clockSkewSeconds"] = clockSkewSeconds }
        if heldForReconcile { out["heldForReconcile"] = true }
        if cyclesHeldForReconcile > 0 { out["cyclesHeldForReconcile"] = cyclesHeldForReconcile }
        if queuedEvents > 0 { out["queuedHelperEvents"] = queuedEvents }
        if !ladder.downgrades.isEmpty {
            // A permanent downgrade that a connection or its 30 minutes have lifted is
            // history, like a transient one, and says so: `lifted` rather than
            // `permanent`, so nothing reads it as a verdict still in force.
            //
            // A failure repeated in a row is one entry: `count` times, the last at `at`
            // and the first at `firstAt`. The keys are only added to, and `at` keeps its
            // meaning, so a CLI from before the count still reads the entry, as one
            // failure at its last time.
            out["downgrades"] = ladder.downgrades.map {
                var entry: [String: Any] = [
                    "from": $0.from.rawValue, "to": $0.to.rawValue, "reason": $0.reason,
                    "at": timeOfDay($0.at),
                    "permanence": $0.liftedAt == nil ? $0.permanence.rawValue : "lifted",
                    "count": $0.count,
                ]
                if let lifted = $0.liftedAt { entry["liftedAt"] = timeOfDay(lifted) }
                if $0.count > 1 { entry["firstAt"] = timeOfDay($0.firstAt) }
                return entry
            }
        }
        if !lastOutcome.isEmpty { out["lastCycle"] = lastOutcome }
        if let helper = await helperReport() { out["helper"] = helper }
        return out
    }

    public func currentTier() -> ChangeDetectionLadder.Tier { ladder.tier }

    // MARK: The reconcile walk

    /// Holds change detection for the reconcile walk against the replica
    /// (docs/design/item-index.md), and returns once a cycle or a helper batch already
    /// under way has finished: nothing lists beside the walk. `DomainManager` holds a
    /// location that starts with `meta.reconciling` set before its first cycle, and
    /// `sshdrive debug reconcile --force` before it sets the flag.
    public func holdForReconcile() async {
        reconcileHoldSerial += 1
        heldForReconcile = true
        eventsHeldForReconcile = true
        while cycleInProgress || applyingQueue {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    /// The walk has cleared `meta.reconciling`. The helper's events that waited are applied
    /// in the order they came, and then one full sweep runs at once: for what the held
    /// cycles did not list, and for the rows the walk wrote from the replica, which can
    /// hold an item the server deleted. The cycles wait for the events because a listing
    /// made before a waiting rename was applied reads it as a deletion and a new item.
    public func releaseAfterReconcile() async {
        let serial = reconcileHoldSerial
        eventsHeldForReconcile = false
        await applyQueuedEvents()
        requestFullSweep(reason: "the reconcile walk")
        guard serial == reconcileHoldSerial else { return }
        heldForReconcile = false
        requestCycleNow()
    }

    private func resumeIdleWaiters() {
        guard !cycleInProgress, !applyingQueue, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
