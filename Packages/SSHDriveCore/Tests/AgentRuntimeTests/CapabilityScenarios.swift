import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import SFTP
import ServerModel
import Testing

/// Suite N on the agent's side: what the capability report (docs/design/cli.md) is
/// allowed to say about a server.
///
/// Half the report's catalogue is a claim about the **server**, and every line of it is
/// read by the user as the truth about their machine. Two things matter enough to guard
/// directly: a helper that is still going up the wire must never be reported as a server
/// that "cannot run the remote helper", and `fsync@openssh.com` must never be offered as
/// an `upgrade:` to a Tailscale SSH node, which is Go `pkg/sftp` and has never advertised
/// it in any version.
extension AgentScenarios {

    @Suite struct CapabilityScenarios {

        /// **N1** - never blame a server for our state.
        ///
        /// Quirks: `SQ-077` (the helper's stream does not survive its connection, and
        /// *nothing* about that is a statement about whether the server can run one),
        /// `SQ-079` (a channel that did not open because the master died is not a refusal
        /// either). Both are our state wearing a server's clothes.
        ///
        /// The window `add` writes its one report in is the window where the ladder has
        /// chosen tier 2 from the probe and the binary is still going up the wire.
        /// Reaching for the sweep branch's "the server cannot run the remote helper" in
        /// that window would be false for every server that could run it. So `deploying`
        /// is its own state: the sweep level, a `note:` saying the binary is on its way,
        /// and **no `upgrade:` line**, because there is nothing for the user to do.
        ///
        /// The second half is what keeps it that way: the blame sentence must be
        /// unreachable from any state of ours. What really does mean "not on this server"
        /// (docs/design/change-detection.md) is no shell, no exec channel, an unsupported
        /// arch, `noexec`, and a hash mismatch after a redeploy - all of them refusals the
        /// server or the account made.
        @Test func n1TheDeployingWindowNeverBlamesTheServer() async throws {
            let harness = try AgentHarness()
            harness.launcher.succeed(probe: Self.shellProbe)
            let location = try await harness.addLocation(nickname: "nas", watchMode: .auto)
            let runtime = try await harness.manager.runtime(for: location)
            // A ladder that has chosen tier 2 and has not deployed anything yet: exactly
            // where `add` writes its report.
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: Self.helperCapable, environment: harness.environment)
            #expect(await detector.currentTier() == .helper)

            let report = try await LocationCommands.capabilityReport(
                location: location, runtime: runtime, forceProbe: false, detector: detector)
            let change = try #require(report.features.first { $0.name == "change detection" })
            #expect(change.note == CapabilityReport.deployingNote, "N1: it says `deploying`")
            #expect(change.upgrade == nil, "N1: and no `upgrade:` line goes with it")
            let rename = try #require(report.features.first { $0.name == "rename detection" })
            #expect(rename.note == CapabilityReport.deployingNote)
            #expect(rename.upgrade == nil)
            #expect(
                !Self.text(report).contains(Self.blameSentence),
                "N1: no line of the report blames the server while we are still deploying")

            // The other side of the same rule: the sentence is reachable, and only from a
            // server that really did refuse. A `ForceCommand internal-sftp` account has no
            // shell, so there is no exec channel to deploy over and none of the named
            // reasons (docs/design/change-detection.md) applies - this is the one state
            // the generic sentence is for, and the ladder is at tier 0 because of it.
            harness.launcher.succeed(probe: Self.shelllessProbe)
            let shellless = try await harness.addLocation(nickname: "sftponly", host: "other")
            let refusedRuntime = try await harness.manager.runtime(for: shellless)
            let pollOnly = ChangeDetector(
                locationID: shellless.id, runtime: refusedRuntime, location: shellless,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            #expect(await pollOnly.currentTier() == .poll)
            let refused = try await LocationCommands.capabilityReport(
                location: shellless, runtime: refusedRuntime, forceProbe: false,
                detector: pollOnly)
            #expect(
                Self.text(refused).contains(Self.blameSentence),
                "N1: a real refusal is what the sentence is for")

            // Bite-proof. The naive logic in one line: anything that is not a running
            // stream is the sweep branch's refusal. Fed the very state the scenario above
            // is about, it produces the false sentence and an `upgrade:` line telling the
            // user to get shell access they already have.
            let asItWas: HelperState = .unavailable(Self.blameSentence)  // "not running" => "cannot run"
            let old = CapabilityReport.make(
                probe: Self.shellProbe, extensions: [], location: location,
                allowsExecChannel: true, probedAt: Date(), cached: false,
                activeTier: "helper", helper: asItWas)
            #expect(Self.text(old).contains(Self.blameSentence), "the bug, reproduced")
            let oldChange = try #require(old.features.first { $0.name == "change detection" })
            #expect(oldChange.upgrade != nil, "and it asked the user to do something about it")

