import Foundation
import XCTest

import SSHProcess
@testable import ServerModel

/// The teardown scenarios: what happens to the things we start on a server when the
/// client goes away, and the process-group regression that made a Tailscale SSH node kill
/// its own sibling sessions (`docs/design/testing.md`).
///
/// Every one of these runs a real shell in a real process group, because the whole
/// question is which processes a signal reaches.
final class HeartbeatScenarios: XCTestCase {

    private var servers: [FakeSSHD] = []
    private var markers: [String] = []
    /// The `$TMPDIR` of the shells `openDirectly` starts, made on first use. A wrapper a
    /// row kills leaves its stamp and mark files here, and they go with the scenario.
    private var scratch: URL?

    override func tearDown() async throws {
        for server in servers { server.shutdown() }
        servers = []
        for marker in markers { Self.killAll(matching: marker) }
        markers = []
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        scratch = nil
    }

    private func scratchDirectory() throws -> URL {
        if let scratch { return scratch }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-heartbeat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        scratch = directory
        return directory
    }

    private func sshd(_ profile: ServerProfile) throws -> FakeSSHD {
        if let reason = FakeSSHD.unavailabilityReason(for: profile) {
            throw XCTSkip("\(profile.name): \(reason)")
        }
        let server = try FakeSSHD(profile: profile)
        servers.append(server)
        return server
    }

    /// A sleep duration nothing else on this box will be using. A fixed marker costs an
    /// hour once: a run that leaves an orphan behind makes every later run count it, which
    /// is exactly the orphan these scenarios are about.
    private func marker() -> String {
        let value = String(Int.random(in: 40_000 ... 49_999))
        markers.append(value)
        return value
    }

    /// Counts live processes whose command line contains `needle`, ignoring zombies:
    /// `pgrep` counts them, so "did I kill it?" is unanswerable from a name match alone;
    /// the process state is the one to read. `ProcessTable` reads `ps` rather than
    /// `/proc`, because these scenarios must run on Darwin too.
    private static func count(matching needle: String) -> Int {
        ProcessTable.count(matching: needle)
    }

    private static func killAll(matching needle: String) {
        ProcessTable.killAll(matching: needle)
    }

    private func waitUntil(
        _ condition: @escaping () -> Bool, timeout: TimeInterval = 15
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return condition()
    }

    /// The precondition both Tailscale rows rest on: the session and the bystander really
    /// are in one process group that belongs to **neither** of them - `tailscaled`'s. A
    /// platform whose `posix_spawn` declines to join an existing group would otherwise
    /// turn the regression proof into a test of nothing, so it skips by name.
    private static func requireSharedProcessGroup(
        channel: FakeExecChannel, bystander: SpawnedProcess
    ) throws {
        guard ProcessTable.shareAForeignProcessGroup(channel.pid, bystander.pid) else {
            throw XCTSkip(
                "this box's posix_spawn would not put the session into tailscaled's process "
                    + "group (session pgid \(ProcessTable.processGroup(of: channel.pid).map(String.init) ?? "?"), "
                    + "bystander pgid \(ProcessTable.processGroup(of: bystander.pid).map(String.init) ?? "?")); "
                    + "a shared process group cannot be run here, and is skipped rather than faked")
        }
    }

