import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Testing
import XPCProtocols

/// The agent's side of the install and upgrade lifecycle: the login item after a
/// bundle replacement, the window `unregister()` returns inside, and the nickname
/// that renames a domain in place (`docs/design/testing.md`).
///
/// These are the `VM`-anchored ones. What runs here is the **state machine** our code
/// reasons about. That `SMAppService` really behaves this way - `register()` does not
/// repair a registration whose bundle was replaced, and `unregister()` returns before
/// launchd has dropped the job - was measured on the VM on macOS 26.4 (2026-09-04 and
/// 2026-09-05) and is recorded in `docs/quirks/macos.md`.
extension AgentScenarios {

    @Suite struct LifecycleScenarios {

        /// The login item after a replacement.
        ///
        /// Registration is idempotent but not self-repairing: once the bundle has been deleted
        /// and put back (a Homebrew upgrade, or any `rm -rf` plus copy), launchd's
        /// background-task record still names the old bundle and every spawn fails with "Could
        /// not find and/or execute program specified by service", while `register()` keeps
        /// returning success because the item is still, as far as it is concerned, enabled.
        /// Only `unregister()` clears the record.
        @Test func registerAloneDoesNotRepairAReplacedBundle() async {
            let loginItem = FakeLoginItem()
            let launchd = FakeLaunchd()
            let clock = VirtualAgentClock(autoAdvance: true)

            AgentLifecycle.register(loginItem: loginItem)
            #expect(loginItem.status() == "enabled")

            loginItem.markBundleReplaced()
            AgentLifecycle.register(loginItem: loginItem)
            #expect(loginItem.status() == "enabled", "it still *says* enabled")
            #expect(loginItem.isBroken, "register() alone does not repair it")

            let outcome = await AgentLifecycle.unregisterAndWait(
                loginItem: loginItem, launchd: launchd, uid: 501, clock: clock)
            #expect(outcome.unregistered)
            #expect(!loginItem.isBroken, "only the unregister path clears the record")
            AgentLifecycle.register(loginItem: loginItem)
            #expect(loginItem.status() == "enabled")
            #expect(loginItem.calls == [.register, .register, .unregister, .register])
        }

        /// `unregister` waits for launchd.
        ///
        /// `unregister()` returns, and `SMAppService.status` reports `notRegistered`, before
        /// launchd has dropped the job. A `register()` that lands inside that window leaves the
        /// job holding a launch constraint captured from the previous bundle's signature: every
        /// spawn dies with `Launch Constraint Violation`, launchd retries on a 10 s throttle for
        /// ever, and the mach service never comes back. `SMAppService.status` cannot see this,
        /// so the job itself is asked - `launchctl print` answers non-zero once it is gone.
        ///
        /// The job being gone is not a sufficient condition either. Measured on 26.4.1
        /// (2026-09-23): the poll said gone after 7 ms, the register 110 ms later was
        /// constrained anyway, and about 5 s between the two worked. So a grace follows the
        /// last probe, on the clock.
        @Test func theUnregisterRolePollsUntilTheJobIsGone() async {
            let loginItem = FakeLoginItem()
            let launchd = FakeLaunchd(probesBeforeGone: 7)
            let clock = VirtualAgentClock(autoAdvance: true)

            let outcome = await AgentLifecycle.unregisterAndWait(
                loginItem: loginItem, launchd: launchd, uid: 501, clock: clock)
            #expect(outcome.unregistered)
            #expect(outcome.gone, "it waited for launchd, not for SMAppService")
            #expect(launchd.probes == 8, "seven answers of yes, then the one that says no")
            #expect(
                loginItem.status() == "not registered",
                "the status said this from the first probe, which is exactly why it is not the test")
            #expect(
                clock.requestedSleeps == Array(repeating: 0.2, count: 7)
                    + [AgentLifecycle.unregisterGraceSeconds],
                "the grace is waited after the last probe, not before it")