            await harness.manager.dropRuntime(locationID: location.id)
            await harness.manager.dropRuntime(locationID: shellless.id)
        }

        /// **N5** - the report names the server, and `fsync`/`limits` are server facts.
        ///
        /// Quirks: `SQ-036` (the identification string is printed only at `DEBUG1`, so the
        /// collect connection is the only `ssh` that can read it), `SQ-024` (Go `pkg/sftp`
        /// advertises exactly three extensions and no version advertises `fsync` or
        /// `limits`), `SQ-025` (OpenSSH's own `sftp-server` advertises both), `SQ-026`
        /// (Alpine's `internal-sftp` advertises the same set, so nothing degrades there).
        ///
        /// `upgrade: fsync@openssh.com (OpenSSH >= 6.3)` on a Tailscale SSH node asked the
        /// user to replace their SSH server for something no version of the software they
        /// run has ever had. Where the software is **known and is not OpenSSH** the line
        /// keeps its level and states the fact instead; where it is merely unidentified
        /// nothing changes, because an unidentified server may well be an old OpenSSH.
        ///
        /// The wire half - that the fingerprint really is those three names and that the
        /// `debug1:` lines are stripped before the exit classifier sees them - is `K12`
        /// and `N2` in `Tests/ServerModelTests/SFTPWireScenarios.swift`, and is not
        /// repeated here. This is the *report* the two produce.
        @Test func n5TheReportNamesTheServerAndStatesItsFacts() async throws {
            let harness = try AgentHarness()
            let tailscale = try await harness.addLocation(nickname: "ts", host: "ts-node")
            Self.cacheProbe(of: .tailscaleSSH, locationID: tailscale.id, in: harness.capabilityCache)

            let rows = try await harness.control("status", ["name": "ts"])
            let row = try #require((rows["locations"] as? [[String: Any]])?.first)
            let capabilities = try #require(row["capabilities"] as? [String: Any])
            let software = try #require(capabilities["software"] as? [String: Any])
            #expect(software["banner"] as? String == "Tailscale", "N5: SQ-036's string, named")
            #expect(software["sftp"] as? String == "Go pkg/sftp", "N5: SQ-024's fingerprint")
            #expect(software["openSSH"] as? Bool == false)

            for (feature, extensionName) in [
                ("durable writes", "fsync@openssh.com"), ("transfer sizing", "limits@openssh.com"),
            ] {
                let line = try #require(Self.feature(feature, in: capabilities))
                #expect(line["glyph"] as? String == "◐", "N5: the level is still the fallback")
                #expect(
                    line["upgrade"] == nil,
                    "N5: never an `upgrade:` telling a Tailscale user to replace their SSH server")
                let note = try #require(line["note"] as? String)
                #expect(note.contains(extensionName))
                #expect(note.contains("OpenSSH extension"))
                #expect(note.contains("Tailscale"), "N5: it says *which* server does not have it")
            }
            // And the advertised list is in the JSON, so "it did not advertise it" is
            // checkable from the user's own machine rather than believed.
            #expect(
                capabilities["sftpExtensions"] as? [String] == ServerProfile.tailscaleSSH.extensions)

            // The contrast: OpenSSH's own `sftp-server`, where both are simply there.
            for (nickname, profile) in [
                ("deb", ServerProfile.debian), ("field", ServerProfile.fieldDebian),
            ] {
                let location = try await harness.addLocation(nickname: nickname, host: nickname)
                Self.cacheProbe(of: profile, locationID: location.id, in: harness.capabilityCache)
                let rows = try await harness.control("status", ["name": nickname])
                let row = try #require((rows["locations"] as? [[String: Any]])?.first)
                let capabilities = try #require(row["capabilities"] as? [String: Any])
                #expect(
                    (capabilities["software"] as? [String: Any])?["openSSH"] as? Bool == true,
                    "SQ-025: anything carrying fsync/lsetstat/limits is OpenSSH")
                for feature in ["durable writes", "transfer sizing"] {
                    let line = try #require(Self.feature(feature, in: capabilities))
                    #expect(line["glyph"] as? String == "●", "SQ-025: \(feature) is at its best")
                    #expect(line["note"] == nil, "and there is no fact to state about it")
                    #expect(line["upgrade"] == nil)
                }
            }

            // "Not OpenSSH" and "not identified" are different answers. A server we have
            // not identified keeps the report's original wording (docs/design/cli.md),
            // because for all we know it *is* an old OpenSSH that could be upgraded.
            let unknown = try await harness.addLocation(nickname: "mystery", host: "mystery")
            harness.capabilityCache.storeProbe(
                Self.shellProbe, extensions: [.posixRename],
                advertised: ["posix-rename@openssh.com"], locationID: unknown.id)
            let mystery = try await harness.control("status", ["name": "mystery"])
            let mysteryRow = try #require((mystery["locations"] as? [[String: Any]])?.first)
            let mysteryCapabilities = try #require(mysteryRow["capabilities"] as? [String: Any])
            #expect(
                mysteryCapabilities["software"] == nil,
                "N5: nothing at all rather than a line reading `unknown`")
            let durable = try #require(Self.feature("durable writes", in: mysteryCapabilities))
            #expect(
                (durable["upgrade"] as? String)?.contains("fsync@openssh.com") == true,
                "N5: an unidentified server keeps the upgrade line")
            #expect(durable["note"] == nil)
        }

        /// **N6** - `status` never touches the wire.
        ///
        /// The free-space line of the capability report is the one that could dial: a
        /// `transport.statvfs(.root)` goes through the `ReconnectingTransport`, and the
        /// gate (docs/design/offline.md) holds a call behind a connect attempt for up to
        /// the 60 s authentication deadline, or *starts* one where there is no attempt at
        /// all. A report must neither dial a server the user has not touched nor wait out
        /// a reconnect. `--probe` (docs/design/cli.md) is the way to ask for a connection
        /// on purpose, and this is the rest of the command promising not to.
        ///
        /// Three states, because the failure would be different in each: connected (a call
        /// succeeds and costs a round trip), connecting (a call *waits*), and backing off
        /// (a call fails fast, and the free-space line is silently empty rather than the
        /// last known figure).
        @Test func n6StatusNeverDialsAndNeverWaits() async throws {
            let harness = try AgentHarness(clock: VirtualAgentClock())
            let location = try await harness.addLocation(nickname: "nas")
            _ = try await harness.manager.runtime(for: location)
            await harness.quiesceConnects()

            // 1. Connected. The probe already paid for the one `statvfs` (`applyConnection`),
            // and `status` may not pay for another.
            let live = try #require(harness.launcher.live)
            #expect(live.statvfsCount == 1, "the free-space figure is taken at connect")
            let statvfsBefore = live.statvfsCount
            let attemptsBefore = harness.launcher.attempts
            let wallBefore = harness.clock.now()

            var rows = try await harness.control("status", ["name": "nas"])
            var row = try #require((rows["locations"] as? [[String: Any]])?.first)
            #expect(row["state"] as? String == "online")
            #expect(live.statvfsCount == statvfsBefore, "N6: status made no statvfs")
            #expect(live.aliveCheckCount == 0, "N6: and no `ssh -O check`")
            #expect(harness.launcher.attempts == attemptsBefore, "N6: and dialled nothing")
            #expect(harness.clock.now() == wallBefore, "N6: and waited for nothing")

            // 2. An attempt in progress. `--connect-hang` parks the attempt on the virtual
            // clock, and every call that reaches the gate (docs/design/offline.md) would
            // be held on it, bounded only by the attempt's own deadline.
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            await gate.setFault(
                unreachable: nil, hangMilliseconds: nil, connectHangMilliseconds: 30_000)
            await gate.drop(reason: "the master was killed")
            await harness.settle { harness.clock.sleeperCount > 0 }
            #expect(await gate.isConnected == false)

            let waitedBefore = await gate.waitedCalls
            let gateAttemptsBefore = await gate.attempts
            rows = try await harness.control("status", ["name": "nas"])
            row = try #require((rows["locations"] as? [[String: Any]])?.first)
            #expect(await gate.waitedCalls == waitedBefore, "N6: no call of ours waited on the gate")
            #expect(await gate.attempts == gateAttemptsBefore, "N6: and none started an attempt")
            #expect(harness.clock.now() == wallBefore, "N6: the clock never had to move")
            #expect((row["state"] as? String)?.hasPrefix("offline") == true)

            // 3. The breaker open. Let the parked attempt fail, so the location is backing
            // off with nothing in flight - the state where a call would have failed fast and
            // the report would have had nothing to print.
            harness.launcher.fail()
            await gate.setFault(
                unreachable: nil, hangMilliseconds: nil, connectHangMilliseconds: 0)
            await harness.clock.advanceAndSettle(30)
            await harness.settle { await gate.isConnected == false }
            let failFastBefore = await gate.failFastCalls
            rows = try await harness.control("status", ["name": "nas"])
            row = try #require((rows["locations"] as? [[String: Any]])?.first)
            #expect(
                await gate.failFastCalls == failFastBefore,
                "N6: status did not even reach the gate to be refused by it")
            #expect((row["state"] as? String)?.hasPrefix("offline") == true)

            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// **N7** - the free-space figure is taken at probe time and kept.
        ///
        /// It is the one number in the capability report (docs/design/cli.md) that is a
        /// live measurement rather than a property of the server, which is why it is the
        /// line that could dial. It is captured where a connection already exists -
        /// `applyConnection` on every connection, and `reprobeServer` on `--probe` - and
        /// lives in `capabilities.json` beside the probe. `status` renders what is there,
        /// with its age once it is old enough that the user should not read it as this
        /// minute's figure, and `unknown` where no probe has ever run. A `capabilities.json`
        /// written before the key existed decodes as one that has never been probed, not
        /// as an error.
        @Test func n7FreeSpaceIsCapturedAtProbeTimeAndCached() async throws {
            let harness = try AgentHarness(clock: VirtualAgentClock())
            let location = try await harness.addLocation(nickname: "nas")
            let runtime = try await harness.manager.runtime(for: location)
            await harness.quiesceConnects()

            // Captured by the connection, from `FakeTransport`'s 4 GiB / 2 GiB free.
            let stored = try #require(harness.capabilityCache.freeSpace(locationID: location.id))
            #expect(stored.totalBytes == 4096 * (1 << 20))
            #expect(stored.freeBytes == 4096 * (1 << 19))
            #expect(stored.capturedAt == harness.clock.now())

            var rows = try await harness.control("status", ["name": "nas"])
            var capabilities = try #require(
                ((rows["locations"] as? [[String: Any]])?.first)?["capabilities"] as? [String: Any])
            #expect(
                capabilities["serverFreeSpace"] as? String
                    == stored.sentence(now: harness.clock.now()),
                "N7: what status prints is what the probe stored")
            #expect((capabilities["serverFreeSpace"] as? String)?.contains("as of") == false)

            // Old enough to matter: the line says when it was taken rather than letting the
            // user read a figure from this morning as this minute's.
            let old = ServerFreeSpace(
                freeBytes: stored.freeBytes, totalBytes: stored.totalBytes,
                capturedAt: harness.clock.now() - 2 * 3600)
            harness.capabilityCache.storeFreeSpace(old, locationID: location.id)
            rows = try await harness.control("status", ["name": "nas"])
            capabilities = try #require(
                ((rows["locations"] as? [[String: Any]])?.first)?["capabilities"] as? [String: Any])
            #expect(
                (capabilities["serverFreeSpace"] as? String)?.contains("(as of 2h ago)") == true,
                "N7: an hour is where the age starts being printed")

            // `--probe` is the one command that may ask the server, so it is what refreshes
            // the figure: the stored timestamp moves to now.
            _ = try await harness.control("status", ["name": "nas", "probe": "true"])
            let refreshed = try #require(harness.capabilityCache.freeSpace(locationID: location.id))
            #expect(refreshed.capturedAt == harness.clock.now(), "N7: --probe re-took it")
            #expect(refreshed.freeBytes == stored.freeBytes)

            // A `capabilities.json` written before the key existed. It decodes as a probe
            // with no free-space figure, and `status` says so in a word rather than failing.
            let unprobed = try await harness.addLocation(nickname: "old", host: "old")
            Self.cacheProbe(of: .debian, locationID: unprobed.id, in: harness.capabilityCache)
            let raw = try #require(
                try? Data(
                    contentsOf: harness.environment.container.capabilitiesURL(
                        locationID: unprobed.id)))
            #expect(
                !String(decoding: raw, as: UTF8.self).contains("freeSpace"),
                "N7: the fixture really is a file written without the field")
            #expect(harness.capabilityCache.probe(locationID: unprobed.id) != nil, "N7: and still decodes")
            #expect(harness.capabilityCache.freeSpace(locationID: unprobed.id) == nil)
            rows = try await harness.control("status", ["name": "old"])
            capabilities = try #require(
                ((rows["locations"] as? [[String: Any]])?.first)?["capabilities"] as? [String: Any])
            #expect(
                capabilities["serverFreeSpace"] as? String == ServerFreeSpace.unknownSentence,
                "N7: never probed is `unknown`, not a missing line and not a guess")

            _ = runtime
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// **N8** - online and offline come from the gate.
        ///
        /// The other route to the word, `runtime.isConnected()` ->
        /// `SSHBackedTransport.isMasterAlive()` -> `SSHMaster.check()`, spawns
        /// `ssh -O check` and waits up to ten seconds for it *inside the master's actor*:
        /// a cooperative pool thread parked, and every other caller of that master queued
        /// behind it, for one word of one line of `status`. The gate already holds the
        /// connection and the breaker already knows why there is not one, so both halves
        /// of the answer are there for free, in the report's own wording
        /// (docs/design/cli.md): `online`, or `offline (<reason>)`.
        @Test func n8TheStateWordComesFromTheGate() async throws {
            let harness = try AgentHarness(clock: VirtualAgentClock())
            let location = try await harness.addLocation(nickname: "nas")
            _ = try await harness.manager.runtime(for: location)
            // The two timers a mounted location carries would otherwise call the transport
            // mid-scenario, and a call that meets a dropped gate connects - which is right,
            // and would put the location back online underneath the word being read
            // (docs/design/change-detection.md, docs/design/root-set.md).
            await harness.manager.detector(locationID: location.id)?.stop()
            await harness.manager.evictor(locationID: location.id)?.stop()
            await harness.quiesceConnects()
            let gate = try #require(await harness.manager.gate(locationID: location.id))
            let live = try #require(harness.launcher.live)

            #expect(await Self.stateWord(harness, "nas") == "online")
            #expect(live.aliveCheckCount == 0, "N8: nothing spawned an `ssh -O check`")

            // Backing off. The reason is the breaker's own sentence, so the user is told
            // that the location is retrying rather than only that it is down.
            harness.launcher.fail()
            await gate.drop(reason: "the master was killed")
            // The drop reconnects (docs/design/ssh.md), so the word is read after that
            // attempt has failed rather than while it is still in flight: one call through
            // the gate waits for exactly the attempt the drop started and comes back when
            // the breaker has been told how it went. `isConnected == false` is not that
            // moment - it is true as soon as `drop` returns, with the attempt still
            // running, and the word there is `connecting`, truthfully.
            let transport = ReconnectingTransport(gate: gate, locationID: location.id)
            await #expect(throws: SFTPError.noConnection) { try await transport.readdir(.root) }
            let backingOff = await Self.stateWord(harness, "nas")
            #expect(backingOff.hasPrefix("offline ("), "matches the report's offline wording")
            #expect(backingOff.contains("backing off"))
            #expect(live.aliveCheckCount == 0)

            // Stopped: an auth failure leaves the backoff for the slow retry
            // (docs/design/offline.md), and the user is told both that it is failing and
            // when it is tried next.
            harness.launcher.fail(classification: .authenticationFailed, stderr: "Permission denied")
            // The breaker's backoff is also a reconnect schedule (docs/design/offline.md),
            // so the next attempt is the one the clock brings round - and it is the attempt
            // that meets the refused password.
            await harness.clock.advanceAndSettle(5)
            await harness.settle { await gate.stateSentence().contains("stopped") }
            let stopped = await Self.stateWord(harness, "nas")
            #expect(stopped.hasPrefix("offline (stopped: authenticationFailed; next attempt in "))
            #expect(stopped.hasSuffix(" min)"))
            #expect(live.aliveCheckCount == 0, "N8: still nothing spawned")

            await harness.manager.dropRuntime(locationID: location.id)
        }


        /// **N9** - `status` reads the index through its own reader, never through the
        /// writer.
        ///
        /// The index half of keeping `status` off the writer; N6 is the wire half.
        /// `LocationRuntime` is an actor, a directory listing writes its rows in one
        /// **synchronous** SQLite transaction on it (docs/design/item-index.md), and a row
        /// is about eighteen questions per location - the hidden names, the held rows, the root
        /// set, one `item(identifier:)` per materialized file, the pin tree, and eight
        /// more. Asked on that actor, any of them queues behind a listing of a large
        /// folder.
        ///
        /// Two things are asserted, because either alone would pass for the wrong reason:
        ///
        /// 1. **With a listing in flight**, `status` answers in full and answers
        ///    *correctly* - the same hidden names the writer would have listed, the held
        ///    deletions, the pin tree with its counts, and the cache totals - and the clock
        ///    never moves.
        /// 2. **The writer's connection is not the one that answered.** Every read a
        ///    `status` makes of the index is watched through `SQLiteConnection`'s statement
        ///    observer, which is the writer's; not one of the queries appears on it.
        ///
        /// The second is the load-bearing one. A parked `readdir` suspends
        /// `enumerateChanges` and therefore *releases* the actor, so a scenario in one
        /// process cannot hold the actor the way a real 10,000-row transaction does; what
        /// it can do is prove that `status` asks that actor for none of it.
        @Test func n9StatusReadsTheIndexThroughItsOwnReader() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try await harness.manager.runtime(for: location)
            try await harness.manager.addDomain(for: location)
            let fake = try #require(await runtime.transport as? FakeTransport)

            // A tree with something for every line of the report (docs/design/cli.md): a
            // pin with files under it, a directory the mass-deletion guard will hold, and
            // a link that leaves the location, which is the "not shown" case
            // (docs/design/names-and-attributes.md).
            try await fake.apply(.createDirectory(path: try RelativePath(string: "Docs"), mode: 0o755))
            for index in 0 ..< 3 {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: "Docs/doc\(index).txt"),
                        contents: Data(repeating: 0x61, count: 100), mode: 0o644))
            }
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "Photos"), mode: 0o755))
            for index in 0 ..< 40 {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: "Photos/p\(index).jpg"),
                        contents: Data("p\(index)".utf8), mode: 0o644))
            }
            try await fake.apply(
                .createSymlink(path: try RelativePath(string: "escape"), target: "/etc/passwd"))

            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (docs, _) = try await runtime.identifier(forPath: "Docs")
            _ = try await runtime.enumerateItems(container: docs, pageToken: nil)
            let (photos, _) = try await runtime.identifier(forPath: "Photos")
            _ = try await runtime.enumerateItems(container: photos, pageToken: nil)

            // A pin, and the system holding content for the three files under it.
            _ = try await harness.control("pin", ["name": "nas", "path": "Docs"])
            var downloaded: [String] = []
            for index in 0 ..< 3 {
                downloaded.append(try await runtime.identifier(forPath: "Docs/doc\(index).txt").0)
            }
            harness.replica.setMaterialized(downloaded, locationID: location.id)
            // The extension's own signal, which is what publishes the set `status` reads
            // rather than draining a third enumerator for it (docs/design/root-set.md).
            await harness.manager.materializedItemsChanged(locationID: location.id)

            // 30 of 40 gone: the mass-deletion guard (docs/design/change-detection.md)
            // holds them rather than reporting them.
            for index in 0 ..< 30 {
                try await fake.apply(
                    .delete(path: try RelativePath(string: "Photos/p\(index).jpg"), recursive: false))
            }
            let application = await runtime.runPollCycle(fullSweep: true)
            #expect(application.held == 30, "the guard is holding, so status has something to print")

            let viaWriter = try await runtime.notShown().map(\.path)
            #expect(!viaWriter.isEmpty, "the escaping link is recorded and not shown")

            // A listing, parked in the middle of its `readdir`.
            let parked = Counter()
            let clock = harness.clock
            await fake.setOnReaddir { _ in
                parked.bump()
                await clock.sleep(seconds: 3600)
            }
            let listing = Task { try await runtime.enumerateChanges(container: photos) }
            await harness.settle { parked.value > 0 }
            #expect(parked.value > 0, "N9: the listing is in flight")

            // Everything the writer's connection is asked while `status` runs.
            let statements = ListingScenarios.Statements()
            await runtime.observeStatements { sql, depth in statements.record(sql, depth) }
            let wallBefore = harness.clock.now()
            let materializedBefore = harness.replica.callsMatching {
                if case .materialized = $0 { return true }
                return false
            }.count

            let rows = try await harness.control("status", ["name": "nas"])
            await runtime.observeStatements(nil)

            let row = try #require((rows["locations"] as? [[String: Any]])?.first)
            #expect(harness.clock.now() == wallBefore, "N9: status waited for nothing")
            #expect(row["indexUnavailable"] == nil, "N9: the index answered")

            let notShown = try #require(row["notShown"] as? [[String: Any]])
            #expect(
                Set(notShown.compactMap { $0["path"] as? String }) == Set(viaWriter),
                "N9: the reader lists exactly the names the writer would have")
            #expect((notShown.first?["reason"] as? String ?? "").isEmpty == false)

            let held = try #require(row["heldDeletions"] as? [[String: Any]])
            #expect(held.count == 30, "N9: the held deletions come from the reader")

            let pins = try #require(row["pins"] as? [[String: Any]])
            let docsPin = try #require(pins.first { $0["path"] as? String == "Docs" })
            #expect(docsPin["state"] as? String == "pinned")
            #expect(docsPin["files"] as? Int == 3)
            #expect(docsPin["downloadedFiles"] as? Int == 3, "N9: from the published set")

            let cache = try #require(row["cache"] as? [String: Any])
            #expect(cache["files"] as? Int == 3)
            #expect(cache["bytes"] as? Int64 == 300)
            #expect(cache["keptFiles"] as? Int == 3, "the three under the pin are kept")

            let watch = try #require(row["watch"] as? [String: Any])
            #expect((watch["roots"] as? Int ?? 0) > 0, "N9: the root set comes from the reader")

            // The load-bearing half: none of that touched the writer.
            let sql = statements.all().map(\.sql)
            #expect(
                !sql.contains { $0.contains("FROM held") },
                "N9: the held rows were not read on the writer's connection")
            #expect(
                !sql.contains { $0.contains("pin_state != 0") },
                "N9: nor the pin markers")
            #expect(
                !sql.contains { $0.contains("FROM items ORDER BY path") },
                "N9: nor the whole item table the hidden-name list is filtered out of")
            #expect(
                !sql.contains { $0.contains("FROM roots") }, "N9: nor the root set")
            #expect(
                materializedBefore
                    == harness.replica.callsMatching {
                        if case .materialized = $0 { return true }
                        return false
                    }.count,
                "N9: and status drained no third materialized enumerator (docs/design/root-set.md)")

            // And the listing that was held finishes normally once it is let go.
            await harness.clock.advanceAndSettle(3600)
            _ = try await listing.value
            #expect(parked.value >= 1, "N9: the listing really did run through the hold")
            await fake.setOnReaddir(nil)
            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// **N10** - one location that has stopped answering costs its own row, not the
        /// report.
        ///
        /// `status` with no name is a report about every location, and the output
        /// (docs/design/cli.md) prints them in the order `config.json` holds. Built one
        /// after another with no bound, a fourth location's wedged File Provider call -
        /// `remove(domain)` measured not returning within three minutes - takes the whole
        /// command out through the CLI's own timeout and the user learns nothing about the
        /// three that are fine.
        ///
        /// So: the sections run concurrently, each under `Deadline.statusSeconds` on the
        /// agent's own clock, and a section that runs out prints its row with a note in
        /// place of what it could not read.
        @Test func n10AStuckLocationPrintsANoteAndNotTheReport() async throws {
            let harness = try AgentHarness()
            let stuck = try await harness.addLocation(nickname: "nas", backend: .fake)
            let healthy = try await harness.addLocation(nickname: "spare", backend: .fake)

            // The materialized enumerator is the one File Provider call a `status` section
            // still makes for a location nothing has published a set for, and it is the
            // shape of call that wedges. Parked for `nas` and only for `nas`.
            let clock = harness.clock
            let stuckID = stuck.id
            harness.replica.setOnMaterializedIdentifiers { locationID in
                guard locationID == stuckID else { return }
                await clock.sleep(seconds: 3600)
            }

            for location in [stuck, healthy] {
                _ = try await harness.manager.runtime(for: location)
                try await harness.manager.addDomain(for: location)
            }

            // Each section arms a 20 s deadline, and the stuck one parks in the call. The
            // clock moves past the deadlines only once both are armed and the healthy
            // section has finished, which takes its deadline off the clock's waiters: two
            // armed and one still parked. Moved any sooner, a deadline armed after the move
            // never goes off and the report never returns, or the healthy section runs out
            // as well.
            let deadline = clock.uptime() + Deadline.statusSeconds
            let armedBefore = clock.requestedSleeps.filter { $0 == Deadline.statusSeconds }.count
            let report = Task { try await harness.control("status", [:]) }
            @Sendable func armed() -> Bool {
                clock.requestedSleeps.filter { $0 == Deadline.statusSeconds }.count
                    >= armedBefore + 2 && clock.sleeperCount(until: deadline) == 1
            }
            await harness.settle(timeoutSeconds: 30) { armed() }
            #expect(armed(), "N10: both sections armed, and the healthy one has finished")
            await harness.clock.advanceAndSettle(Deadline.statusSeconds)

            let rows = try #require(try await report.value["locations"] as? [[String: Any]])
            #expect(rows.count == 2)
            #expect(
                rows.map { $0["name"] as? String } == ["nas", "spare"],
                "N10: printed in the order config.json holds, whatever order they finished in")

            let stuckRow = rows[0]
            let note = try #require(stuckRow["note"] as? String)
            #expect(note.contains("did not answer within 20 s"), "N10: the row says so")
            #expect(stuckRow["name"] as? String == "nas")
            #expect(stuckRow["destination"] != nil, "N10: what cost nothing is still printed")

            let healthyRow = rows[1]
            #expect(healthyRow["note"] == nil, "N10: the healthy location is unaffected")
            #expect(healthyRow["state"] as? String == "online")
            #expect(healthyRow["cache"] != nil, "N10: and is reported in full")
            #expect(healthyRow["watch"] != nil)

            harness.replica.setOnMaterializedIdentifiers(nil)
            await harness.clock.advanceAndSettle(3600)
            for location in [stuck, healthy] {
                await harness.manager.dropRuntime(locationID: location.id)
            }
        }

        /// **N11** - a rebuild in progress, and an index that is not there yet.
        ///
        /// The restore (docs/design/item-index.md) sets `meta.reconciling` for the whole
        /// replica walk, and any read of the index during it answers "unreachable"
        /// (docs/design/extension.md), never "no such item". `status` is a read of the
        /// index like any other, so it says the index is being rebuilt and prints the rest
        /// of the row - it does not print zeroes, which would read as facts about the
        /// server, and it does not fail the command.
        ///
        /// The second half is the state a location is in before it has ever started: the
        /// file is not there, which is not an error and is not permanent.
        @Test func n11AReconcilingIndexAndOneThatIsNotThereYet() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try await harness.manager.runtime(for: location)
            try await harness.manager.addDomain(for: location)
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)

            // The reconciling flag (docs/design/item-index.md), set the way
            // `IndexReconcile` sets it.
            let writer = try harness.indexWriter(locationID: location.id)
            try writer.setReconciling(true)

            let rows = try await harness.control("status", ["name": "nas"])
            let row = try #require((rows["locations"] as? [[String: Any]])?.first)
            let unavailable = try #require(row["indexUnavailable"] as? String)
            #expect(unavailable.contains("rebuilt"), "N11: the row says why, in words")
            #expect((row["notShown"] as? [[String: Any]])?.isEmpty == true)
            #expect((row["heldDeletions"] as? [[String: Any]])?.isEmpty == true)
            #expect(row["cache"] == nil, "N11: no cache totals are invented for a rebuild")
            #expect(row["pins"] == nil)
            #expect(row["state"] as? String == "online", "N11: the rest of the row still prints")
            #expect(row["channels"] != nil)

            try writer.setReconciling(false)
            let after = try await harness.control("status", ["name": "nas"])
            let afterRow = try #require((after["locations"] as? [[String: Any]])?.first)
            #expect(afterRow["indexUnavailable"] == nil, "N11: and it lifts by itself")
            #expect(afterRow["cache"] != nil)

            // A location that has never started has no `index.sqlite` at all. Not an error,
            // and not remembered: the writer creates the file when it starts, and the next
            // read opens it.
            let missing = harness.container.appendingPathComponent("nowhere/index.sqlite")
            let reader = StatusIndexReader(locationID: "unstarted", path: missing.path)
            let empty = await reader.report(
                hiddenReasons: [:], materialized: [], pending: [], now: harness.clock.storedTime())
            #expect(empty.unavailable == "this location has no index yet")
            #expect(empty.pins.isEmpty)
            #expect(empty.cacheCandidates.isEmpty)

            try FileManager.default.createDirectory(
                at: missing.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try IndexWriter(path: missing.path)
            let born = await reader.report(
                hiddenReasons: [:], materialized: [], pending: [], now: harness.clock.storedTime())
            #expect(born.unavailable == nil, "N11: the same reader opens it once it exists")

            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// **N12** - `status` says what releases a held deletion.
        ///
        /// The `held` row stores the time its next re-check was booked for, and a row can
        /// outlive that time (docs/design/change-detection.md). A deletion held because an
        /// edit under it waits to upload is held again by every re-check: after the second
        /// its row keeps the time that re-check was booked for, so a line built from the
        /// row promises a re-check at a time already past, and nothing happens then. A
        /// bulk hold whose time has come is re-checked by the next cycle, which on an idle
        /// location is up to ten minutes later. So the agent says what happens next: a
        /// re-check at the booked time, a re-check at the next cycle, or an upload.
        @Test func n12StatusSaysWhatReleasesAHeldDeletion() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try await harness.manager.runtime(for: location)
            try await harness.manager.addDomain(for: location)
            // The cycles are driven by hand, at the times the scenario chooses.
            let detector = try #require(await harness.manager.detector(locationID: location.id))
            await detector.stop()
            let fake = try #require(await runtime.transport as? FakeTransport)

            for directory in ["Photos", "Work"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            for index in 0 ..< 40 {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: "Photos/p\(index).jpg"),
                        contents: Data("p\(index)".utf8), mode: 0o644))
            }
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Work/note.txt"), contents: Data("n".utf8),
                    mode: 0o644))
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in ["Photos", "Work"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }

            // 30 of the 40 photos go, which the guard holds in bulk, and so does `Work`,
            // with an edit to the note the system has not uploaded: held as its ancestor.
            for index in 0 ..< 30 {
                try await fake.apply(
                    .delete(
                        path: try RelativePath(string: "Photos/p\(index).jpg"), recursive: false))
            }
            try await fake.apply(.delete(path: try RelativePath(string: "Work"), recursive: true))
            let (note, _) = try await runtime.identifier(forPath: "Work/note.txt")
            harness.replica.setPendingItems(
                [PendingItem(identifier: note, isUploading: true, isDownloading: false)],
                locationID: location.id)

            let first = harness.clock.now()
            var application = await detector.runCycle(forceFull: true)
            #expect(application.held == 31, "N12: 30 in bulk and the directory with the edit")

            /// The held-deletion lines of one `status`, and its held rows by path.
            func status() async throws -> (lines: [[String: Any]], rows: [String: [String: Any]]) {
                let report = try await harness.control("status", ["name": "nas"])
                let row = try #require((report["locations"] as? [[String: Any]])?.first)
                let entries = row["heldDeletions"] as? [[String: Any]] ?? []
                var rows: [String: [String: Any]] = [:]
                for entry in entries { rows[entry["path"] as? String ?? ""] = entry }
                return (row["heldLines"] as? [[String: Any]] ?? [], rows)
            }

            // Booked: the bulk hold's first re-check, five minutes out. The edit's hold
            // carries no time at all.
            var (lines, rows) = try await status()
            #expect(lines.count == 2, "N12: \(lines)")
            #expect(lines.first?["directory"] as? String == "", "N12: Work sits in the root")
            #expect(lines.first?["count"] as? Int == 1)
            #expect(lines.first?["awaitingUpload"] as? Bool == true)
            #expect(lines.first?["recheckAt"] == nil, "N12: an upload is not a time")
            #expect(lines.last?["directory"] as? String == "Photos")
            #expect(lines.last?["count"] as? Int == 30)
            #expect(
                lines.last?["recheckAt"] as? Double == first + MassDeletionGuard.firstRecheck,
                "N12: the booked re-check, while it is ahead")
            #expect(rows["Work"]?["awaitingUpload"] as? Bool == true)
            #expect(rows["Photos/p0.jpg"]?["awaitingUpload"] as? Bool == false)

            // Overdue: the time has come and no cycle has run since. The next cycle runs
            // the re-check, which is what the line says rather than a time gone by.
            harness.clock.advance(MassDeletionGuard.firstRecheck + 100)
            (lines, _) = try await status()
            #expect(
                lines.last?["recheckAt"] as? Double == 0,
                "N12: 0 is the next cycle: \(lines)")

            // The late re-check, and the second, on time. The 30 photos are gone for
            // good; the edit's hold outlives both re-checks.
            application = await detector.runCycle()
            #expect(application.listedDirectories > 0, "N12: the overdue re-check ran")
            harness.clock.advance(
                MassDeletionGuard.secondRecheck - MassDeletionGuard.firstRecheck - 100)
            #expect(harness.clock.now() == first + MassDeletionGuard.secondRecheck)
            application = await detector.runCycle()
            #expect(application.deleted == 30, "N12: the bulk hold ran its course")

            harness.clock.advance(60)
            (lines, rows) = try await status()
            let work = try #require(rows["Work"])
            #expect(rows.count == 1, "N12: only the edit's hold is left: \(rows.keys)")
            #expect(((work["checks"] as? Int64) ?? 0) >= 2, "N12: both re-checks have run")
            #expect(
                (work["recheckAt"] as? Double ?? 0) < harness.clock.now(),
                "N12: the row keeps a time already past")
            #expect(lines.count == 1, "N12: \(lines)")
            #expect(lines.first?["awaitingUpload"] as? Bool == true)
            #expect(lines.first?["recheckAt"] == nil, "N12: and status does not print it")

            // Every cycle re-lists it and holds it again while the edit waits.
            application = await detector.runCycle()
            #expect(application.held >= 1, "N12: held again")
            #expect(try await status().lines.first?["awaitingUpload"] as? Bool == true)

            // The system lets go of the edit: the first cycle after that applies the
            // deletion, its re-checks long done.
            harness.replica.setPendingItems([], locationID: location.id)
            harness.clock.advance(60)
            application = await detector.runCycle()
            #expect(application.deleted >= 1, "N12: applied once nothing waits to upload")
            (lines, rows) = try await status()
            #expect(lines.isEmpty && rows.isEmpty, "N12: nothing is held")

            await harness.manager.dropRuntime(locationID: location.id)
        }

        /// **N13** - `status` names a directory that a batch of helper events could not
        /// list, until a listing of it succeeds.
        ///
        /// A file written into a directory the account may not read is seen by the
        /// helper's watch, and the agent lists the directory to take it in. The listing
        /// fails for a reason of the directory's own, so the error is the directory's and
        /// not the cycle's: `status` carries it in `watch.listingErrors`, which the CLI
        /// prints as a `cannot list` line (docs/design/cli.md), for as long as nothing
        /// lists the directory, however many batches and cycles go by.
        @Test func n13StatusNamesADirectoryAHelperBatchCouldNotList() async {
            await ResilienceScenarios.scenario { harness in
                /// What `status` reports of the watch.
                @Sendable func watch() async throws -> [String: Any] {
                    let report = try await harness.base.control("status", ["name": "nas"])
                    let row = (report["locations"] as? [[String: Any]])?.first
                    return row?["watch"] as? [String: Any] ?? [:]
                }
                @Sendable func listingErrors() async throws -> [[String: Any]] {
                    try await watch()["listingErrors"] as? [[String: Any]] ?? []
                }

                // The location root may no longer be listed; the helper still sees what
                // is written into it.
                harness.host.sftp.denied.insert(harness.host.root)
                harness.host.writeFile("fresh.txt", text: "new\n")
                let reported = try await harness.run(
                    until: { !((try? await listingErrors()) ?? []).isEmpty }, within: 30)
                #expect(reported, "N13: the batch's error reached status")
                var errors = try await listingErrors()
                #expect(errors.count == 1, "N13: \(errors)")
                #expect(errors.first?["path"] as? String == "", "N13: the location root: \(errors)")
                #expect(errors.first?["error"] as? String == "Permission denied.", "N13: \(errors)")
                #expect(errors.first?["firstFailed"] is Double, "N13: \(errors)")
                #expect(try await watch()["listingErrorCount"] as? Int == 1)
                let lastCycle = try await watch()["lastCycle"] as? [String: Any] ?? [:]
                #expect(lastCycle["errors"] == nil, "N13: not the cycle's: \(lastCycle)")

                // Two minutes in which nothing lists the root leave it named.
                try await harness.run(for: 120)
                errors = try await listingErrors()
                #expect(errors.map { $0["path"] as? String } == [""], "N13: still named: \(errors)")

                // Readable again: the next file's batch lists the root, takes both files
                // in, and the error goes.
                harness.host.sftp.denied.remove(harness.host.root)
                harness.host.writeFile("fresher.txt", text: "newer\n")
                let listed = try await harness.run(
                    until: { await harness.indexRow("fresher.txt") != nil }, within: 30)
                #expect(listed, "N13: the root was listed once it could be")
                #expect(await harness.indexRow("fresh.txt") != nil)
                #expect(try await listingErrors().isEmpty, "N13: and its error has gone")
                #expect(try await watch()["listingErrorCount"] == nil)
            }
        }

        /// **N15** - the writers of one `capabilities.json` keep each other's keys.
        ///
        /// Every write rewrites the whole object, and the writers run on different actors
        /// at once: a connect storing its probe and its channel budget, a lost connection
        /// marking the budget suspect, `add` storing the server's version. Two that read
        /// the object together each write back only their own change, and whichever
        /// writes second drops the other's. Here seven threads store keys of their own
        /// beside an eighth that stores, marks and forgets the channel budget, as a
        /// connection coming and going does.
        @Test func n15WritersOfOneFileKeepEachOthersKeys() throws {
            let harness = try AgentHarness()
            let cache = harness.capabilityCache
            let id = UUID().uuidString
            DispatchQueue.concurrentPerform(iterations: 8) { writer in
                for step in 0..<25 {
                    if writer == 0 {
                        cache.store(.unrestricted, locationID: id)
                        cache.markChannelBudgetSuspect(locationID: id)
                        cache.forgetChannelBudget(locationID: id)
                    } else {
                        cache.merge(locationID: id, ["\(writer)-\(step)": step])
                    }
                }
            }
            let stored = cache.read(locationID: id)
            let lost = (1..<8).flatMap { writer in (0..<25).map { "\(writer)-\($0)" } }
                .filter { stored[$0] == nil }
            #expect(lost.isEmpty, "N15: \(lost.count) of 175 keys were dropped by another write")
            #expect(stored["channels"] == nil, "N15: the last thing done to the budget was forget")
        }

        /// **N17** - `status` reports a batch of helper events that changed nothing when it
        /// met an error. The helper writes an `error` line, and then an `overflow`: neither
        /// names a path, so each batch applies nothing, and left off `status` it would read
        /// as a server with nothing new on it. Each is the last cycle there, with its error,
        /// which the CLI prints under the last cycle line (docs/design/cli.md). The overflow
        /// also asks for a full sweep, which the next cycle runs and names.
        @Test func n17StatusReportsAHelperBatchThatMetAnError() async {
            await ResilienceScenarios.scenario { harness in
                /// The last cycle as `status` reports it.
                @Sendable func lastCycle() async throws -> [String: Any] {
                    let report = try await harness.base.control("status", ["name": "nas"])
                    let row = (report["locations"] as? [[String: Any]])?.first
                    return (row?["watch"] as? [String: Any])?["lastCycle"] as? [String: Any]
                        ?? [:]
                }
                @Sendable func lastErrors() async -> [String]? {
                    (try? await lastCycle())?["errors"] as? [String]
                }
                // The scenario runs the cycles, so the last one `status` reports is a
                // batch's until the scenario runs one; a cycle already under way when it
                // takes over finishes first.
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                try await harness.run(for: 10)
                #expect(await harness.helperIsRunning(), "N17: the helper is running")

                let complaint = "a control line was not JSON and was ignored"
                harness.host.helpersReport(.error(complaint))
                let reported = try await harness.run(
                    until: { await lastErrors() == [complaint] }, within: 30)
                #expect(reported, "N17: the helper's error reached status")
                var last = try await lastCycle()
                #expect(last["reason"] as? String == "helper events", "N17: \(last)")
                #expect(last["tier"] as? String == "helper", "N17: \(last)")
                #expect(last["errorCount"] as? Int == 1, "N17: \(last)")
                #expect(
                    last["changed"] as? Int == 0 && last["directoriesListed"] as? Int == 0,
                    "N17: the batch applied nothing: \(last)")

                let overflow = "the kernel event queue overflowed"
                harness.host.helpersReport(.overflow(overflow))
                let overflowed = try await harness.run(
                    until: { await lastErrors() == ["helper overflow: \(overflow)"] }, within: 30)
                #expect(overflowed, "N17: the overflow reached status")

                // The full sweep the overflow asked for, with nothing to report.
                try await harness.perform("the next cycle") { _ = await detector.runCycle() }
                last = try await lastCycle()
                #expect(last["full"] as? Bool == true, "N17: \(last)")
                let reason = last["reason"] as? String ?? ""
                #expect(reason.contains("the helper reported an overflow"), "N17: \(last)")
                #expect(last["errors"] == nil, "N17: \(last)")
                await detector.setPaused(false)
            }
        }

        /// A counter a `@Sendable` hook can bump from wherever it runs.
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
            func bump() { lock.lock(); count += 1; lock.unlock() }
        }

        // MARK: fixtures

        /// The `state` word of one `status` row, which the report prints after the
        /// destination (docs/design/cli.md).
        static func stateWord(_ harness: AgentHarness, _ name: String) async -> String {
            let rows = try? await harness.control("status", ["name": name])
            return ((rows?["locations"] as? [[String: Any]])?.first)?["state"] as? String ?? ""
        }

        /// The sentence that may only ever come from a server's own refusal.
        static let blameSentence = "the server cannot run the remote helper"

        /// A server the probe found a shell, a GNU `find` and a cache directory on: the
        /// shape every line of the report has something to say about.
        static var shellProbe: ServerProbe.Result {
            var probe = ServerProbe.Result()
            probe.uname = "Linux x86_64"
            probe.home = "/home/alec"
            probe.description = "uid=1000(alec) gid=1000(alec) groups=1000(alec)"
            probe.identity = ServerIdentity(uid: 1000, gid: 1000, supplementaryGroups: [1000])
            probe.findFlavour = "gnu"
            probe.findTakesCmin = true
            probe.findTakesPrintf = true
            probe.checksumTool = "sha256sum"
            probe.cacheDirectory = "/home/alec/.cache/sshdrive"
            return probe
        }

        /// A `ForceCommand internal-sftp` account: the probe got no shell, so there is no
        /// exec channel, no sweep and no helper - a refusal the *server* made.
        static var shelllessProbe: ServerProbe.Result {
            var probe = ServerProbe.Result()
            probe.failure = "no shell access (ForceCommand)"
            return probe
        }

        /// A server that can run the helper as far as the probe can tell, so `auto` offers
        /// tier 2 and the deployment is the only thing that can refute it.
        static let helperCapable = ChangeDetectionLadder.ServerCapabilities(
            hasExecChannel: true, hasFind: true, takesCmin: true, takesPrintf: true,
            helperAvailable: true, helperEnabledForLocation: true)

        /// `capabilities.json` as one connection to this server would have left it: the
        /// probe, the extension set it advertised, and the identification string the
        /// collect connection read (`SQ-036`).
        static func cacheProbe(
            of profile: ServerProfile, locationID: String, in cache: CapabilityCache
        ) {
            cache.storeProbe(
                shellProbe, extensions: SFTPExtensionNames.parse(profile.extensions),
                advertised: profile.extensions, locationID: locationID)
            cache.storeServerVersion(profile.identificationString, locationID: locationID)
        }

        static func feature(_ name: String, in capabilities: [String: Any]) -> [String: Any]? {
            (capabilities["features"] as? [[String: Any]])?.first { $0["feature"] as? String == name }
        }

        /// Every word the report would print, as one string: the levels, the `upgrade:`
        /// lines and the `note:` lines together, because "unreachable" has to mean from
        /// any of them.
        static func text(_ report: CapabilityReport) -> String {
            report.features.map {
                [$0.name, $0.level, $0.upgrade ?? "", $0.note ?? "", $0.consider ?? ""]
                    .joined(separator: " ")
            }.joined(separator: "\n")
        }
    }
}