    /// The **positive control** the bite-proof rests on, and it is deliberately not the
    /// code under test: one session that does nothing but `kill -TERM 0`, and a
    /// bystander in the same shared group. If that does not reach the bystander, this
    /// box cannot stage a shared process group at all - what `tailscaled` does to its
    /// sessions is not reproducible here - and the row skips with that sentence rather
    /// than passing for the wrong reason. On Linux it reaches it, and the regression
    /// proof below is live.
    private static func requireASharedGroupKillIsDeliverable(on server: FakeSSHD) async throws {
        let bystander = try server.openBystander(sleepSeconds: 30)
        defer {
            kill(bystander.pid, SIGKILL)
            _ = Spawn.wait(pid: bystander.pid)
        }
        let channel = try await server.openExecChannel(
            script: RemoteScript(body: "printf '%s\\000' ready; kill -TERM 0 2>/dev/null"),
            readinessDeadline: 10)
        _ = try await channel.readPayload(timeout: 10)
        var reached = false
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if !FakeSSHD.isAlive(bystander.pid) { reached = true; break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        channel.close()
        guard reached else {
            throw XCTSkip(
                "a plain `kill -TERM 0` from one session did not reach a sibling in the same "
                    + "shared process group on this box, so the blast radius `tailscaled` "
                    + "gives its sessions cannot be staged here; the shared-group bite-proof is "
                    + "skipped rather than passed for the wrong reason (Linux is the gate)")
        }
    }

    // MARK: - The Tailscale `kill -TERM 0` regression

    /// The legacy wrapper, naming `0` instead of `-$$`.
    ///
    /// A copy lives here and nowhere in `Sources/`, exactly as `SystemModelTests` keeps a
    /// copy of the 0.1.2 working-set enumerator: a regression scenario is only worth
    /// something if the old code really does fail it.
    private func legacyWrapperBody(marker: String) -> String {
        """
        sleep \(marker) </dev/null &
        __c=$!
        printf '%s\\000' started
        while IFS= read -r __l; do :; done
        trap '' TERM
        kill -TERM "$__c" 2>/dev/null
        /usr/bin/pkill -TERM -P "$__c" 2>/dev/null || true
        kill -TERM 0 2>/dev/null
        """
    }

    /// `tailscaled` puts every session of every client in **its own** process group, so
    /// the old wrapper's `kill -TERM 0` signalled all of them - the account's other
    /// sessions and the connections under them. This is the bite-proof: the old wrapper is
    /// run for real against a real shared process group and a real bystander session, and
    /// the bystander dies.
    func testTheOldWrapperKillsASiblingSessionOnAServerThatSharesAProcessGroup() async throws {
        let server = try sshd(.tailscaleSSH)
        XCTAssertTrue(ServerProfile.tailscaleSSH.sessionGrouping.isShared,
                      "Tailscale SSH puts every session in one process group")

        try await Self.requireASharedGroupKillIsDeliverable(on: server)
        let bystander = try server.openBystander(sleepSeconds: 120)
        let victim = marker()
        let script = RemoteScript(body: legacyWrapperBody(marker: victim))
        let channel = try await server.openExecChannel(script: script, readinessDeadline: 10)
        _ = try await channel.readPayload(timeout: 10)
        try Self.requireSharedProcessGroup(channel: channel, bystander: bystander)
        XCTAssertTrue(FakeSSHD.isAlive(bystander.pid), "the bystander was up before the kill")

        channel.endInput()   // the wrapper's EOF: exactly what a dead agent looks like
        let bystanderDied = await waitUntil({ !FakeSSHD.isAlive(bystander.pid) })
        XCTAssertTrue(
            bystanderDied,
            "`kill -TERM 0` in tailscaled's shared group takes the sibling session with it")
        channel.close()
    }

    /// The shipping wrapper names `-$$`, *the group this shell leads*. Under sshd that
    /// is identical to `0`, because the session is its own group leader; under Tailscale
    /// SSH it is an `ESRCH`, because the shell leads no group there. Either way the
    /// child and its children die by pid, so the tier 2 guarantee - nothing we start
    /// outlives the connection - holds on both.
    func testTheShippingWrapperSparesTheSiblingAndStillKillsItsOwnChild() async throws {
        let server = try sshd(.tailscaleSSH)
        let bystander = try server.openBystander(sleepSeconds: 120)
        let victim = marker()

        let script = RemoteScript(
            body: "printf '%s\\000' started; exec sleep \(victim)",
            heartbeat: .init(intervalSeconds: 2, timeoutSeconds: 6))
        XCTAssertTrue(script.text.contains("kill -TERM -$$"), "the group is named -$$")
        XCTAssertFalse(script.text.contains("kill -TERM 0"), "and never 0")

        let channel = try await server.openExecChannel(script: script, readinessDeadline: 10)
        _ = try await channel.readPayload(timeout: 10)
        try Self.requireSharedProcessGroup(channel: channel, bystander: bystander)
        let childStarted = await waitUntil({ Self.count(matching: "sleep \(victim)") >= 1 },
                                           timeout: 5)
        XCTAssertTrue(childStarted, "the child is running")

        channel.endInput()
        let childGone = await waitUntil({ Self.count(matching: "sleep \(victim)") == 0 },
                                       timeout: 20)
        XCTAssertTrue(
            childGone,
            "docs/design/change-detection.md: nothing we started outlives the connection, shared group or not")
        XCTAssertTrue(
            FakeSSHD.isAlive(bystander.pid),
            "and the sibling session survives, which is the whole fix")
        channel.close()
    }

    /// On an OpenSSH server the session *is* its own process group, so `-$$` and `0` name
    /// the same set, and either spelling takes the same child and everything it started.
    func testOnOpenSSHTheSameWrapperStillTakesTheChildAndItsChildren() async throws {
        let server = try sshd(.debian)
        let victim = marker()
        let script = RemoteScript(
            body: "printf '%s\\000' started; sleep \(victim)",
            heartbeat: .init(intervalSeconds: 2, timeoutSeconds: 6))
        let channel = try await server.openExecChannel(script: script, readinessDeadline: 10)
        XCTAssertEqual(channel.processGroup, channel.pid,
                       "sshd gives a session a group of its own, so -$$ == 0")
        _ = try await channel.readPayload(timeout: 10)
        let running = await waitUntil({ Self.count(matching: "sleep \(victim)") >= 1 }, timeout: 5)
        XCTAssertTrue(running)

        channel.endInput()
        let gone = await waitUntil({ Self.count(matching: "sleep \(victim)") == 0 }, timeout: 20)
        XCTAssertTrue(gone, "the group kill reaches the child and its background children")
        channel.close()
    }

    // MARK: - What the server will not do for us

    /// A bare background process started by a session **survives an abrupt client
    /// kill** - sshd reaping the session does not reach a child that has left the
    /// foreground job - and `ClientAliveInterval` changes nothing about it, set or
    /// unset. The heartbeat wrapper is therefore the only mechanism there is, not a
    /// workaround for a misconfiguration.
    func testABareBackgroundChildSurvivesAKillWithOrWithoutClientAlive() async throws {
        for profile in [ServerProfile.debian,                                  // 15/3 set
                        ServerProfile.debianShells.with(loginShell: .bashQuiet)] {  // unset
            let server = try sshd(profile)
            let survivor = marker()
            // Bare: no wrapper, no heartbeat - see docs/design/change-detection.md.
            let script = RemoteScript(
                body: "sleep \(survivor) </dev/null & printf '%s\\000' started")
            let channel = try await server.openExecChannel(script: script, readinessDeadline: 10)
            _ = try await channel.readPayload(timeout: 10)
            let started = await waitUntil({ Self.count(matching: "sleep \(survivor)") >= 1 },
                                          timeout: 5)
            XCTAssertTrue(started)

            channel.killClientAbruptly()
            try await Task.sleep(nanoseconds: 3_000_000_000)
            XCTAssertGreaterThanOrEqual(
                Self.count(matching: "sleep \(survivor)"), 1,
                "\(profile.name) (ClientAliveInterval \(profile.clientAliveInterval.map(String.init) ?? "unset")): "
                    + "the server does not clean up after us")
        }
    }

    // MARK: - The wrapper ends with its child

    /// A channel whose `sh` is `shell`, spawned here and opened with the shipping opening
    /// read. `FakeSSHD` runs every profile's script on dash or busybox ash, so bash - the
    /// `sh` that takes the `read -t` branch on this box - is spawned directly. `text` is
    /// the whole script, so a control can run an altered wrapper beside the shipping one;
    /// `group` puts the shell in a shared process group.
    private func openDirectly(
        on shell: ScriptShell, text: String, sentinel: Sentinel, joining group: pid_t? = nil
    ) async throws -> (stream: PipeByteStream, process: SpawnedProcess) {
        guard let path = shell.executablePath else { throw XCTSkip(shell.skipReason) }
        var environment = ProcessInfo.processInfo.environment
        environment["TMPDIR"] = try scratchDirectory().path
        let process = try Spawn.run(
            executable: path, argv: [path] + shell.stdinScriptArguments,
            environment: environment,
            wantsStdin: true, wantsStdout: true,
            newProcessGroup: group == nil, joinProcessGroup: group)
        let stream = PipeByteStream(
            readFD: process.stdoutFD, writeFD: process.stdinFD, label: "shell-\(shell.rawValue)")
        try await stream.write(Data(text.utf8))
        let opening = await ExecChannelOpening.read(
            from: stream, sentinel: sentinel, deadline: SystemTimeSource().deadline(after: 10))
        guard opening.opened else {
            stream.close()
            Spawn.terminate(process, grace: 1)
            throw opening.failure
        }
        return (stream, process)
    }

    /// The agent's half of the channel: a heartbeat every half second, a closed channel
    /// ignored. That is twelve per timeout, so silence can never be what ends a wrapper
    /// in these rows.
    private func heartbeats(on stream: PipeByteStream) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                try? await stream.write(RemoteScript.heartbeatLine)
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// Seconds from `start` to the channel's EOF, or nil when it has not come by `limit`.
    private func secondsToEOF(
        on stream: PipeByteStream, from start: Date, limit: TimeInterval
    ) async -> TimeInterval? {
        let deadline = SystemTimeSource().deadline(after: limit - Date().timeIntervalSince(start))
        while true {
            guard let chunk = try? await stream.read(upTo: 4096, deadline: deadline) else {
                return nil
            }
            if chunk.isEmpty { return Date().timeIntervalSince(start) }
        }
    }

    private func relayPath() -> String {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sd-relay-\(UUID().uuidString.prefix(8)).fifo").path
    }

    /// The shipping wrapper with both `kill -0` checks taken out: the control that shows
    /// what the check is worth.
    private func withoutTheChildCheck(_ text: String) -> String {
        let control = text
            .replacingOccurrences(of: "kill -0 \"$__sd_child\" 2>/dev/null || break; ", with: "")
            .replacingOccurrences(of: "    kill -0 \"$__sd_child\" 2>/dev/null || break\n", with: "")
        XCTAssertFalse(control.contains("kill -0"), "both checks are out of the control")
        return control
    }

    /// The wrapper ends when its child has, while the agent is still writing heartbeats.
    /// A child that exits early - a sweep that cannot `cd` to its root, a helper that
    /// crashes - otherwise leaves the wrapper reading heartbeats with the channel open,
    /// and the agent waits out its whole deadline for output that is never coming.
    ///
    /// Both branches: dash takes the watchdog and bash takes `read -t`, each with and
    /// without the relay FIFO the helper is fed through. The control is the same wrapper
    /// with the check taken out, under the same heartbeats: its channel is still open
    /// well after the shipping one's has closed.
    func testTheWrapperEndsWithItsChildWhileTheAgentKeepsWriting() async throws {
        let settings = RemoteScript.HeartbeatSettings(intervalSeconds: 2, timeoutSeconds: 6)
        let body = "printf '%s\\000' started; sleep 1; exit 3"
        // The child's second, one interval, the kill's 2 s grace, and slack for a busy box.
        let bound = 1 + Double(settings.intervalSeconds) + 2 + 3
        var ran: [String] = []
        for shell in [ScriptShell.dash, .bash, .busyboxAsh] {
            guard shell.isAvailable else {
                print("the wrapper's check of its child, skipped row (not faked): \(shell.rawValue): \(shell.skipReason)")
                continue
            }
            for relay in [nil, relayPath()] {
                defer { if let relay { unlink(relay) } }
                let name = shell.rawValue + (relay == nil ? "" : " with the relay")
                let script = RemoteScript(body: body, heartbeat: settings, stdinRelay: relay)
                let (stream, process) = try await openDirectly(
                    on: shell, text: script.text, sentinel: script.sentinel)
                let beating = heartbeats(on: stream)
                let eof = await secondsToEOF(on: stream, from: Date(), limit: 3 * bound)
                beating.cancel()
                stream.close()
                Spawn.terminate(process, grace: 1)
                let seconds = try XCTUnwrap(
                    eof, "\(name): the channel must close once the child has exited")
                print("the wrapper's check of its child, \(name): EOF \(String(format: "%.1f", seconds)) s after the channel opened")
                XCTAssertLessThan(
                    seconds, bound, "\(name): within one heartbeat interval and the kill's grace")
                ran.append(name)
            }

            let script = RemoteScript(body: body, heartbeat: settings)
            let (stream, process) = try await openDirectly(
                on: shell, text: withoutTheChildCheck(script.text), sentinel: script.sentinel)
            let beating = heartbeats(on: stream)
            let eof = await secondsToEOF(on: stream, from: Date(), limit: bound)
            beating.cancel()
            stream.close()
            Spawn.terminate(process, grace: 1)
            XCTAssertNil(
                eof,
                "\(shell.rawValue): the control - without the check, heartbeats alone keep the channel open")
        }
        XCTAssertTrue(ran.contains("dash"), "dash is /bin/sh on this box and must have run")
    }

    /// The check leaves a healthy child alone, and the relay still feeds it. Heartbeats
    /// keep coming past the timeout, the child - `cat` on the relay FIFO, as the helper
    /// is - keeps running, and a line the agent writes comes back through it, on both
    /// branches. `ShellScenarios.testTheWrapperDoesNotKillItsOwnHealthyChild` is the
    /// healthy-child row for dash without a relay.
    func testAHealthyChildIsLeftAloneAndStillFedOnBothBranches() async throws {
        let settings = RemoteScript.HeartbeatSettings(intervalSeconds: 2, timeoutSeconds: 6)
        let ping = "{\"op\":\"ping\",\"path\":\"a b\"}"
        var ran = 0
        for shell in [ScriptShell.dash, .bash, .busyboxAsh] {
            guard shell.isAvailable else {
                print("the wrapper's check of its child, skipped row (not faked): \(shell.rawValue): \(shell.skipReason)")
                continue
            }
            let relay = relayPath()
            defer { unlink(relay) }
            let script = RemoteScript(body: "exec cat", heartbeat: settings, stdinRelay: relay)
            let (stream, process) = try await openDirectly(
                on: shell, text: script.text, sentinel: script.sentinel)
            let beating = heartbeats(on: stream)
            try await Task.sleep(nanoseconds: UInt64(settings.timeoutSeconds + 2) * 1_000_000_000)
            XCTAssertNil(process.poll(), "\(shell.rawValue): the wrapper is still there past the timeout")

            try await stream.write(Data((ping + "\n").utf8))
            var seen = Data()
            let deadline = SystemTimeSource().deadline(after: 10)
            while !String(decoding: seen, as: UTF8.self).contains(ping) {
                guard let chunk = try? await stream.read(upTo: 4096, deadline: deadline),
                    !chunk.isEmpty
                else { break }
                seen.append(chunk)
            }
            XCTAssertTrue(
                String(decoding: seen, as: UTF8.self).contains(ping),
                "\(shell.rawValue): the relay reached the child and the child answered")

            beating.cancel()
            stream.closeWrite()
            let eof = await secondsToEOF(on: stream, from: Date(), limit: 15)
            XCTAssertNotNil(eof, "\(shell.rawValue): EOF on stdin still ends it")
            stream.close()
            Spawn.terminate(process, grace: 1)
            ran += 1
        }
        XCTAssertGreaterThanOrEqual(ran, 1, "dash must have run: it is /bin/sh here")
    }

    /// On a server that puts every session in one shared process group, the wrapper's group
    /// kill is an `ESRCH`, and the watchdog's heartbeat reader - which holds the channel's
    /// stdout - is reached only by its pid. The control takes that kill out: the wrapper
    /// exits, and the channel still does not close. The sibling session survives
    /// either way.
    func testOnASharedProcessGroupTheChannelStillClosesWithTheChild() async throws {
        let server = try sshd(.tailscaleSSH)
        let bystander = try server.openBystander(sleepSeconds: 120)
        defer {
            kill(bystander.pid, SIGKILL)
            _ = Spawn.wait(pid: bystander.pid)
        }
        guard let group = ProcessTable.processGroup(of: bystander.pid), group != bystander.pid
        else {
            throw XCTSkip(
                "the bystander is not in a foreign shared group on this box; a shared process "
                    + "group cannot be staged here and is skipped rather than faked")
        }
        let settings = RemoteScript.HeartbeatSettings(intervalSeconds: 2, timeoutSeconds: 6)
        let script = RemoteScript(
            body: "printf '%s\\000' started; sleep 1; exit 3", heartbeat: settings)
        let readerKill = "[ -n \"$__sd_reader\" ] && kill -TERM \"$__sd_reader\" 2>/dev/null\n"
        XCTAssertTrue(script.text.contains(readerKill))
        let bound = 1 + Double(settings.intervalSeconds) + 2 + 3

        for (name, text, closes) in [
            ("the shipping wrapper", script.text, true),
            ("the control", script.text.replacingOccurrences(of: readerKill, with: ""), false),
        ] {
            let (stream, process) = try await openDirectly(
                on: .dash, text: text, sentinel: script.sentinel, joining: group)
            guard ProcessTable.shareAForeignProcessGroup(process.pid, bystander.pid) else {
                stream.close()
                Spawn.terminate(process, grace: 1)
                throw XCTSkip(
                    "this box's posix_spawn would not put the session into the shared group; "
                        + "a shared process group cannot be staged here and is skipped rather "
                        + "than faked")
            }
            let beating = heartbeats(on: stream)
            let eof = await secondsToEOF(on: stream, from: Date(), limit: closes ? 3 * bound : bound)
            beating.cancel()
            let wrapperExit = process.poll()
            // Closing our end is EOF to a reader that is still there, which then exits.
            stream.close()
            Spawn.terminate(process, grace: 1)
            if closes {
                let seconds = try XCTUnwrap(eof, "\(name): the channel must close with the child")
                print("the wrapper's check of its child, shared group, \(name): EOF \(String(format: "%.1f", seconds)) s after the channel opened")
                XCTAssertLessThan(seconds, bound, name)
            } else {
                XCTAssertNotNil(wrapperExit, "\(name): the wrapper itself has exited")
                XCTAssertNil(eof, "\(name): the reader outlives the wrapper and holds the channel open")
            }
        }
        XCTAssertTrue(FakeSSHD.isAlive(bystander.pid), "and the sibling session survives")
    }

    // MARK: - A relayed line that finds no reader

    /// The shipping wrapper with its `trap '' PIPE` taken out: the control for
    /// `testARelayedLineThatFindsNoReaderLeavesTheWrapperRunning`.
    private func withoutTheSIGPIPEIgnore(_ text: String) -> String {
        let control = text.replacingOccurrences(of: "trap '' PIPE\n", with: "")
        XCTAssertNotEqual(control, text, "the shipping wrapper ignores SIGPIPE")
        return control
    }

    /// What a wrapper left in `directory`: its stamp and mark, and the relay FIFO.
    private func leftBehind(by script: RemoteScript, in directory: URL) -> [String] {
        let relay = script.stdinRelay.map { URL(fileURLWithPath: $0).lastPathComponent }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter {
            $0.hasPrefix("sshdrive-hb-\(script.sentinel.short).") || $0 == relay
        }.sorted()
    }

    /// A relayed line that meets a FIFO nobody reads. The child can exit between its
    /// `kill -0` and the write of the line, and one that has exited still answers
    /// `kill -0` until the shell reaps it; either way the write finds no reader and raises
    /// SIGPIPE, which ends the wrapper on the spot unless it is ignored. The wrapper
    /// ignores it once the child has started.
    ///
    /// That race cannot be lined up from outside the shell, so the row stages the write
    /// it ends in: a child that closes its stdin and stays alive, which makes every
    /// relayed heartbeat a write with no reader. The shipping wrapper keeps the child for
    /// as long as the heartbeats come, past the timeout, and EOF then ends both the
    /// ordinary way: the child killed and the stamp, the mark and the relay removed. The
    /// control is the same wrapper without the `trap`. On the `read -t` shells the first
    /// relayed line kills it and leaves the child running; on dash it kills the heartbeat
    /// reader, and the watchdog then reads the agent's heartbeats as silence and kills
    /// the child at the timeout.
    func testARelayedLineThatFindsNoReaderLeavesTheWrapperRunning() async throws {
        let settings = RemoteScript.HeartbeatSettings(intervalSeconds: 2, timeoutSeconds: 6)
        // Past the timeout by more than a tick, by when the dash control has killed its
        // child.
        let watched = Double(settings.timeoutSeconds + 2 * settings.intervalSeconds) + 1
        // One watchdog tick, the kill's 2 s grace, and slack for a busy box.
        let bound = Double(settings.intervalSeconds) + 2 + 3
        let scratch = try scratchDirectory()
        var ran: [String] = []
        for shell in [ScriptShell.dash, .bash, .busyboxAsh, .zsh] {
            guard shell.isAvailable else {
                print("a relayed line with no reader, skipped row (not faked): \(shell.rawValue): \(shell.skipReason)")
                continue
            }
            for control in [false, true] {
                let name = shell.rawValue + (control ? ", the control" : "")
                let child = marker()
                let script = RemoteScript(
                    body: "exec 0<&-; exec sleep \(child)", heartbeat: settings,
                    stdinRelay: scratch.appendingPathComponent("sd-unread-\(child).fifo").path)
                let (stream, process) = try await openDirectly(
                    on: shell, text: control ? withoutTheSIGPIPEIgnore(script.text) : script.text,
                    sentinel: script.sentinel)
                let beating = heartbeats(on: stream)
                defer {
                    beating.cancel()
                    stream.close()
                    Spawn.terminate(process, grace: 1)
                    Self.killAll(matching: "sleep \(child)")
                }

                if control {
                    // The child is counted by its `sleep`, exec'd once it has started,
                    // so a count of none before then is not a child that has gone.
                    let started = await waitUntil(
                        { Self.count(matching: "sleep \(child)") == 1 }, timeout: 5)
                    XCTAssertTrue(started, "\(name): the child has started")
                    let ended = await waitUntil(
                        { process.poll() != nil || Self.count(matching: "sleep \(child)") == 0 },
                        timeout: watched)
                    let wrapper = process.poll().map {
                        "ended with status \($0.status), signal \($0.signal.map(String.init) ?? "none")"
                    } ?? "is running"
                    let left = leftBehind(by: script, in: scratch)
                    let gone = Self.count(matching: "sleep \(child)") == 0
                    print(
                        "a relayed line with no reader, \(name): the wrapper \(wrapper), the child "
                            + (gone ? "is gone" : "is running") + ", left behind: \(left)")
                    XCTAssertTrue(
                        ended, "\(name): without the trap, heartbeats do not keep wrapper and child")
                    continue
                }

                try await Task.sleep(nanoseconds: UInt64(watched * 1_000_000_000))
                XCTAssertNil(process.poll(), "\(name): the wrapper is still there past the timeout")
                XCTAssertEqual(Self.count(matching: "sleep \(child)"), 1, "\(name): and so is its child")

                beating.cancel()
                stream.closeWrite()
                let eof = await secondsToEOF(on: stream, from: Date(), limit: 3 * bound)
                let seconds = try XCTUnwrap(eof, "\(name): EOF on stdin still ends it")
                print("a relayed line with no reader, \(name): EOF \(String(format: "%.1f", seconds)) s after stdin closed")
                XCTAssertLessThan(seconds, bound, "\(name): within one tick and the kill's grace")
                let exited = await waitUntil({ process.poll() != nil }, timeout: 5)
                XCTAssertTrue(exited, "\(name): the wrapper has exited")
                let killed = await waitUntil({ Self.count(matching: "sleep \(child)") == 0 }, timeout: 5)
                XCTAssertTrue(killed, "\(name): the child is killed")
                XCTAssertEqual(
                    leftBehind(by: script, in: scratch), [],
                    "\(name): the stamp, the mark and the relay are removed")
                ran.append(name)
            }
        }
        XCTAssertTrue(ran.contains("dash"), "dash is /bin/sh on this box and must have run")
    }

    // MARK: - How the wrapper's end reaches the client

    /// The wrapper's last kill is `kill -KILL -$$`, and a wrapper that leads its process
    /// group is in that group, so the signal takes it down before its `exit 0`. sshd makes
    /// the login shell the leader of a group of its own, and `sh -s` - the wrapper - leads
    /// it where the login shell replaced itself with `sh -s`, as bash, zsh and busybox ash
    /// do, and not where the login shell forked it, as dash does. Under Tailscale SSH no
    /// session leads a group. sshd reports the first as a session killed by a signal,
    /// which `ssh` returns as 255; the second ends 0.
    ///
    /// Each row runs the shipping wrapper under the profile's own login shell and process
    /// group and ends it on EOF or on silence; how the session ended must be what the
    /// profile's `wrapperEndStatus` says the client reads. Either way the child is
    /// killed, and the stamp and the mark are gone: the `rm -f` ahead of the last kill
    /// removes them, since the `EXIT` trap does not run on a `SIGKILL`.
    func testAWrapperThatLeadsItsGroupEndsKilledAndOneThatDoesNotExitsZero() async throws {
        let settings = RemoteScript.HeartbeatSettings(intervalSeconds: 2, timeoutSeconds: 6)
        let dashLogin = ServerProfile.debian.with(name: "deb (dash login)", loginShell: .dash)
        let rows: [(profile: ServerProfile, onSilence: Bool)] = [
            (.debian, false),
            (.debian, true),
            (.debian.with(name: "deb (zsh login)", loginShell: .zsh), false),
            (.alpine, false),
            (dashLogin, false),
            (dashLogin, true),
            (.tailscaleSSH, false),
        ]

        struct Open {
            var name: String
            var profile: ServerProfile
            var server: FakeSSHD
            var channel: FakeExecChannel
            var script: RemoteScript
            var child: String
        }
        // Every row is opened and ended before any is waited on: a silent row takes the
        // timeout, a tick and the kill's grace, and the rows need not take it in turn.
        var open: [Open] = []
        for (profile, onSilence) in rows {
            let name = profile.name + (onSilence ? ", on silence" : ", on EOF")
            if let reason = FakeSSHD.unavailabilityReason(for: profile) {
                print("the wrapper's end, skipped row (not faked): \(name): \(reason)")
                continue
            }
            let server = try sshd(profile)
            let child = marker()
            let script = RemoteScript(
                body: "printf '%s\\000' started; exec sleep \(child)", heartbeat: settings)
            let channel = try await server.openExecChannel(script: script, readinessDeadline: 10)
            let payload = try await channel.readPayload(timeout: 10)
            XCTAssertEqual(
                String(decoding: payload.prefix(while: { $0 != 0 }), as: UTF8.self), "started",
                "\(name): the child has started")
            if profile.sessionGrouping.isShared,
                ProcessTable.processGroup(of: channel.pid) == channel.pid
            {
                channel.close()
                print(
                    "the wrapper's end, skipped row (not faked): \(name): "
                        + "this box's posix_spawn would not "
                        + "put the session into the shared group, so it cannot be staged here")
                continue
            }
            if !onSilence { channel.endInput() }
            open.append(
                Open(
                    name: name, profile: profile, server: server, channel: channel,
                    script: script, child: child))
        }

        // The timeout, one tick, the kill's grace, and slack for a busy box.
        let bound = Double(settings.timeoutSeconds + settings.intervalSeconds) + 2 + 5
        var ran: [String] = []
        for row in open {
            defer { row.channel.close() }
            let ended = await waitUntil({ row.channel.exitStatus() != nil }, timeout: bound)
            let exit = try XCTUnwrap(
                row.channel.exitStatus(), "\(row.name): the session ended (\(ended))")
            print(
                "the wrapper's end, \(row.name): status \(exit.status), signal "
                    + (exit.signal.map(String.init) ?? "none"))
            let leads = row.profile.wrapperLeadsItsProcessGroup
            if leads {
                XCTAssertEqual(
                    exit.signal, SIGKILL,
                    "\(row.name): the wrapper leads its group and its last kill takes it")
            } else {
                XCTAssertEqual(
                    exit, ProcessExit(status: 0),
                    "\(row.name): the wrapper leads no group and reaches its `exit 0`")
            }
            // What `ssh` makes of it: a session killed by a signal is 255.
            let client: Int32 = exit.signal == nil ? exit.status : 255
            XCTAssertEqual(client, row.profile.wrapperEndStatus, "\(row.name): the model agrees")

            let killed = await waitUntil(
                { Self.count(matching: "sleep \(row.child)") == 0 }, timeout: 5)
            XCTAssertTrue(killed, "\(row.name): the child is killed either way")
            let made =
                (try? FileManager.default.contentsOfDirectory(
                    atPath: row.server.temporaryDirectory.path)) ?? []
            XCTAssertEqual(
                made.filter { $0.hasPrefix("sshdrive-hb-\(row.script.sentinel.short).") }, [],
                "\(row.name): the stamp and the mark are removed before the last kill")
            ran.append(row.name)
        }
        XCTAssertTrue(
            ran.contains("deb, on EOF"), "bash and dash are on this box and must have run")
        XCTAssertTrue(ran.contains("deb (dash login), on EOF"))
    }
}