            // And it gives up rather than blocking the cask's postflight for ever. A job
            // launchd never let go of gets no grace: there is nothing to be graceful about.
            let stuckClock = VirtualAgentClock(autoAdvance: true)
            let stuck = FakeLaunchd(probesBeforeGone: 10_000)
            let slow = await AgentLifecycle.unregisterAndWait(
                loginItem: FakeLoginItem(), launchd: stuck, uid: 501, clock: stuckClock,
                attempts: 150)
            #expect(slow.unregistered)
            #expect(!slow.gone, "30 s and then it says so")
            #expect(stuck.probes == 150)
            #expect(
                stuckClock.requestedSleeps == Array(repeating: 0.2, count: 150),
                "and the give-up path gives up")
        }

        /// A launch repairs a constrained registration.
        ///
        /// `unregister()` returns before launchd has dropped the job, and a `register()`
        /// inside that window leaves the job carrying the previous bundle's launch
        /// constraint; this is that from the other side. The cask's postflight unregisters
        /// and then opens the app, and on 26.4.1 (2026-09-23) the two landed 110 ms apart:
        /// the registration the `open -g` made carried the launch constraint captured from
        /// the previous bundle's signature, every spawn died
        /// `EXC_CRASH SIGKILL (Code Signature Invalid)`, launchd retried every 10 s for
        /// ever, and the mach service accepted the CLI's connection and answered no
        /// command - so `doctor` said "the agent answered the connection but not the
        /// command in time" and `add` said "The application cannot be used right now".
        ///
        /// Nothing in `register()`, `SMAppService.status` or the mach lookup reports that
        /// state. Asking the agent a question and not getting an answer is the only thing that
        /// does, so the launch asks, and repairs it with the same pair the postflight runs.
        @Test func aLaunchRepairsAConstrainedRegistration() async {
            let clock = VirtualAgentClock(autoAdvance: true)
            let loginItem = FakeLoginItem(clock: clock)
            let launchd = FakeLaunchd(probesBeforeGone: 2)
            let reachable: @Sendable () async -> Bool = { [loginItem] in !loginItem.isConstrained }

            // The postflight's unregister, and then the app launch on its heels.
            try? loginItem.unregister()
            let answered = await AgentLifecycle.registerAndVerify(
                loginItem: loginItem, launchd: launchd, uid: 501, clock: clock,
                reachable: reachable)

            #expect(answered, "the second registration is reachable")
            #expect(
                loginItem.calls == [.unregister, .register, .unregister, .register],
                "the repair is unregister-then-register, not a second register")
            #expect(!loginItem.isConstrained)
            #expect(
                clock.requestedSleeps.contains(AgentLifecycle.unregisterGraceSeconds),
                "and the grace is what makes the second registration a healthy one")

            // A launch that finds a healthy agent registers once and touches nothing else.
            let healthyClock = VirtualAgentClock(autoAdvance: true)
            let healthy = FakeLoginItem(clock: healthyClock)
            let healthyLaunchd = FakeLaunchd()
            let up = await AgentLifecycle.registerAndVerify(
                loginItem: healthy, launchd: healthyLaunchd, uid: 501, clock: healthyClock,
                reachable: { true })
            #expect(up)
            #expect(healthy.calls == [.register], "no unregister on the ordinary launch")
            #expect(healthyLaunchd.probes == 0)
            #expect(healthyClock.requestedSleeps.isEmpty, "and it waits for nothing")

            // A registration that still fails after one repair gets another: on macOS 26.4.1
            // a register made 100 ms after the grace died the same way and the second
            // repair started the agent (2026-09-23).
            let twiceClock = VirtualAgentClock(autoAdvance: true)
            let twice = FakeLoginItem(clock: twiceClock)
            let secondRepair = await AgentLifecycle.registerAndVerify(
                loginItem: twice, launchd: FakeLaunchd(), uid: 501, clock: twiceClock,
                reachable: { [twice] in twice.calls.filter { $0 == .register }.count >= 3 })
            #expect(secondRepair, "the second repair is tried and is enough")
            #expect(
                twice.calls == [.register, .unregister, .register, .unregister, .register],
                "two repairs, then reachable")

            // An agent that never answers is reported after a bounded number of repairs.
            let deadClock = VirtualAgentClock(autoAdvance: true)
            let dead = FakeLoginItem(clock: deadClock)
            let stillDown = await AgentLifecycle.registerAndVerify(
                loginItem: dead, launchd: FakeLaunchd(), uid: 501, clock: deadClock,
                reachable: { false })
            #expect(!stillDown)
            #expect(
                dead.calls.filter { $0 == .unregister }.count == AgentLifecycle.repairAttempts,
                "repaired repairAttempts times, then reported")
        }

        /// A launch sweeps a stale LaunchServices record and rebuilds its own.
        ///
        /// Measured on macOS 27.0 (2026-09-23). The app is opened once from the DMG, the
        /// volume is detached, and LaunchServices keeps a record for
        /// `/Volumes/SSH Drive/SSH Drive.app` under the app identifier. While that record
        /// is there every registration of the installed bundle is answered `Registration
        /// succeeded, but did not actually register anything new; returning existing
        /// bundle`, so PlugInKit never sees the appex: `pluginkit -m` prints nothing,
        /// `doctor` fails "extension registered", and `add` says "The application cannot
        /// be used right now", while the agent itself answers fine.
        ///
        /// So the launch asks PlugInKit, and when the answer is nothing it runs
        /// `lsregister -u` on every record path that is not the installed bundle, then
        /// `lsregister -f -R -trusted` on the bundle once, and waits briefly for the appex
        /// to appear. Measured on 27.0 (2026-09-23), `pkd` logged `Created plugin` 16 ms
        /// after `lsregister` returned.
        @Test func aLaunchSweepsAStaleLaunchServicesRecord() async {
            let clock = VirtualAgentClock(autoAdvance: true)
            let bundle = FakeBundle(version: (27, 0, 0))
            bundle.setStaleLaunchServicesRecord(
                atPath: "/Volumes/SSH Drive/SSH Drive.app",
                revealing: "org.shirls.sshdrive.fileprovider(0.1.8)")

            let registered = await AgentLifecycle.ensureExtensionRegistered(
                inspector: bundle, clock: clock)

            #expect(registered, "the stale record goes and PlugInKit then has the appex")
            #expect(
                bundle.unregisteredRecords == ["/Volumes/SSH Drive/SSH Drive.app"],
                "the detached volume's record, and only it")
            #expect(
                bundle.launchServicesRecords == ["/Applications/SSH Drive.app"],
                "the installed bundle's own record is left alone")
            #expect(bundle.forcedRegistrations == 1, "one forced registration per launch")
            #expect(
                bundle.plugInRegistration(bundleID: SSHDriveIdentifiers.extensionBundleID)
                    == "org.shirls.sshdrive.fileprovider(0.1.8)")
            #expect(
                clock.requestedSleeps == [AgentLifecycle.plugInRegistrationPollSeconds],
                "it polls rather than sleeping the whole window out")

            // A launch that finds the extension registered leaves LaunchServices alone.
            let healthyClock = VirtualAgentClock(autoAdvance: true)
            let healthy = FakeBundle(version: (27, 0, 0))
            healthy.launchServicesRecords = ["/Applications/SSH Drive.app"]
            healthy.setPlugInRegistration("org.shirls.sshdrive.fileprovider(0.1.8)")
            let up = await AgentLifecycle.ensureExtensionRegistered(
                inspector: healthy, clock: healthyClock)
            #expect(up)
            #expect(healthy.forcedRegistrations == 0, "nothing is forced on an ordinary launch")
            #expect(healthy.unregisteredRecords.isEmpty, "and no record is dropped")
            #expect(healthyClock.requestedSleeps.isEmpty, "and it waits for nothing")

            // An lsregister that will not run is reported, not retried.
            let deadClock = VirtualAgentClock(autoAdvance: true)
            let dead = FakeBundle(version: (27, 0, 0))
            dead.forceSucceeds = false
            let failed = await AgentLifecycle.ensureExtensionRegistered(
                inspector: dead, clock: deadClock)
            #expect(!failed)
            #expect(dead.forcedRegistrations == 1)
            #expect(deadClock.requestedSleeps.isEmpty)

            // And one that runs without the appex appearing gives the window up rather
            // than the launch.
            let slowClock = VirtualAgentClock(autoAdvance: true)
            let slow = FakeBundle(version: (27, 0, 0))
            let never = await AgentLifecycle.ensureExtensionRegistered(
                inspector: slow, clock: slowClock)
            #expect(!never)
            #expect(slow.forcedRegistrations == 1, "still one, after the wait as before it")
            #expect(
                slowClock.requestedSleeps
                    == Array(
                        repeating: AgentLifecycle.plugInRegistrationPollSeconds,
                        count: Int(
                            AgentLifecycle.plugInRegistrationTimeoutSeconds
                                / AgentLifecycle.plugInRegistrationPollSeconds)),
                "bounded by plugInRegistrationTimeoutSeconds")

            // What the sweep reads: `lsregister -dump`, in the shape 27.0 prints it -
            // a trailing store id on every path, records separated by dashes, and other
            // identifiers and a volume's own record in between.
            let dump = """
                --------------------------------------------------------------------------------
                bundle id:                  SSH Drive (0x1540)
                container:                  /Volumes/SSH Drive (0x18)
                path:                       /Volumes/SSH Drive/SSH Drive.app (0x25f4)
                name:                       SSH Drive
                identifier:                 org.shirls.sshdrive
                codeInfoID:                 org.shirls.sshdrive
                --------------------------------------------------------------------------------
                bundle id:                  Mail (0x1544)
                path:                       /System/Applications/Mail.app (0x2600)
                identifier:                 com.apple.mail
                --------------------------------------------------------------------------------
                bundle id:                  SSH Drive (0x15ac)
                container:                  / (0x4)
                path:                       /Applications/SSH Drive.app (0x266c)
                name:                       SSH Drive
                identifier:                 org.shirls.sshdrive
                --------------------------------------------------------------------------------
                container id:               /Volumes/SSH Drive (0x18)
                path:                       /Volumes/SSH Drive (0x25e4)
                --------------------------------------------------------------------------------
                """
            #expect(
                LaunchServicesDump.recordPaths(
                    in: dump, identifier: SSHDriveIdentifiers.appBundleID)
                    == ["/Volumes/SSH Drive/SSH Drive.app", "/Applications/SSH Drive.app"],
                "both records under our identifier, and neither of the others")
            #expect(
                LaunchServicesDump.recordPaths(in: "", identifier: SSHDriveIdentifiers.appBundleID)
                    .isEmpty)
        }

        /// `doctor` reads the LaunchServices records only when the extension is
        /// not registered.
        ///
        /// A LaunchServices record for a second copy of the app answers every registration
        /// of the installed one (macOS 27.0, 2026-09-23), but it matters only while it
        /// stops PlugInKit discovering the appex, and `lsregister -dump` takes 3.5 s from
        /// a terminal and more from the agent on 27.0. So the "launch services records"
        /// check takes the answer the "extension registered" check gets from PlugInKit:
        /// with a line there it passes without the dump, and with nothing there it dumps
        /// and names every record that is not the installed bundle, as the launch does.
        @Test func doctorReadsTheRecordsOnlyForAnUnregisteredExtension() {
            let registered = FakeBundle(version: (27, 0, 0))
            registered.launchServicesRecords = [
                "/Applications/SSH Drive.app", "/Volumes/SSH Drive/SSH Drive.app",
            ]
            let line = "org.shirls.sshdrive.fileprovider(0.1.11)"
            registered.setPlugInRegistration(line)
            let passed = AgentLifecycle.recordsCheck(
                inspector: registered,
                extensionRegistration: registered.plugInRegistration(
                    bundleID: SSHDriveIdentifiers.extensionBundleID))
            #expect(passed.ok, "a registered extension passes the check")
            #expect(!passed.swept)
            #expect(passed.detail == "not checked: the extension is registered")
            #expect(passed.remedy == nil)
            #expect(registered.recordDumps == 0, "and lsregister -dump is never run")

            // Unregistered, with a record for the detached DMG: the dump runs once and the
            // stray record is named with the command that drops it.
            let stale = FakeBundle(version: (27, 0, 0))
            stale.setStaleLaunchServicesRecord(
                atPath: "/Volumes/SSH Drive/SSH Drive.app", revealing: line)
            let failed = AgentLifecycle.recordsCheck(
                inspector: stale,
                extensionRegistration: stale.plugInRegistration(
                    bundleID: SSHDriveIdentifiers.extensionBundleID))
            #expect(!failed.ok)
            #expect(failed.swept)
            #expect(stale.recordDumps == 1, "one dump")
            #expect(
                failed.detail
                    == "/Applications/SSH Drive.app; also registered: /Volumes/SSH Drive/SSH Drive.app")
            #expect(
                failed.remedy?.contains(
                    "\(AgentLifecycle.lsregisterPath) -u \"/Volumes/SSH Drive/SSH Drive.app\"")
                    == true)
            #expect(stale.unregisteredRecords.isEmpty, "doctor reports, it does not repair")

            // Unregistered with only the installed bundle's own record: the dump runs and
            // finds nothing to accuse, so the cause is elsewhere (quarantine, say).
            let clean = FakeBundle(version: (27, 0, 0))
            clean.launchServicesRecords = ["/Applications/SSH Drive.app"]
            let alone = AgentLifecycle.recordsCheck(inspector: clean, extensionRegistration: nil)
            #expect(alone.ok)
            #expect(alone.swept)
            #expect(alone.detail == "/Applications/SSH Drive.app")
            #expect(clean.recordDumps == 1)
        }

        /// The other half of the login item after a replacement - the upgrade handover
        /// never takes a half-copied bundle.
        ///
        /// docs/design/packaging.md: the agent waits until the bundle at its path is readable, its
        /// `Info.plist` parses, and its main executable is a **different inode** from the one it
        /// is running. The inode test is what makes a `brew reinstall` of the same version
        /// terminate: `ditto` of an identical tree still produces a new file.
        @Test func theHandoverWaitsForAWholeBundle() async {
            let bundle = FakeBundle()
            let executable = bundle.executableURL
            let bundlePath = AgentLifecycle.bundleURL(forExecutable: executable)
            bundle.setInode(1000, atPath: executable.path)

            // Same inode: nothing has been replaced.
            #expect(
                !AgentLifecycle.replacementIsReady(
                    executable: executable, bundle: bundlePath, originalInode: 1000,
                    inspector: bundle))

            // A new inode, but the Info.plist is not there yet - the copy is half done.
            bundle.setInode(1001, atPath: executable.path)
            #expect(
                !AgentLifecycle.replacementIsReady(
                    executable: executable, bundle: bundlePath, originalInode: 1000,
                    inspector: bundle))

            // Someone else's bundle at our path is not ours to hand over to.
            bundle.setBundleIdentifier("com.example.other", atPath: bundlePath.path)
            #expect(
                !AgentLifecycle.replacementIsReady(
                    executable: executable, bundle: bundlePath, originalInode: 1000,
                    inspector: bundle))

            bundle.setBundleIdentifier(SSHDriveIdentifiers.appBundleID, atPath: bundlePath.path)
            #expect(
                AgentLifecycle.replacementIsReady(
                    executable: executable, bundle: bundlePath, originalInode: 1000,
                    inspector: bundle))
        }

        /// A nickname renames the domain in place.
        ///
        /// Measured 2026-09-05: `add(domain)` with the identifier the system already
        /// holds and a new `displayName` renames the domain in place. Nothing is
        /// removed first - deliberately, since removing the domain is exactly what
        /// would throw the cache and the pending uploads away - so the materialized
        /// set and the pending upload are untouched and nothing is re-fetched.
        @Test func aNicknameRenamesTheDomainInPlace() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas")
            _ = try await harness.manager.runtime(for: location)
            try await harness.manager.addDomain(for: location)

            harness.replica.setMaterialized(["item-1", "item-2", "item-3", "item-4"],
                                            locationID: location.id)
            harness.replica.setPending(["item-5"], locationID: location.id)
            harness.replica.resetCalls()

            let report = try await harness.control(
                "set", ["name": "nas", "key": "nickname", "value": "photos"])
            #expect(report["changed"] as? Bool == true)
            #expect(report["name"] as? String == "photos")

            let domains = harness.replica.domainList
            #expect(domains.count == 1, "one domain, renamed - not removed and re-added")
            #expect(domains.first?.identifier == location.id, "the same identifier")
            #expect(domains.first?.displayName == "photos")
            #expect(
                !harness.replica.calls.contains { if case .removeDomain = $0 { return true } else { return false } },
                "nothing is removed first, which is what keeps the cache")

            let materialized = await harness.replica.materializedIdentifiers(locationID: location.id)
            #expect(materialized?.count == 4, "the materialized set is unchanged")
            let pending = await harness.replica.pendingItems(locationID: location.id)
            #expect(
                pending == [PendingItem(identifier: "item-5", isUploading: true, isDownloading: false)],
                "the pending upload is still pending")
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// SIGTERM exits 0, and `agent stop` shuts every master.
        ///
        /// What the servers and macOS do: a restarted location can hold **two** masters,
        /// and the second runs with no control socket at all, so nothing socket-based
        /// can see it; a master whose socket has already been unlinked cannot be reached
        /// by `ssh -O exit` at all - only its pid can; a name-only sweep of `$TMPDIR`
        /// would delete the package's own test databases, so each candidate is `lstat`ed
        /// for `S_IFSOCK`; and `pgrep` counts zombies, so "did I kill it" is not
        /// answerable from `pgrep` alone. What a wrong exit status costs: launchd
        /// restarts the *old* bundle and `register()` will not repair it (measured on
        /// macOS 26.4, 2026-09-04).
        ///
        /// Two ways of asking the same question, and they must not be two answers. The
        /// cask's `uninstall` stanza sends TERM; `sshdrive agent stop` is the CLI. Both run
        /// `AgentLifecycle.shutdownAndExit`: every location's master down first, then exit
        /// **0**, because the plist sets `KeepAlive` with `SuccessfulExit` false and the
        /// default disposition for TERM is death by signal - which launchd reads as a crash
        /// and restarts at once, from whatever bundle is at the path, which mid-upgrade is
        /// the old one about to be deleted.
        ///
        /// The `ssh` half of the shutdown - `-O exit`, then the pid from `-O check`, then
        /// the argv match for a master with no socket - is tested in
        /// `Tests/ServerModelTests/MasterScenarios.swift`, against the `FakeSSH` stub. What
        /// is asserted here is the agent-side orchestration: that the shutdown reaches
        /// every location, that the sweep runs after every transport is down and not
        /// before, and that the exit status is 0.
        @Test func terminationShutsEveryMasterAndExitsZero() async throws {
            let harness = try AgentHarness()
            let first = try await harness.addLocation(nickname: "nas")
            let second = try await harness.addLocation(nickname: "backups", host: "other")
            _ = try await harness.manager.runtime(for: first)
            _ = try await harness.manager.runtime(for: second)
            // The two timers a mounted location carries would otherwise have a cycle in
            // flight during the shutdown, and a transport call from one legitimately
            // connects - which is right, and is not what this scenario is about.
            for location in [first, second] {
                await harness.manager.detector(locationID: location.id)?.stop()
                await harness.manager.evictor(locationID: location.id)?.stop()
            }
            await harness.quiesceConnects()
            let masters = harness.launcher.connections
            #expect(masters.count == 2, "two locations, two masters")

            // The order is the rule: an exit that came first would leave both `ssh -N`
            // processes holding connections, with control sockets the next start unlinks
            // out from under them.
            let mastersDownAtExit = OrderLatch()
            harness.endpoint.onTerminate { _ in
                mastersDownAtExit.set(masters.allSatisfy { $0.shutdownCount == 1 })
            }

            let summary = await AgentLifecycle.shutdownAndExit(
                reason: "SIGTERM from the cask's uninstall stanza", manager: harness.manager,
                environment: harness.environment)

            #expect(
                harness.endpoint.statuses == [AgentLifecycle.exitStatus],
                "one exit, status 0 - anything else is a crash to launchd")
            #expect(AgentLifecycle.exitStatus == 0)
            #expect(summary.locations == 2, "every location, not the ones that answered")
            #expect(summary.gates == 2)
            #expect(masters.allSatisfy { $0.shutdownCount == 1 }, "every master shut down")
            #expect(mastersDownAtExit.value == true, "and they were down *before* the exit")
            #expect(
                summary.straySweepRan,
                "then the argv sweep, for a second master with no socket and an unlinked socket")

            // `agent stop` taking every master, from the agent's side. One location has
            // been restarted, so it holds a master the agent has lost track of: the first
            // connection died without an `-O exit` (a master whose socket was unlinked is
            // the same shape) and a second took its place. `agent stop` replies first - the
            // CLI is waiting on it and `-O exit` against an unreachable server takes
            // seconds - and the exit still follows.
            let stopHarness = try AgentHarness()
            let restarted = try await stopHarness.addLocation(nickname: "nas")
            _ = try await stopHarness.manager.runtime(for: restarted)
            await stopHarness.manager.detector(locationID: restarted.id)?.stop()
            await stopHarness.manager.evictor(locationID: restarted.id)?.stop()
            let gate = try #require(await stopHarness.manager.gate(locationID: restarted.id))
            stopHarness.launcher.live?.killMaster()
            await gate.drop(reason: "the master was killed")
            // The second *master*, not the second attempt: the launcher counts an attempt
            // when it starts one and hands the connection over when it is finished, so a
            // scenario that waits for the count reads `connections` while the master it
            // wants is still being made.
            await stopHarness.settle { stopHarness.launcher.connections.count == 2 }
            await stopHarness.quiesceConnects()
            let restartedMasters = stopHarness.launcher.connections
            #expect(restartedMasters.count == 2, "the location holds a second master")

            let reply = try await stopHarness.control("agent.stop")
            #expect(reply["stopping"] as? Bool == true, "the reply is sent first")
            await stopHarness.settle { !stopHarness.endpoint.statuses.isEmpty }
            #expect(
                stopHarness.endpoint.statuses == [AgentLifecycle.exitStatus],
                "`agent stop` takes exactly the same path as TERM")
            #expect(
                restartedMasters.allSatisfy { $0.shutdownCount == 1 },
                "every master of every location, the one a restart left behind included")
            // What reaches a master this agent can no longer name is the argv sweep, and
            // it runs after every transport above is down and only there: a master the
            // agent still means to use looks exactly like a stray one. The kill itself -
            // `-O exit`, then the pid from `-O check`, then the argv match - is tested in
            // `Tests/ServerModelTests/MasterScenarios.swift`.
            let stopSummary = await stopHarness.manager.shutdownAll()
            #expect(stopSummary.straySweepRan)
            #expect(stopSummary.locations == 0, "and by then there is nothing left to shut down")
        }

        /// Stranded domains are removed, and only when `config.json` says so.
        ///
        /// A domain no location owns is removed on start: it is what a `brew uninstall`
        /// without `sshdrive remove --all` leaves behind. A config that is there and cannot
        /// be read says nothing about which locations exist - a permission refusal, a file
        /// cut short, a schema from a newer build - and removing on it would take every
        /// replica and pending upload with it, so nothing is removed.
        @Test func strandedDomainsGoButAnUnreadableConfigRemovesNothing() async throws {
            let harness = try AgentHarness()
            let owned = try await harness.addLocation(nickname: "owned")
            // Not mounted: this scenario is about the domain pass, not about connecting.
            try await harness.manager.mutateConfiguration { file in
                for index in file.locations.indices { file.locations[index].mounted = false }
            }
            let ownedDomain = ReplicaDomain(identifier: owned.id, displayName: "owned")
            let stranded = ReplicaDomain(identifier: UUID().uuidString, displayName: "gone")
            try await harness.replica.addDomain(ownedDomain, testingModes: [])
            try await harness.replica.addDomain(stranded, testingModes: [])

            // Unreadable: the bytes of a config cut short. A fresh store, so nothing cached
            // from the writes above stands in for the file.
            let configURL = try harness.environment.container.configURL()
            let whole = try Data(contentsOf: configURL)
            try whole.prefix(whole.count / 2).write(to: configURL)
            await harness.manager.startLocations(ConfigAccess(store: ConfigStore(url: configURL)))
            let afterUnreadable = Set(try await harness.replica.domains().map(\.identifier))
            #expect(
                afterUnreadable == [owned.id, stranded.identifier],
                "a config that cannot be read removes no domain at all")

            // Readable again: the stranded one goes and the owned one stays.
            try whole.write(to: configURL)
            await harness.manager.startLocations(ConfigAccess(store: ConfigStore(url: configURL)))
            let afterReadable = Set(try await harness.replica.domains().map(\.identifier))
            #expect(afterReadable == [owned.id], "only the domain no location owns is removed")
        }

        /// The index directory of a location `config.json` no longer names goes at start, and
        /// only that: not an owned one, not a name that is no location id, and nothing at all
        /// while the config cannot be read.
        @Test func strandedIndexDirectoriesGoAtStart() async throws {
            let harness = try AgentHarness()
            let owned = try await harness.addLocation(nickname: "owned")
            try await harness.manager.mutateConfiguration { file in
                for index in file.locations.indices { file.locations[index].mounted = false }
            }
            let ownedDirectory = try harness.environment.container.createDomainDirectory(locationID: owned.id)
            let strandedDirectory = try harness.environment.container.createDomainDirectory(
                locationID: UUID().uuidString)
            try Data("index".utf8).write(to: strandedDirectory.appendingPathComponent("index.sqlite"))
            let foreign = try harness.environment.container.domainsURL().appendingPathComponent("notes")
            try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
            func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

            let configURL = try harness.environment.container.configURL()
            let whole = try Data(contentsOf: configURL)
            try whole.prefix(whole.count / 2).write(to: configURL)
            await harness.manager.startLocations(ConfigAccess(store: ConfigStore(url: configURL)))
            #expect(exists(strandedDirectory), "a config that cannot be read removes nothing")

            try whole.write(to: configURL)
            await harness.manager.startLocations(ConfigAccess(store: ConfigStore(url: configURL)))
            #expect(!exists(strandedDirectory), "no location owns it, so it goes")
            #expect(exists(ownedDirectory), "the owned location keeps its index")
            #expect(exists(foreign), "a name that is not a location id is never touched")
        }

        /// `remove --keep-files` removes the domain in the system's preserve-downloaded-data
        /// mode and reports the folder the system moved the files to; a plain `remove`
        /// removes everything and reports no folder (docs/design/cli.md).
        @Test func removeKeepFilesPreservesDownloadedDataAndReportsWhere() async throws {
            let harness = try AgentHarness()
            let kept = try await harness.addLocation(nickname: "photos")
            let gone = try await harness.addLocation(nickname: "scratch", host: "other")
            try await harness.manager.addDomain(for: kept)
            try await harness.manager.addDomain(for: gone)
            harness.replica.resetCalls()

            let keptReport = try await harness.control(
                "remove", ["name": "photos", "keepFiles": "true", "force": "true"])
            #expect(keptReport["removed"] as? [String] == ["photos"])
            #expect(
                harness.replica.calls.contains(
                    .removeDomain(identifier: kept.id, mode: .preserveDownloadedUserData)),
                "--keep-files asks for the preserve-downloaded-data mode")
            let preserved = keptReport["preserved"] as? [[String: String]] ?? []
            let expected = harness.replica.preservedPath(
                for: ReplicaDomain(identifier: kept.id, displayName: kept.displayName))
            #expect(preserved == [["name": "photos", "path": expected]],
                    "the folder the system chose is reported")

            harness.replica.resetCalls()
            let goneReport = try await harness.control(
                "remove", ["name": "scratch", "force": "true"])
            #expect(goneReport["removed"] as? [String] == ["scratch"])
            #expect(
                harness.replica.calls.contains(
                    .removeDomain(identifier: gone.id, mode: .removeAll)),
                "a plain remove throws the cache away")
            #expect((goneReport["preserved"] as? [[String: String]])?.isEmpty == true)
            #expect(harness.replica.domainList.isEmpty)
        }

        /// A change not uploaded yet stops `remove` in either mode, and the refusal
        /// says what that mode does with it.
        ///
        /// A plain `remove` throws the change away with the domain. Under `--keep-files`
        /// the system keeps the changed file in the folder it moves the downloaded files to
        /// (measured on macOS 27.2, 2026-12-09), and the server never gets it, so the
        /// refusal says that and not that the change would be dropped. `--force` then
        /// removes the domain in the preserve mode and reports the folder
        /// (docs/design/cli.md#remove).
        @Test func removeSaysWhatEachModeDoesWithAChangeNotUploaded() async throws {
            let harness = try AgentHarness()
            let docs = try await harness.addLocation(nickname: "docs")
            try await harness.manager.addDomain(for: docs)
            harness.replica.setPendingItems(
                [PendingItem(identifier: "edit-item", isUploading: true, isDownloading: false)],
                locationID: docs.id)
            harness.replica.resetCalls()
            let removedDomain = {
                harness.replica.calls.contains {
                    if case .removeDomain = $0 { return true } else { return false }
                }
            }
            func refusal(_ arguments: [String: String]) async -> String {
                do {
                    _ = try await harness.control("remove", arguments)
                    return "removed"
                } catch {
                    return error.localizedDescription
                }
            }

            #expect(
                await refusal(["name": "docs"])
                    == "docs has changes that are not uploaded yet, which removing it would "
                    + "drop. Wait, or pass --force.")
            #expect(
                await refusal(["name": "docs", "keepFiles": "true"])
                    == "docs has changes that are not uploaded yet, which --keep-files keeps "
                    + "on this Mac but never uploads. Wait, or pass --force.",
                "the system keeps the change under --keep-files, so it is not dropped")
            #expect(!removedDomain(), "a refusal removes no domain")
            #expect(
                try await harness.manager.configuration().locations.map(\.id) == [docs.id],
                "a refusal keeps the location")

            let forced = try await harness.control(
                "remove", ["name": "docs", "keepFiles": "true", "force": "true"])
            #expect(forced["removed"] as? [String] == ["docs"])
            #expect(
                harness.replica.calls.contains(
                    .removeDomain(identifier: docs.id, mode: .preserveDownloadedUserData)))
            let expected = harness.replica.preservedPath(
                for: ReplicaDomain(identifier: docs.id, displayName: docs.displayName))
            #expect(
                forced["preserved"] as? [[String: String]] == [["name": "docs", "path": expected]],
                "--force under --keep-files reports the folder the change went to")
        }

        /// `add` waits for the first deployment.
        ///
        /// What the servers do: the helper's stream does not survive its connection, and
        /// the deployment goes with it - so "nothing has settled" is an ordinary state and
        /// not a server's answer; and a `MaxSessions 2` server has one spare channel and
        /// the helper is what does not get it, which is one of the refusals the wait can
        /// end on.
        ///
        /// `add` prints one capability report and the user reads it as the truth about this
        /// server (docs/design/cli.md). The helper is deployed by the first change-detection
        /// cycle, which starts with the location, so the report would otherwise be written
        /// in the window where the tier has been chosen and the binary is still going up
        /// the wire - and that report described a sweep and blamed the server for it, ten
        /// seconds before `sshdrive status` said `helper 0.1.0` (2026-09-05). So the upload
        /// sentence is printed first, the wait happens, and the report comes last.
        ///
        /// The wait must be **bounded**: a server that will never answer costs `add` a few
        /// seconds and nothing more. That bound is `HelperSettle.addSeconds`, and it is
        /// measured on the injected clock here, so this scenario costs no real time at all.
        @Test func addWaitsBoundedForTheFirstDeployment() async throws {
            let resources = try Self.helperResources()
            defer { try? FileManager.default.removeItem(at: resources) }
            let harness = try AgentHarness()
            harness.bundle.helperResourcesURL = resources
            AgentRuntimeBootstrap.install(environment: harness.environment)
            defer {
                // The manifest is process-wide; put it back or every later scenario in the
                // suite would find a helper this build does not ship.
                harness.bundle.helperResourcesURL = nil
                AgentRuntimeBootstrap.install(environment: harness.environment)
            }
            harness.launcher.succeed(probe: CapabilityScenarios.shellProbe)
            let location = try await harness.addLocation(nickname: "nas", watchMode: .auto)
            let runtime = try await harness.manager.runtime(for: location)
            let detector = try #require(await harness.manager.detector(locationID: location.id))
            // The cycle loop is not what this is about; `settleHelper` drives the
            // deployment itself.
            await detector.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            await harness.quiesceConnects()

            let relay = RecordingRelay()
            harness.clock.autoAdvance = true
            let addReport = await LocationCommands.firstDeploymentReport(
                location: location, runtime: runtime, detector: detector, relay: relay)
            harness.clock.autoAdvance = false

            // docs/design/change-detection.md: the upload sentence names the directory the probe chose, and it
            // is said before the upload rather than after it.
            let notice = try #require(addReport.helperNotice)
            #expect(notice.contains(CapabilityScenarios.shellProbe.cacheDirectory))
            #expect(
                relay.noteIndex(containing: "upload a small helper binary") == 0,
                "the sentence is the first thing the terminal is told")
            let capabilities = try #require(addReport.capabilities)
            let addFeature = try #require(
                CapabilityScenarios.feature("change detection", in: capabilities))

            // "`status` ten seconds later agrees with it": the same ladder, the same
            // sentence. A report that disagreed with the `status` a user runs a moment
            // later is the failure this scenario is named for.
            harness.clock.advance(10)
            let rows = try await harness.control("status", ["name": "nas"])
            let row = try #require((rows["locations"] as? [[String: Any]])?.first)
            let statusCapabilities = try #require(row["capabilities"] as? [String: Any])
            let statusFeature = try #require(
                CapabilityScenarios.feature("change detection", in: statusCapabilities))
            #expect(
                statusFeature["note"] as? String == addFeature["note"] as? String,
                "`add` and `status` say the same thing about the same connection")
            #expect(
                (statusFeature["note"] as? String ?? "")
                    .contains(CapabilityScenarios.blameSentence) == false,
                "and neither of them blames the server")

            // The bound. With nothing there to deploy over, nothing settles - the ordinary
            // case of a helper stream that died with its connection - and what ends the
            // wait is the deadline and only the deadline.
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            await gate.drop(reason: "the connection went while the helper was going up",
                            reconnect: false)
            let waiting = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: CapabilityScenarios.helperCapable, environment: harness.environment)
            // The whole of `add`'s tail this time, so the order and the bound are measured
            // together: the clock is read at the moment the sentence is relayed, and the
            // wait is what moves it. Uptime, because that is the clock the wait runs on.
            let slowRelay = RecordingRelay()
            let clock = harness.clock
            let noticeAt = ClockStamp()
            slowRelay.onNote { _ in noticeAt.set(clock.uptime()) }
            let before = harness.clock.uptime()
            harness.clock.autoAdvance = true
            let timedOut = await LocationCommands.firstDeploymentReport(
                location: location, runtime: runtime, detector: waiting, relay: slowRelay)
            harness.clock.autoAdvance = false
            let elapsed = harness.clock.uptime() - before

            #expect(slowRelay.notes.count == 1, "one sentence, and the report is the reply")
            #expect(
                noticeAt.value == before,
                "the sentence is said before the wait, not after it")
            #expect(
                elapsed <= HelperSettle.addSeconds + ChangeDetector.settlePollSeconds,
                "bounded by HelperSettle.addSeconds (\(elapsed) s of model time)")
            #expect(elapsed >= HelperSettle.addSeconds, "and it really did wait for it")

            // And what it prints when the wait runs out is `deploying` - never a claim
            // about the server that is not true yet.
            let timedOutCapabilities = try #require(timedOut.capabilities)
            let line = try #require(
                CapabilityScenarios.feature("change detection", in: timedOutCapabilities))
            #expect(line["note"] as? String == CapabilityReport.deployingNote)
            #expect(line["upgrade"] == nil)

            // Bite-proof: the rule that ends the wait, and the version of it that does
            // not. An `add` whose wait had no bound would sit here for as long as the
            // server stayed silent, holding the terminal that is waiting on the reply.
            #expect(
                HelperSettle.step(
                    tierIsHelper: true, streamRunning: false, refusal: nil,
                    elapsed: HelperSettle.addSeconds) == .giveUp)
            #expect(
                HelperSettle.step(
                    tierIsHelper: true, streamRunning: false, refusal: nil,
                    elapsed: HelperSettle.addSeconds - 0.1) == .wait)
            #expect(
                HelperSettle.step(
                    tierIsHelper: true, streamRunning: false, refusal: nil,
                    elapsed: 86_400, timeout: .infinity) == .wait,
                "the unbounded version, for contrast: it never ends")
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// A `Contents/Resources/helper/` with a manifest in it, so the probe's
        /// `uname -sm` has a binary to match and the location is one where a helper would
        /// really be deployed (docs/design/packaging.md: CI records every hash into the manifest).
        static func helperResources() throws -> URL {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("sshdrive-helper-resources-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let manifest = HelperManifest(
                version: "0.1.0",
                binaries: [
                    HelperManifest.Binary(
                        os: "linux", arch: "x86_64",
                        file: "sshdrive-helper-0.1.0-linux-x86_64",
                        sha256: String(repeating: "a", count: 64), size: 443_000)
                ])
            try JSONEncoder().encode(manifest).write(
                to: directory.appendingPathComponent(HelperManifest.fileName))
            return directory
        }
    }
}

/// One bit, written from whichever thread the hook ran on and read from the test.
/// `terminationShutsEveryMasterAndExitsZero` uses it for the only thing that cannot be
/// seen afterwards: what was already true at the moment the agent asked to exit.
final class ClockStamp: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?

    func set(_ value: Double) { lock.lock(); if stored == nil { stored = value }; lock.unlock() }
    var value: Double? { lock.lock(); defer { lock.unlock() }; return stored }
}

final class OrderLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?

    func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
    var value: Bool? { lock.lock(); defer { lock.unlock() }; return stored }
}
