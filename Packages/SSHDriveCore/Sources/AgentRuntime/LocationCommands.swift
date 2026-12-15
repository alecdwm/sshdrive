import Foundation
import AgentCore
import Config
import Index
import SFTP
import Secrets
import SSHProcess
import XPCProtocols
import Logging
import ProviderCore

/// `add`, `list`, `show`, `remove`, `set`, `auth`, `mount`, `unmount` and `status`: the
/// user-facing half of the CLI, with the capability report (docs/design/cli.md).
///
/// Everything here runs in the agent, because the CLI is a pure XPC client and even `add`
/// connects from the agent. The CLI's only jobs are to parse the flags and to
/// be the terminal the collect connection's prompts are relayed to.
public enum LocationCommands {

    /// The container of the agent the command runs against, and its `capabilities.json`.
    private static var container: GroupContainer {
        AgentCommandContext.manager.environment.container
    }

    private static var capabilityCache: CapabilityCache {
        AgentCommandContext.manager.environment.capabilityCache
    }

    /// The terminal, with the CLI's verbosity applied.
    ///
    /// The CLI prints nothing of its own when a command succeeds, and the narration a
    /// command makes while it runs is written here and relayed there, so this is the only
    /// place that can hold it back: `narrate` reaches the terminal only when the command
    /// carried `verbose`. A warning, a refusal and a prompt are relayed either way, since
    /// they are what the user has to read to answer or to act.
    struct CommandRelay: Sendable {
        let relay: (any TerminalRelaying)?
        let verbose: Bool

        init(_ relay: (any TerminalRelaying)?, arguments: [String: String]) {
            self.relay = relay
            self.verbose = arguments["verbose"] == "true"
        }

        /// The command talking about its own progress.
        func narrate(_ text: String) {
            if verbose { relay?.note(text) }
        }

        /// Something the user has to know whether they asked for detail or not.
        func warn(_ text: String) {
            relay?.note(text)
        }
    }

    public static func run(
        command: String, arguments: [String: String], relay: (any TerminalRelaying)?
    ) async throws -> Data {
        switch command {
        case "add": return try await add(arguments, relay: relay)
        case "list": return try await list()
        case "show": return try await show(arguments)
        case "remove": return try await remove(arguments)
        case "set": return try await set(arguments, relay: relay)
        case "auth": return try await auth(arguments, relay: relay)
        case "mount": return try await mount(arguments)
        case "unmount": return try await unmount(arguments)
        case "status": return try await status(arguments)
        default:
            throw SSHDriveAgentError.notImplemented.asNSError("Unknown command \"\(command)\".")
        }
    }

    // MARK: add

    /// `add`, in the order it runs: resolve and show, warn about the environment, connect
    /// once with the command the location will use later, record, probe, mount.
    private static func add(_ arguments: [String: String], relay: (any TerminalRelaying)?) async throws -> Data {
        guard let destinationText = arguments["destination"] else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "add needs a destination: [user@]host-or-alias[:port].")
        }
        let destination = try LocationDestination.parse(destinationText)

        var sshOptions: [String] = []
        for option in (arguments["sshOptions"] ?? "").split(separator: "\u{1}") where !option.isEmpty {
            sshOptions += ["-o", String(option)]
        }
        if let identity = arguments["identity"], !identity.isEmpty {
            sshOptions += ["-o", "IdentitiesOnly=yes"]
        }
        if let jump = arguments["jump"], !jump.isEmpty {
            // Stored the way a `~/.ssh/config` ProxyJump resolves: `ssh -G` reports it and
            // the agent rebuilds every hop as its own ProxyCommand. It is never handed to
            // `ssh` as an option.
            _ = try JumpHop.parseChain(jump)
            sshOptions += ["-o", "ProxyJump=\(jump)"]
        }

        var location = Location(
            nickname: arguments["nickname"],
            host: destination.host,
            user: destination.user ?? arguments["user"],
            port: destination.port ?? arguments["port"].flatMap(Int.init),
            identityFile: (arguments["identity"]?.isEmpty == false)
                ? (arguments["identity"]! as NSString).expandingTildeInPath : nil,
            sshOptions: sshOptions,
            remotePath: arguments["remotePath"],
            cacheTTL: CacheTTL(rawValue: arguments["cacheTTL"] ?? "") ?? .oneHour,
            permissions: PermissionsMode(rawValue: arguments["permissions"] ?? "") ?? .mode,
            mounted: true,
            backend: .sftp)

        let existing = try await AgentCommandContext.manager.configuration().locations
        if let clash = existing.first(where: { $0.displayName == location.displayName }) {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\"\(location.displayName)\" is already a location (\(clash.id)). "
                    + "Pick another --nickname, or remove it first.")
        }

        // The login shell snapshot is refreshed on every `add`.
        let snapshot = await AgentSSHEnvironment.shared.refresh()
        let environment = await AgentSSHEnvironment.shared.environment()

        // `ssh -G` and the diff against `ssh -F /dev/null -G`. A config
        // written for a newer Homebrew OpenSSH may use a keyword Apple's build rejects;
        // `add` reports that together with `/usr/bin/ssh -V`, so the mismatch is found
        // here rather than at the first reconnect.
        let target = SSHProcess.target(for: location)
        let attribution: SSHConfigAttribution
        do {
            attribution = try SSHConfigResolver.attribution(
                target: target, environment: environment)
        } catch let error as SSHProcessError {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(error.localizedDescription)\n"
                    + "ssh is \(SSHProcess.sshVersion() ?? "/usr/bin/ssh (version unknown)"); "
                    + "a keyword only a newer OpenSSH understands will do this.")
        }
        let display = SSHConfigDisplay.make(
            attribution: attribution,
            overrideKeywords: SSHConfigDisplay.overrideKeywords(for: target))

        let terminal = CommandRelay(relay, arguments: arguments)
        terminal.narrate("\(location.host) resolves to:")
        terminal.narrate(display.text)

        // The terminal can differ from the snapshot. Compare and say which the agent will
        // use, because "works in a terminal" means "works in a fresh login shell" and this
        // is where the user finds that out.
        for warning in environmentWarnings(arguments: arguments, snapshot: snapshot) {
            terminal.warn(warning)
        }

        let identityFiles = attribution.resolved.identityFiles
        let request = CollectConnection.Request(
            locationID: location.id,
            target: target,
            environment: environment,
            askpassPath: AgentCommandContext.manager.secrets.askpassPath,
            resolution: attribution.resolved,
            identityFiles: identityFiles)
        let collector = CollectConnection(
            request: request, broker: AgentCommandContext.manager.secrets.broker, relay: relay)

        terminal.narrate("Connecting once to check, with the command SSH Drive will use later.")
        // Every note `AddFlow` makes is about an attempt that did not work and what is
        // being tried instead, so all of them are relayed.
        let outcome = await AddFlow.run(
            hostKeyChecking: arguments["trustFirst"] == "true" ? "accept-new" : "ask",
            allowKeyAgent: arguments["noPassword"] != "true",
            note: { [weak relay] in relay?.note($0) },
            runner: collector)

        guard outcome.authenticated else {
            let hint = AddFlow.identityHint(
                touchKeys: outcome.failure.flatMap { failure -> [String] in
                    if case let .needsAHumanEveryTime(_, keys) = failure { return keys }
                    return []
                } ?? [],
                identityFiles: identityFiles,
                fingerprints: CollectConnection.fingerprints(
                    of: identityFiles, environment: environment),
                destination: destinationText)
            let message = outcome.failure?.message(identityHint: hint)
                ?? "Could not authenticate."
            // Nothing has been written yet: the location is created only after the collect
            // connection has succeeded, so there is no half-added location to clean up.
            throw SSHDriveAgentError.notAuthenticated.asNSError(message)
        }

        location.agentDependent = outcome.agentDependent
        location.secrets = collector.committedKeys.sorted()

        let created = location
        do {
            // The keychain holds what the collect connection used, so every failure from
            // here on, the config write's included, goes through the rollback below.
            try await AgentCommandContext.manager.mutateConfiguration { file in
                file.locations.removeAll { $0.id == created.id }
                file.locations.append(created)
            }
            // The one `ssh` that ever sees the server's identification string has just
            // run. It is written after the location exists, so an `add` that failed to
            // authenticate leaves no domain directory behind.
            capabilityCache.storeServerVersion(
                collector.remoteSoftwareVersion, locationID: created.id)

            terminal.narrate("Connecting for real, from the stored answers.")
            // The location's own master, with `StrictHostKeyChecking=yes`, no relay and no
            // terminal: exactly the connection every later reconnect makes. If this works,
            // the promise that a location which passes `add` works from the agent has been
            // demonstrated rather than asserted.
            let runtime = try await AgentCommandContext.manager.runtime(for: created)
            await AgentCommandContext.manager.noteUserAtTerminal(locationID: created.id)
            // `LocationRuntime.start()` deliberately swallows a failed `applyConnection`,
            // because a location whose server is down still has to mount.
            // `add` is the one moment where that is wrong: the user is at the terminal,
            // nothing is mounted yet, and a location added against a root the server does
            // not have would come back `.serverUnreachable` for ever. Re-running it here
            // is what puts the `NO_SUCH_FILE` of a mistyped `--remote-path` back in front
            // of the catch below, which is the only thing that can name the path.
            //
            // Confidence: inferred, not measured. Without this line,
            // `add --remote-path /srv/typo` answers "No row for
            // NSFileProviderRootContainerItemIdentifier."
            try await runtime.applyConnection()
            let root = try await runtime.rootDescription()
            let items = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            try await AgentCommandContext.manager.addDomain(for: created)

            var report: [String: Any] = [
                "id": created.id,
                "name": created.displayName,
                "host": created.host,
                "user": created.user ?? attribution.resolved.user ?? "",
                "port": created.port ?? attribution.resolved.port ?? 22,
                "remotePath": root,
                "entries": items.items.count,
                "agentDependent": created.agentDependent,
                "secrets": created.secrets.compactMap { SecretKey(account: $0)?.report },
                "mount": "~/Library/CloudStorage/SSHDrive-\(created.displayName)",
                "resolution": display.lines.map(\.text),
                "jumpChain": display.jumpChain.map(\.host),
            ]
            let first = await firstDeploymentReport(
                location: created, runtime: runtime,
                detector: await AgentCommandContext.manager.detector(locationID: created.id),
                relay: relay)
            if let sentence = first.helperNotice { report["helperNotice"] = sentence }
            if let capability = first.capabilities { report["capabilities"] = capability }
            return try ControlCommands.json(report)
        } catch {
            // `add` must fail cleanly, without leaving a half-added location.
            await AgentCommandContext.manager.dropRuntime(locationID: created.id)
            _ = try? await AgentCommandContext.manager.removeDomain(for: created)
            _ = try? await AgentCommandContext.manager.mutateConfiguration { file in
                file.locations.removeAll { $0.id == created.id }
            }
            if let url = try? container.domainURL(locationID: created.id) {
                try? FileManager.default.removeItem(at: url)
            }
            // With the config entry gone, the items the collect connection used are settled
            // as `remove` settles a removed location's (`KeychainCleanup`): an item another
            // location names or can use stays.
            narrate(
                await KeychainCleanup.run(
                    named: Set(created.secrets), command: "add",
                    manager: AgentCommandContext.manager),
                to: terminal)
            // The wire carries status classes, not errno, so the one thing
            // `add` can usefully say about a `NO_SUCH_FILE` here is which path it was: at
            // this point authentication has already succeeded, so a missing root is a
            // typo in `--remote-path` and nothing else.
            if let sftp = error as? SFTPError, sftp == .noSuchFile {
                throw SSHDriveAgentError.noSuchItem.asNSError(
                    "The server has no \(created.remotePath ?? "home directory") for "
                        + "\(LocationCommands.destinationText(created)). Nothing was added.")
            }
            throw error
        }
    }

    /// What the keychain step did, as `-v` prints it, for a command that fails after it
    /// and so has no reply to carry it.
    private static func narrate(
        _ keychain: (removed: [String], kept: [KeychainCleanup.Plan.Kept]), to terminal: CommandRelay
    ) {
        if !keychain.removed.isEmpty {
            terminal.narrate("Keychain items removed: \(keychain.removed.joined(separator: ", "))")
        }
        for kept in keychain.kept {
            terminal.narrate("Keychain item kept: \(kept.item) (\(kept.reason))")
        }
    }

    /// `add` compares the CLI's own two values with the snapshot before connecting and,
    /// when they differ, prints both and says which the agent will use.
    static func environmentWarnings(
        arguments: [String: String], snapshot: LoginShellSnapshot
    ) -> [String] {
        var out: [String] = []
        let agentPath = snapshot.path ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        if let terminalPath = arguments["terminalPATH"], terminalPath != agentPath {
            out.append(
                "Your terminal's PATH differs from the login shell snapshot SSH Drive will "
                    + "use.\n  terminal: \(terminalPath)\n  SSH Drive: \(agentPath)")
        }
        let agentSocket = snapshot.sshAuthSock ?? ""
        let terminalSocket = arguments["terminalSSHAuthSock"] ?? ""
        if terminalSocket != agentSocket {
            out.append(
                "Your terminal's SSH_AUTH_SOCK differs from the one SSH Drive will use.\n"
                    + "  terminal: \(terminalSocket.isEmpty ? "(unset)" : terminalSocket)\n"
                    + "  SSH Drive: \(agentSocket.isEmpty ? "(unset)" : agentSocket)\n"
                    + "  A key reachable only through the terminal's agent passes `ssh` there "
                    + "and fails from SSH Drive.")
        }
        return out
    }

    // MARK: list

    private static func list() async throws -> Data {
        let file = try await AgentCommandContext.manager.configuration()
        let domains = (try? await AgentCommandContext.manager.existingDomainDescriptions()) ?? []
        var rows: [[String: Any]] = []
        for location in file.locations {
            let mounted = domains.contains { $0.hasSuffix("(\(location.id))") }
            rows.append([
                "id": location.id,
                "name": location.displayName,
                "destination": destinationText(location),
                "secrets": location.secrets.compactMap { SecretKey(account: $0)?.report },
                "secretsInQuestion":
                    location.secretsInQuestion.compactMap { SecretKey(account: $0)?.report },
                "mounted": mounted,
                "cacheTTL": location.cacheTTL.rawValue,
                "state": await stateWord(location),
                "backend": location.backend.rawValue,
            ])
        }
        return try ControlCommands.json(["macID": file.macID, "locations": rows])
    }

    static func destinationText(_ location: Location) -> String {
        var text = location.host
        if let user = location.user { text = "\(user)@\(text)" }
        if let port = location.port { text += ":\(port)" }
        return text
    }

    /// `mounted` / `online` / `offline` / `not mounted`, without connecting anything: a
    /// `list` that dialled every server would take a minute on a laptop in a train.
    ///
    /// **Answered from the gate, never from `ssh -O check`.** The gate is what holds a
    /// location's connection, so it already knows: `connected` is the whole
    /// of "online", and the breaker's own sentence - backing off, no network path,
    /// stopped until the user acts - is the whole of the reason. The other route,
    /// `runtime.isConnected()` -> `SSHBackedTransport.isMasterAlive()` ->
    /// `SSHMaster.check()`, spawns `ssh -O check` and waits up to 10 s for it with the
    /// master's actor held, which a report may not do: a `status` printed while Finder is
    /// listing would queue behind that actor along with everything else.
    static func stateWord(_ location: Location) async -> String {
        guard location.mounted else { return "not mounted" }
        guard await AgentCommandContext.manager.startedRuntime(locationID: location.id) != nil
        else {
            // A location whose last start failed is not idle: the next request or command
            // naming it starts it again, and `status` prints why it failed.
            let failed = await AgentCommandContext.manager.startFailure(locationID: location.id)
            return failed == nil ? "idle (not connected)" : "not started"
        }
        guard let gate = await AgentCommandContext.manager.gate(locationID: location.id) else {
            // No gate is a `.fake` backend: there is no connection to be offline from.
            return "online"
        }
        if await gate.isConnected { return "online" }
        // "offline" is not the whole answer. The breaker knows whether the location is
        // backing off, has no path at all, or has stopped until the user acts, and a stop
        // that waits for the user is the one they have to be told about.
        return "offline (\(await gate.stateSentence()))"
    }

    /// The "Server free space" line for a location with no runtime up: whatever the last
    /// probe left in `capabilities.json`, with its age, or `unknown`.
    static func cachedFreeSpace(locationID: String) async -> String {
        guard let space = capabilityCache.freeSpace(locationID: locationID) else {
            return ServerFreeSpace.unknownSentence
        }
        return space.sentence(now: AgentCommandContext.manager.environment.clock.now())
    }

    // MARK: show

    private static func show(_ arguments: [String: String]) async throws -> Data {
        let location = try await resolve(arguments)
        let environment = await AgentSSHEnvironment.shared.environment()
        let snapshot = await AgentSSHEnvironment.shared.current()
        let target = SSHProcess.target(for: location)

        var report: [String: Any] = [
            "id": location.id,
            "name": location.displayName,
            "destination": destinationText(location),
            "remotePath": location.remotePath ?? "(the account's home)",
            "backend": location.backend.rawValue,
            "cacheTTL": location.cacheTTL.rawValue,
            "permissions": location.permissions.rawValue,
            "watchMode": location.watchMode.rawValue,
            "helper": location.helper,
            "createCheck": location.createCheck.rawValue,
            "agentDependent": location.agentDependent,
            "sshOptions": location.sshOptions,
            // Secrets present by kind, never their values.
            "secrets": location.secrets.compactMap { SecretKey(account: $0)?.report },
            "secretsInQuestion":
                location.secretsInQuestion.compactMap { SecretKey(account: $0)?.report },
            "ssh": SSHProcess.sshVersion() ?? "cannot run \(SSHProcess.sshBinaryPath)",
            "sshBinary": SSHProcess.sshBinaryPath,
            "environment": snapshotReport(snapshot),
            // Whether the location runs with IdentityAgent=none or through the key agent.
            "keyAgent": location.agentDependent
                ? "authenticates through the key agent only; the mount waits for it after login"
                : "IdentityAgent=none; no key agent is ever consulted for this location",
            "mount": "~/Library/CloudStorage/SSHDrive-\(location.displayName)",
        ]

        if location.backend == .sftp {
            do {
                let attribution = try SSHConfigResolver.attribution(
                    target: target, environment: environment)
                let display = SSHConfigDisplay.make(
                    attribution: attribution,
                    overrideKeywords: SSHConfigDisplay.overrideKeywords(for: target))
                report["resolution"] = display.lines.map(\.text)
                report["overridden"] = display.overridden.map(\.text)
                report["jumpChain"] = display.jumpChain.map(\.spec)
                if let hand = display.handWrittenProxyCommand {
                    report["proxyCommandWarning"] =
                        "the resolved ProxyCommand runs ssh itself (\(hand)); that inner ssh "
                        + "escapes every option SSH Drive sets. Prefer ProxyJump."
                }
                // The ProxyCommand the agent actually builds, so `show` can be diffed
                // against `ps` when a chain misbehaves.
                if let proxy = ProxyChainBuilder.proxyCommand(
                    for: (try? attribution.resolved.jumpChain()) ?? [],
                    identityAgentNone: target.identityAgentNone)
                {
                    report["proxyCommand"] = proxy
                }
            } catch {
                report["resolutionError"] = error.localizedDescription
            }
        }

        let domains = (try? await AgentCommandContext.manager.existingDomainDescriptions()) ?? []
        report["domain"] = domains.contains { $0.hasSuffix("(\(location.id))") }
            ? "registered" : "not registered"
        report["state"] = await stateWord(location)

        if let gate = await AgentCommandContext.manager.gate(locationID: location.id) {
            report["connection"] = await gate.report(includeCounters: false)
        }
        if let runtime = await AgentCommandContext.manager.startedRuntime(locationID: location.id) {
            report["lastError"] = await runtime.lastErrorText() ?? "none"
            report["channels"] = await runtime.channelReport()
            if let capability = try? await capabilityReport(
                location: location, runtime: runtime, forceProbe: false,
                detector: await AgentCommandContext.manager.detector(locationID: location.id))
            {
                report["capabilities"] = capability.asJSON
            }
            report["notShown"] = (try? await runtime.notShown())?.map {
                ["path": $0.path, "reason": $0.reason]
            } ?? []
        } else if let cached = capabilityCache.probe(locationID: location.id) {
            let budget = capabilityCache.channelBudget(locationID: location.id) ?? .unrestricted
            report["capabilities"] = CapabilityReport.make(
                probe: cached.probe, extensions: cached.extensions, location: location,
                allowsExecChannel: budget.allowsExecChannel, probedAt: cached.probedAt,
                cached: true, freeSpace: await cachedFreeSpace(locationID: location.id),
                helper: helperState(location: location, cached: cached.probe)).asJSON
        }
        return try ControlCommands.json(report)
    }

    static func snapshotReport(_ snapshot: LoginShellSnapshot) -> String {
        guard snapshot.succeeded else {
            return "login shell snapshot failed (\(snapshot.diagnostic ?? "no diagnostic")); "
                + "using launchd's PATH and SSH_AUTH_SOCK"
        }
        var text = "PATH and SSH_AUTH_SOCK from \(snapshot.shell)"
        text += "; PATH \(snapshot.path ?? "(launchd's)")"
        text += snapshot.sshAuthSock.map { ", SSH_AUTH_SOCK \($0)" } ?? ", no SSH_AUTH_SOCK"
        if snapshot.interactiveOnly {
            text += "; read with -ic, so a PATH set only in .login is missed"
        }
        return text
    }

    // MARK: remove

    private static func remove(_ arguments: [String: String]) async throws -> Data {
        let file = try await AgentCommandContext.manager.configuration()
        let targets: [Location]
        if arguments["all"] == "true" {
            targets = file.locations
        } else {
            targets = [try await resolve(arguments)]
        }
        guard !targets.isEmpty else {
            return try ControlCommands.json([
                "removed": [String](), "secretsRemoved": [String](),
                "secretsKept": [[String: String]](), "helperRemoved": [String](),
                "helperKept": [[String: String]](),
            ])
        }

        var removed: [String] = []
        var helperRemoved: [String] = []
        // Each location whose helper stays on its server, with the reason `-v` prints.
        var helperKept: [[String: String]] = []
        // --keep-files: where the system put each location's downloaded files.
        var preserved: [[String: String]] = []
        // The keychain items the locations removed so far named.
        var named: Set<String> = []
        // A refusal part-way through `--all` still settles the keychain items of the
        // locations already removed, before it is reported.
        var refusal: (any Error)?
        let keepFiles = arguments["keepFiles"] == "true"
        let removalMode: DomainRemovalMode = keepFiles ? .preserveDownloadedUserData : .removeAll
        // `ssh -G` of each location, shared by the helper check and the keychain step.
        let resolver = KeychainCleanup.CommandResolver()
        for location in targets {
            do {
                // Refuses while uploads are pending unless --force. Under --keep-files the
                // system keeps the changed files with the downloaded ones, so the refusal
                // says the server never gets them, not that they are lost.
                if arguments["force"] != "true", await unsentChanges(of: location) > 0 {
                    throw SSHDriveAgentError.notImplemented.asNSError(
                        "\(location.displayName) has changes that are not uploaded yet, which "
                            + (keepFiles
                                ? "--keep-files keeps on this Mac but never uploads."
                                : "removing it would drop.")
                            + " Wait, or pass --force.")
                }
                // Saved before anything below, none of which can be put back: a save that
                // fails leaves the location, its domain, its helper and its keychain items
                // as they were. Once it is saved, whatever the teardown leaves behind is a
                // domain or an index directory no location owns, which the next start
                // removes.
                try await AgentCommandContext.manager.mutateConfiguration { config in
                    config.locations.removeAll { $0.id == location.id }
                }
                // On its last connection the helper binary and its directory come off the
                // server, when no other location of this Mac logs in to the same
                // user@hostname:port as `ssh -G` resolves it (`HelperCleanup`). The stream
                // has to stop before the file goes, and both need the connection that is
                // about to be dropped.
                // Everything this command is about to remove counts as gone, or `remove --all`
                // over two locations on one host would leave the binary behind for a sibling
                // that is being removed in the same breath. Without a connection nothing is
                // removed, and the reply says so for a location whose helper is on or whose
                // `helper off` still owes the removal.
                let notConnected = helperNotConnected
                if let detector = await AgentCommandContext.manager.detector(locationID: location.id) {
                    let targetIDs = Set(targets.map(\.id))
                    let others = file.locations.filter { !targetIDs.contains($0.id) }
                    var kept: String?
                    switch await HelperCleanup.decide(
                        location, others: others,
                        destination: { await resolver.destination(of: $0) })
                    {
                    case .remove:
                        if let taken = await detector.shutDownHelper(removeFromServer: true) {
                            helperRemoved += taken
                        } else if location.helper || location.helperRemovalOwed {
                            kept = notConnected
                        }
                    case .keep(let why):
                        kept = why
                    }
                    if let kept {
                        Log.agent.notice(
                            "\(location.id, privacy: .public): remove left the helper on the server for \(location.displayName, privacy: .public): \(kept, privacy: .public)"
                        )
                        helperKept.append(["name": location.displayName, "reason": kept])
                    }
                } else if location.backend == .sftp, location.helper || location.helperRemovalOwed {
                    helperKept.append(["name": location.displayName, "reason": notConnected])
                }
                if let path = try? await AgentCommandContext.manager.removeDomain(
                    for: location, mode: removalMode)
                {
                    preserved.append(["name": location.displayName, "path": path])
                }
                await AgentCommandContext.manager.dropRuntime(locationID: location.id)
                if !keepFiles,
                    let url = try? container.domainURL(locationID: location.id)
                {
                    try? FileManager.default.removeItem(at: url)
                }
                removed.append(location.displayName)
                named.formUnion(location.secrets + location.secretsInQuestion)
            } catch {
                refusal = error
                break
            }
        }

        // Each keychain item a removed location named that no remaining location names or
        // can be answered from, decided once against the locations that are left, so a
        // location removed in the same command keeps nothing alive (`KeychainCleanup`).
        let keychain = await KeychainCleanup.run(
            named: named, command: "remove", resolver: resolver,
            manager: AgentCommandContext.manager)
        if let refusal { throw refusal }
        return try ControlCommands.json([
            "removed": removed,
            "secretsRemoved": keychain.removed,
            "secretsKept": keychain.kept.map { ["item": $0.item, "reason": $0.reason] },
            "keepFiles": keepFiles,
            "preserved": preserved,
            "helperRemoved": helperRemoved,
            "helperKept": helperKept,
        ])
    }

    // MARK: set

    private static func set(_ arguments: [String: String], relay: (any TerminalRelaying)?) async throws -> Data {
        let location = try await resolve(arguments)
        guard let keyText = arguments["key"], let value = arguments["value"] else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "set needs a key and a value: sshdrive set <name> <\(LocationSettingKey.allNames)> <value>")
        }

        // `set <name> option add|remove <SSHOPTION>` is its own shape.
        if keyText == "option" {
            return try await setOption(location: location, arguments: arguments, relay: relay)
        }

        let key = try LocationSettingKey.named(keyText)
        var updated = location
        try key.apply(value, to: &updated)
        // The path the location already has, while its root resolves somewhere other than
        // the path recorded for it, takes the root as it now resolves: the new index the
        // change starts records it at the first connection (`RootCheck`).
        var takesMovedRoot = false
        if key == .remotePath, updated == location,
            let gate = await AgentCommandContext.manager.gate(locationID: location.id)
        {
            takesMovedRoot = await gate.rootHasMoved
        }
        guard updated != location || takesMovedRoot else {
            return try ControlCommands.json([
                "name": location.displayName, "key": key.rawValue, "value": value,
                "changed": false,
            ])
        }
        // Display names stay unique, as `add` keeps them, so `<name>` resolves to one location.
        if updated.displayName != location.displayName {
            let existing = try await AgentCommandContext.manager.configuration().locations
            if let clash = existing.first(where: {
                $0.id != location.id && $0.displayName == updated.displayName
            }) {
                throw SSHDriveAgentError.notImplemented.asNSError(
                    "\"\(updated.displayName)\" is already a location (\(clash.id)). "
                        + "Pick another \(key.rawValue), or remove it first.")
            }
        }

        var notes: [String] = []
        // The subset of `notes` that describes what the change does to the cache, the
        // mount folder or the server: a consequence the user has to know about even when
        // they asked for the change, so the CLI prints these with no `-v`.
        var warnings: [String] = []
        // host, user, port and identity change what the stored secrets are keyed on or
        // which key is offered. Whether they also point the location at another server or
        // account is read off what `ssh -G` resolves before and after.
        let change = key.requiresCollectConnection
            ? await resolvedChange(from: location, to: updated) : .unchanged
        // A new root, server or account can make every path in the index name another
        // file, so the domain goes and comes back and the cache with it.
        let recreatesDomain = key.recreatesDomain || change.movesServer
        if recreatesDomain {
            notes.append(
                try await recreationWarning(location, by: key.rawValue, arguments: arguments))
            warnings.append(notes.last!)
        } else if key.requiresCollectConnection {
            notes.append(
                "\(key.rawValue) leaves the server and the account as they were, so the "
                    + "domain is kept: cached files and pending uploads stay.")
        }
        if key.renamesDomainInPlace {
            // `add(domain)` with the identifier the system already holds and a new
            // displayName renames the domain in place. The mount directory under
            // ~/Library/CloudStorage is renamed, nothing is re-fetched, and an upload the
            // system was holding is still pending and still flushes afterwards. So this is
            // not refused while uploads are pending and drops no cache; the one thing it
            // does is move the folder, which anything holding a path to it will notice.
            notes.append(
                "the Finder sidebar entry and the folder under ~/Library/CloudStorage are "
                    + "renamed in place; cached files and pending uploads are kept.")
            // The folder moves, which anything holding a path to it will notice.
            warnings.append(notes.last!)
        }

        var check = Recheck()
        if key.requiresCollectConnection {
            // So they re-run the collect connection `add` makes, before the change is saved.
            notes.append("\(key.rawValue) changes what the stored secrets are keyed on; "
                + "checking the connection before saving.")
            CommandRelay(relay, arguments: arguments).narrate(notes.last!)
            check = try await recheck(&updated, from: location, relay: relay)
        }
        // A removal `helper off` still owes is owed to the server the location used then:
        // a move to another server or account clears it in the same save
        // (`helperLeftOnOldServer`).
        let owedOnOldServer = change.movesServer && location.helperRemovalOwed
        if owedOnOldServer { updated.helperRemovalOwed = false }
        var saved = updated
        try await save(saved, settling: check.collected, arguments: arguments, relay: relay)

        // `helper off` was saved owing the removal of the binary and its directory from
        // the server (`helperRemovalOwed`), and makes it now over the connection that is
        // still up, by `remove`'s rule (`HelperCleanup`). A location with no connection
        // makes it on its next one. `-v` prints what went, why it stays, or that it waits.
        if key == .helper, saved.helperRemovalOwed {
            saved = await turnHelperOff(saved, was: location, notes: &notes)
        }
        if owedOnOldServer, let note = await helperLeftOnOldServer(location) {
            notes.append(note)
        }

        let wasMounted = location.mounted
        await AgentCommandContext.manager.dropRuntime(locationID: location.id)
        if recreatesDomain {
            // Deliberately not `renamesDomainInPlace`, nor a change that keeps the server:
            // removing the domain first is exactly what would throw the cache and the
            // pending uploads away, and the system does not need it.
            _ = try? await AgentCommandContext.manager.removeDomain(for: location)
        }
        if key.dropsIndex, let url = try? container.domainURL(locationID: location.id) {
            // A new root invalidates every path in the index, and the root recorded in it
            // goes with it.
            try? FileManager.default.removeItem(at: url)
        } else if change.movesServer {
            // Another server or account: the index keeps the pin markers, waiting for
            // their paths there, and nothing else of the old server's.
            forgetServer(of: location, keepingServerVersion: check.serverVersion)
            await AgentCommandContext.manager.forgetRecordedRoot(locationID: location.id)
        }
        // The eviction loop reads the TTL on every pass, and a mounted location
        // gets a fresh evictor from `runtime(for:)` below; this covers the unmounted case
        // and makes the intent explicit rather than incidental.
        if key == .cacheTTL {
            await AgentCommandContext.manager.applyCacheTTL(locationID: saved.id, ttl: saved.cacheTTL)
        }
        if wasMounted { try await remount(saved) }
        let keychain = await settle(check.released, of: saved)
        return try ControlCommands.json([
            "name": saved.displayName, "key": key.rawValue, "value": value, "changed": true,
            "notes": notes, "warnings": warnings,
            "secretsRemoved": keychain.removed,
            "secretsKept": keychain.kept.map { ["item": $0.item, "reason": $0.reason] },
        ])
    }

    /// `set <name> option add|remove <SSHOPTION>` (docs/design/cli.md). The location is
    /// resolved with its `-o` list as it is and as it will be (`OptionChange`). An edit
    /// that changes anything the login can depend on is checked with the collect
    /// connection before it is saved, as a `set` of the host, user, port or identity is,
    /// and re-creates the domain when it moves the server or the account as those do; any
    /// other edit is saved without connecting. Either way the connection restarts with the
    /// new list, and a mounted location's runtime is back before the command returns:
    /// nothing else would start its change detection and eviction again until a File
    /// Provider call, which an idle mount may not make for hours.
    private static func setOption(
        location: Location, arguments: [String: String], relay: (any TerminalRelaying)?
    ) async throws -> Data {
        guard let operation = arguments["value"], let option = arguments["option"] else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "sshdrive set <name> option add|remove <SSHOPTION>")
        }
        var updated = location
        switch operation {
        case "add":
            if !updated.sshOptions.contains(option) { updated.sshOptions += ["-o", option] }
        case "remove":
            updated.sshOptions = SSHCommandBuilder.removingOption(option, from: updated.sshOptions)
        default:
            throw SSHDriveAgentError.notImplemented.asNSError("option takes add or remove.")
        }
        guard updated != location else {
            return try ControlCommands.json([
                "name": location.displayName, "sshOptions": location.sshOptions,
                "changed": false,
            ])
        }

        var notes: [String] = []
        // As in `set`: what the change does to the cache, printed with no `-v`.
        var warnings: [String] = []
        var check = Recheck()
        let change = await resolvedChange(from: location, to: updated)
        if change.movesServer {
            notes.append(try await recreationWarning(location, by: option, arguments: arguments))
            warnings.append(notes.last!)
        }
        if let reason = change.reason {
            notes.append("\(option): \(reason); checking the connection before saving.")
            CommandRelay(relay, arguments: arguments).narrate(notes.last!)
            check = try await recheck(&updated, from: location, relay: relay)
        }
        // As in `set`: a move clears a helper removal the old server is owed.
        let owedOnOldServer = change.movesServer && location.helperRemovalOwed
        if owedOnOldServer { updated.helperRemovalOwed = false }
        let saved = updated
        try await save(saved, settling: check.collected, arguments: arguments, relay: relay)

        if owedOnOldServer, let note = await helperLeftOnOldServer(location) {
            notes.append(note)
        }
        await AgentCommandContext.manager.dropRuntime(locationID: location.id)
        if change.movesServer {
            _ = try? await AgentCommandContext.manager.removeDomain(for: location)
            forgetServer(of: location, keepingServerVersion: check.serverVersion)
            await AgentCommandContext.manager.forgetRecordedRoot(locationID: location.id)
        }
        if location.mounted { try await remount(saved) }
        let keychain = await settle(check.released, of: saved)
        return try ControlCommands.json([
            "name": saved.displayName, "sshOptions": saved.sshOptions, "changed": true,
            "notes": notes, "warnings": warnings,
            "secretsRemoved": keychain.removed,
            "secretsKept": keychain.kept.map { ["item": $0.item, "reason": $0.reason] },
        ])
    }

    /// Why a location's helper stays on its server when it has no connection to remove it
    /// over, as `remove -v` and `set -v` print it.
    private static let helperNotConnected = "not connected, so its server was not checked"

    /// `set <name> helper off` on the server (docs/design/cli.md), for `saved`, saved with
    /// the helper off and the removal owed: the removal made over the connection the
    /// location had before the change, which `set` drops straight after
    /// (`DomainManager.removeHelper`). Once it is made, removed or kept, the debt is
    /// cleared in `config.json`; with no connection it stays, and the location's next
    /// connection makes it. Answers the location as saved, and appends what `-v` prints.
    private static func turnHelperOff(
        _ saved: Location, was location: Location, notes: inout [String]
    ) async -> Location {
        let manager = AgentCommandContext.manager
        switch await manager.removeHelper(of: location) {
        case .removed(let files):
            if !files.isEmpty {
                notes.append("Helper files removed: \(files.joined(separator: ", "))")
            }
        case .kept(let why):
            Log.agent.notice(
                "\(location.id, privacy: .public): set helper off left the helper on the server for \(location.displayName, privacy: .public): \(why, privacy: .public)"
            )
            notes.append("Helper kept for \(location.displayName) (\(why))")
        case .notConnected:
            notes.append(
                "Helper removal waits for the next connection of \(location.displayName) "
                    + "(\(helperNotConnected))")
            return saved
        }
        let id = saved.id
        do {
            try await manager.mutateConfiguration { file in
                if let index = file.locations.firstIndex(where: { $0.id == id }) {
                    file.locations[index].helperRemovalOwed = false
                }
            }
            var settled = saved
            settled.helperRemovalOwed = false
            return settled
        } catch {
            Log.agent.error(
                "\(location.id, privacy: .public): could not record that the helper removal is made; the next connection makes it again: \(error, privacy: .public)"
            )
            return saved
        }
    }

    /// What a `set` that moves `location` to another server or account does with a helper
    /// removal it still owes the old server (`helperRemovalOwed`), once the move is saved
    /// with the debt cleared, so that no connection to the new server is ever asked to
    /// remove anything for the old one. Over a connection to the old server that is still
    /// up, the removal is made there by `remove`'s rule (`DomainManager.removeHelper`).
    /// Without one the old server keeps the helper, as `remove` leaves it for a location
    /// that is not connected, and the note `-v` prints says on which account and in which
    /// directory: the one the last probe of the old server named, or the default. Nil when
    /// the connection found nothing of this build to remove.
    private static func helperLeftOnOldServer(_ location: Location) async -> String? {
        let outcome = await AgentCommandContext.manager.removeHelper(of: location)
        let account: String
        if let resolved = await KeychainCleanup.CommandResolver().destination(of: location) {
            account = "\(resolved)"
        } else {
            account = (location.user.map { "\($0)@" } ?? "") + location.host
                + (location.port.map { ":\($0)" } ?? "")
        }
        let why: String
        switch outcome {
        case .removed(let files):
            return files.isEmpty
                ? nil : "Helper files removed from \(account): \(files.joined(separator: ", "))"
        case .kept(let reason):
            why = reason
        case .notConnected:
            why = helperNotConnected
        }
        let probed = capabilityCache.probe(locationID: location.id)?.probe.knownHelperDirectory ?? ""
        let directory = probed.isEmpty ? "~/.cache/sshdrive" : probed
        Log.agent.notice(
            "\(location.id, privacy: .public): set moved \(location.displayName, privacy: .public) to another server and left the helper on \(account, privacy: .public) in \(directory, privacy: .public): \(why, privacy: .public)"
        )
        return "Helper kept for \(location.displayName) on \(account) in \(directory) (\(why))"
    }

    /// `ssh -G` of the location as it is and with the change made, compared. A location on
    /// the fake backend runs no `ssh`, so nothing it resolves can move.
    private static func resolvedChange(from location: Location, to updated: Location) async
        -> OptionChange
    {
        guard location.backend == .sftp else { return .unchanged }
        let environment = await AgentSSHEnvironment.shared.environment()
        func resolved(_ location: Location, _ which: String) -> SSHConfigResolution? {
            do {
                return try SSHConfigResolver.resolve(
                    target: SSHProcess.target(for: location), environment: environment)
            } catch {
                Log.agent.notice(
                    "\(location.id, privacy: .public): set: ssh -G failed for \(location.displayName, privacy: .public) \(which, privacy: .public) the change: \(error, privacy: .public)"
                )
                return nil
            }
        }
        return OptionChange(
            before: resolved(location, "before"), after: resolved(updated, "after"),
            identityAgentNone: !location.agentDependent)
    }

    /// The changes a location has not uploaded yet: the uploads the agent has in flight,
    /// or the items in the domain's pending set that wait for an upload, which the system
    /// offers again on its own schedule (docs/design/offline.md), whichever is more.
    /// Removing the domain cancels both. A plain removal loses the changes; under
    /// `--keep-files` the system keeps the changed files on the Mac, where nothing
    /// uploads them (measured on macOS 27.2, 2026-12-09).
    private static func unsentChanges(of location: Location) async -> Int {
        let manager = AgentCommandContext.manager
        var inFlight = 0
        if let runtime = await manager.startedRuntime(locationID: location.id) {
            inFlight = await runtime.pendingUploadCount()
        }
        let pending = await manager.environment.replica.pendingItems(locationID: location.id)
        return max(inFlight, (pending ?? []).filter(\.awaitsUpload).count)
    }

    /// What a `set` that re-creates the domain warns, `what` being the key or the option
    /// that does it (docs/design/cli.md). It refuses instead while the location has
    /// changes that are not uploaded yet, unless `--force`.
    private static func recreationWarning(
        _ location: Location, by what: String, arguments: [String: String]
    ) async throws -> String {
        let unsent = await unsentChanges(of: location)
        if unsent > 0, arguments["force"] != "true" {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(location.displayName) has changes that are not uploaded yet; \(what) "
                    + "re-creates the domain, which would drop them. Wait, or pass --force.")
        }
        let warning =
            "\(what) re-creates the File Provider domain, so the local cache is dropped and "
            + "every file is downloaded again on demand"
        return unsent > 0
            ? warning + ", and \(unsent) change(s) not uploaded yet are lost." : warning + "."
    }

    /// What the collect connection of a `set` leaves to settle: the items the location
    /// named that the connection did not use, settled once the change has gone through,
    /// and the ones it stored that the location did not name, settled if the change cannot
    /// be saved.
    private struct Recheck {
        var released: Set<String> = []
        var collected: Set<String> = []
        /// The server's version as the collect connection read it, which a server move
        /// keeps in `capabilities.json` (`forgetServer(of:keepingServerVersion:)`).
        var serverVersion: String?
    }

    /// The collect connection a `set` runs before it saves a change the login can depend
    /// on (docs/design/cli.md). It fails, changing nothing, when the connection does not
    /// authenticate. Otherwise `updated` records the pass that did and names what both
    /// connections used, so a `set` that fails after the save leaves every item named
    /// until the change has gone through. An item the location had in question that the
    /// connection used moves to its `secrets`; the rest are settled with the items the old
    /// settings used, since they were in question under those settings.
    private static func recheck(
        _ updated: inout Location, from location: Location, relay: (any TerminalRelaying)?
    ) async throws -> Recheck {
        let outcome = try await recollect(for: updated, relay: relay)
        guard outcome.authenticated else {
            throw SSHDriveAgentError.notAuthenticated.asNSError(
                outcome.failure?.message(identityHint: nil)
                    ?? "Could not authenticate with the new setting; nothing was changed.")
        }
        updated.agentDependent = outcome.agentDependent
        updated.secrets = Array(Set(updated.secrets + outcome.storedKeys)).sorted()
        updated.secretsInQuestion.removeAll { outcome.storedKeys.contains($0) }
        let named = Set(location.secrets + location.secretsInQuestion)
        return Recheck(
            released: named.subtracting(outcome.storedKeys),
            collected: Set(outcome.storedKeys).subtracting(named),
            serverVersion: outcome.serverVersion)
    }

    /// Saves a `set`'s change before anything is torn down, because the teardown cannot be
    /// undone: removing the domain drops the replica, every cached file and any pending
    /// upload, a new remote path deletes the index, and `helper off` takes the binary off
    /// the server. A save that fails leaves the location running and mounted with its old
    /// settings and its old `secrets`, and `collected`, the items the collect connection
    /// stored that the location did not name, are settled as a failed `add` settles its
    /// own.
    private static func save(
        _ updated: Location, settling collected: Set<String>, arguments: [String: String],
        relay: (any TerminalRelaying)?
    ) async throws {
        do {
            try await AgentCommandContext.manager.mutateConfiguration { file in
                if let index = file.locations.firstIndex(where: { $0.id == updated.id }) {
                    file.locations[index] = updated
                }
            }
        } catch {
            if !collected.isEmpty {
                narrate(
                    await KeychainCleanup.run(
                        named: collected, command: "set", manager: AgentCommandContext.manager),
                    to: CommandRelay(relay, arguments: arguments))
            }
            throw SSHDriveAgentError.notImplemented.asNSError(
                "Could not save config.json: \(error.localizedDescription) Nothing was changed.")
        }
    }

    /// A mounted location back after a `set` has dropped its runtime, or mounted by
    /// `mount`: a new runtime, with change detection and eviction, its root listed, and its
    /// domain added again or, when the system still holds it, renamed in place.
    ///
    /// The domain is added whether or not the root lists, as it is when the agent starts:
    /// a location whose connection meets a stop or an outage still mounts, and a domain a
    /// `set` re-created would otherwise stay gone until the agent restarts. The listing's
    /// failure is then the command's.
    private static func remount(_ saved: Location) async throws {
        let runtime = try await AgentCommandContext.manager.runtime(for: saved)
        await AgentCommandContext.manager.noteUserAtTerminal(locationID: saved.id)
        var listing: Error?
        do {
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
        } catch {
            listing = error
        }
        try await AgentCommandContext.manager.addDomain(for: saved)
        if let listing { throw listing }
    }

    /// What a `set` that moves the location to another server or account does to what
    /// the agent knows of the old server, once the domain has gone and before the location
    /// runs again. `capabilities.json` keeps nothing the old server answered, and the
    /// server's version only as `serverVersion`, the move's own collect connection read it
    /// (`CapabilityCache.forgetServer`): a cached full channel budget is otherwise taken
    /// on trust as soon as the bulk channel opens, which a server with `MaxSessions 2`
    /// allows. In the index (docs/design/item-index.md#a-server-move) every row of the
    /// old server goes, and the rows that carry a pin marker stay, waiting for their paths
    /// (`IndexWriter.forgetServer`). The backup goes too, since a restore from it would
    /// bring the old server's rows back; `pins.json` holds the same markers and stays. An
    /// index that cannot be opened or written goes as `remote-path` takes it, and
    /// `pins.json` keeps the markers for `pins --import`.
    private static func forgetServer(of location: Location, keepingServerVersion serverVersion: String?) {
        capabilityCache.forgetServer(locationID: location.id, keepingServerVersion: serverVersion)
        Log.agent.notice(
            "\(location.id, privacy: .public): capabilities.json forgot the old server; the next connection probes the new one"
        )
        guard let indexURL = try? container.indexURL(locationID: location.id),
            FileManager.default.fileExists(atPath: indexURL.path)
        else { return }
        if let backup = try? container.indexBackupURL(locationID: location.id) {
            try? FileManager.default.removeItem(at: backup)
        }
        let clock = AgentCommandContext.manager.environment.clock
        do {
            let index = try IndexWriter(path: indexURL.path, clock: { clock.storedTime() })
            let waiting = try index.forgetServer()
            Log.agent.notice(
                "\(location.id, privacy: .public): the index forgot the old server; \(waiting, privacy: .public) pin marker(s) wait for their paths on the new one"
            )
        } catch {
            Log.agent.error(
                "\(location.id, privacy: .public): the index could not forget the old server, so it is removed; pins.json keeps the pin markers for sshdrive pins --import: \(error, privacy: .public)"
            )
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: indexURL.path + suffix)
            }
        }
    }

    /// The items the location named under its old settings that its collect connection
    /// did not use, once the change has gone through: settled as `remove` settles a
    /// removed location's, with this location, as it is now, among those that may still
    /// use them (`KeychainCleanup`).
    private static func settle(_ released: Set<String>, of saved: Location) async
        -> (removed: [String], kept: [KeychainCleanup.Plan.Kept])
    {
        guard !released.isEmpty else { return ([], []) }
        return await KeychainCleanup.run(
            named: released, releasing: saved.id, command: "set",
            manager: AgentCommandContext.manager)
    }

    /// The collect connection again, for `set host|user|port|identity` and `auth`. Same
    /// flow, same relay, same storage rules as `add`. `masked` is what `AddFlow.run` masks
    /// from the first attempt.
    private static func recollect(
        for location: Location, relay: (any TerminalRelaying)?, masked: Set<String> = []
    ) async throws
        -> (
            authenticated: Bool, agentDependent: Bool, failure: AddFlow.Failure?,
            storedKeys: [String], serverVersion: String?
        )
    {
        let environment = await AgentSSHEnvironment.shared.environment()
        let target = SSHProcess.target(for: location)
        let attribution = try SSHConfigResolver.attribution(
            target: target, environment: environment)
        let collector = CollectConnection(
            request: CollectConnection.Request(
                locationID: location.id, target: target, environment: environment,
                askpassPath: AgentCommandContext.manager.secrets.askpassPath, resolution: attribution.resolved,
                identityFiles: attribution.resolved.identityFiles),
            broker: AgentCommandContext.manager.secrets.broker, relay: relay)
        let outcome = await AddFlow.run(
            masked: masked, note: { [weak relay] in relay?.note($0) }, runner: collector)
        // Only a server the location now uses: a `set` that does not authenticate changes
        // nothing, so the server it tried is not the location's.
        if outcome.authenticated {
            capabilityCache.storeServerVersion(
                collector.remoteSoftwareVersion, locationID: location.id)
        }
        return (
            outcome.authenticated, outcome.agentDependent, outcome.failure,
            collector.committedKeys, collector.remoteSoftwareVersion
        )
    }

    // MARK: auth

    /// `sshdrive auth <name>` (docs/design/cli.md): the collect connection `add` makes, for
    /// a location that already exists, so whatever its prompts ask for now is typed once
    /// and stored. The same two passes and storage rules as `add`: a stored answer the
    /// server refuses is masked and asked for again, and nothing is stored unless the
    /// connection authenticates. The stored password the server refused on the location's
    /// last attempt (`ConnectionGate.refusedSecret`) is masked from the first attempt, so
    /// after `passwordRefused` the server sees only the password typed at the prompt.
    ///
    /// The domain is not touched. The location records what was stored and whether it
    /// needs the key agent, and reconnects at once; a reconnect that meets a stop fails
    /// the command with the stop's sentence (`ConnectionGate.stopMessage`). Another
    /// location stopped by a refusal that the same items answer - two locations behind one
    /// key share its passphrase item, and two on one account share its password item -
    /// reconnects as well, and records an item it found missing
    /// (`ConnectionGate.retryAfterStoring`).
    ///
    /// The location's record is saved before anything acts on it. A save that fails
    /// leaves the location as it was, its connection included, and the items the
    /// connection stored that it did not name are settled as `remove` settles a removed
    /// location's, without this location, which cannot record what it keeps: otherwise
    /// they would be named by no location, and nothing would ever delete them.
    private static func auth(_ arguments: [String: String], relay: (any TerminalRelaying)?)
        async throws -> Data
    {
        let manager = AgentCommandContext.manager
        let location = try await resolve(arguments)
        guard location.backend == .sftp else {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(location.displayName) is not an ssh location; there is nothing to authenticate.")
        }
        let commandRelay = CommandRelay(relay, arguments: arguments)
        commandRelay.narrate(
            "Connecting once to check, with the command SSH Drive will use later.")
        var masked: Set<String> = []
        if let gate = await manager.gate(locationID: location.id),
            let refused = await gate.refusedSecret
        {
            masked.insert(refused)
            let subject = SecretKey(account: refused)?.subject ?? refused
            let named = subject.prefix(1).uppercased() + String(subject.dropFirst())
            commandRelay.warn("\(named) was refused on the last attempt; asking for it again.")
        }
        let outcome = try await recollect(for: location, relay: relay, masked: masked)
        guard outcome.authenticated else {
            throw SSHDriveAgentError.notAuthenticated.asNSError(
                outcome.failure?.message(identityHint: nil)
                    ?? "Could not authenticate; nothing was stored.")
        }

        var updated = location
        updated.agentDependent = outcome.agentDependent
        updated.secrets = Array(Set(location.secrets + outcome.storedKeys)).sorted()
        // An item the location had in question that its own connection used is one it uses.
        updated.secretsInQuestion.removeAll { outcome.storedKeys.contains($0) }
        let saved = updated
        if saved != location {
            do {
                try await manager.mutateConfiguration { file in
                    if let index = file.locations.firstIndex(where: { $0.id == saved.id }) {
                        file.locations[index].agentDependent = saved.agentDependent
                        file.locations[index].secrets = saved.secrets
                        file.locations[index].secretsInQuestion = saved.secretsInQuestion
                    }
                }
            } catch {
                let collected = Set(outcome.storedKeys)
                    .subtracting(location.secrets + location.secretsInQuestion)
                if !collected.isEmpty {
                    narrate(
                        await KeychainCleanup.run(
                            named: collected, without: location.id, command: "auth",
                            manager: manager),
                        to: commandRelay)
                }
                throw SSHDriveAgentError.notImplemented.asNSError(
                    "Could not save config.json: \(error.localizedDescription) "
                        + "\(location.displayName) was left as it was.")
            }
        }

        let agentDependentChanged = saved.agentDependent != location.agentDependent
        var reconnecting = false
        if saved.mounted {
            let gate = await manager.gate(locationID: saved.id)
            if let gate, !agentDependentChanged {
                let connected = await gate.isConnected
                if !connected { await gate.clearStopAndConnect() }
                reconnecting = !connected
            } else {
                // A runtime keeps the location it was built with, and the master carries
                // `IdentityAgent=none` or not by `agentDependent`, so a change to it starts
                // the runtime again from the saved location, as does a mounted location
                // with no runtime yet; `start()` is its first connection.
                await manager.dropRuntime(locationID: saved.id)
                _ = try await manager.runtime(for: saved)
                reconnecting = true
            }
            await manager.noteUserAtTerminal(locationID: saved.id)
        }

        var alsoReconnecting: [String] = []
        let stored = Set(outcome.storedKeys)
        if !stored.isEmpty {
            for other in try await manager.configuration().locations where other.id != saved.id {
                guard let gate = await manager.gate(locationID: other.id) else { continue }
                let retry = await gate.retryAfterStoring(
                    stored, recorded: Set(other.secrets + other.secretsInQuestion))
                guard retry.retried else { continue }
                alsoReconnecting.append(other.displayName)
                // Recorded on this location too, so the item is deleted with whichever of
                // the two is removed last.
                let missing = Set(retry.missing)
                guard !missing.isSubset(of: Set(other.secrets)) else { continue }
                let id = other.id
                // This location names every one of them already, so a save that fails here
                // orphans nothing: `remove` of this location would find the other one can
                // use them, keep them and record them there.
                do {
                    try await manager.mutateConfiguration { file in
                        if let index = file.locations.firstIndex(where: { $0.id == id }) {
                            file.locations[index].secrets =
                                Array(Set(file.locations[index].secrets).union(missing))
                                .sorted()
                            file.locations[index].secretsInQuestion.removeAll {
                                missing.contains($0)
                            }
                        }
                    }
                } catch {
                    Log.agent.error(
                        "\(location.id, privacy: .public): auth could not record the stored items on \(other.displayName, privacy: .public) (\(other.id, privacy: .public)): \(error, privacy: .public)"
                    )
                }
            }
        }

        // The reconnect authenticates from what is stored, with the options the location
        // runs, and checks the root: it can meet a stop the collect connection did not.
        if reconnecting, let gate = await manager.gate(locationID: saved.id),
            let message = await gate.stopMessageAfterAttempt()
        {
            throw SSHDriveAgentError.serverUnreachable.asNSError(message)
        }

        return try ControlCommands.json([
            "name": saved.displayName,
            "stored": outcome.storedKeys.sorted().compactMap { SecretKey(account: $0)?.report },
            "secrets": saved.secrets.compactMap { SecretKey(account: $0)?.report },
            "agentDependent": saved.agentDependent,
            "agentDependentChanged": agentDependentChanged,
            "reconnecting": reconnecting,
            "alsoReconnecting": alsoReconnecting,
        ])
    }

    // MARK: mount / unmount

    private static func mount(_ arguments: [String: String]) async throws -> Data {
        let location = try await resolve(arguments)
        var updated = location
        updated.mounted = true
        let saved = updated
        try await AgentCommandContext.manager.mutateConfiguration { file in
            if let index = file.locations.firstIndex(where: { $0.id == saved.id }) {
                file.locations[index] = saved
            }
        }
        let manager = AgentCommandContext.manager
        // A start that left the replica walk owed refuses every listing until the walk has
        // run, and the walk reads the replica, which needs the domain: the domain goes in
        // first and the walk runs after it, as at the launch. The domain goes in even when
        // the root does not list, as `remount` adds it, and the command then fails with
        // the listing's error.
        let runtime = try await manager.runtime(for: saved, walksOwedReconcile: false)
        await manager.noteUserAtTerminal(locationID: saved.id)
        let owesTheWalk = await runtime.isReconciling
        var listing: Error?
        if !owesTheWalk {
            do {
                _ = try await runtime.enumerateItems(
                    container: IndexWriter.rootIdentifier, pageToken: nil)
            } catch {
                listing = error
            }
        }
        try await manager.addDomain(for: saved)
        if owesTheWalk { await manager.finishReconcileLater(runtime, locationID: saved.id) }
        if let listing { throw listing }
        return try ControlCommands.json([
            "mounted": saved.displayName,
            "mount": "~/Library/CloudStorage/SSHDrive-\(saved.displayName)",
        ])
    }

    /// The domain goes in the system's remove-all mode (`DomainRemovalMode`), and the
    /// replica with it: every cached file, and every change not uploaded yet. So, as for
    /// `remote-path`, `unmount` is refused while the location has such changes, unless
    /// `--force`, and a forced one warns how many it lost (docs/design/cli.md).
    ///
    /// Saved before the domain goes, which cannot be put back: a save that fails leaves the
    /// location mounted, with its domain, its cache and its connection. A domain that
    /// outlives a saved `unmount` is one the next `unmount` removes.
    private static func unmount(_ arguments: [String: String]) async throws -> Data {
        let location = try await resolve(arguments)
        let unsent = await unsentChanges(of: location)
        if unsent > 0, arguments["force"] != "true" {
            throw SSHDriveAgentError.notImplemented.asNSError(
                "\(location.displayName) has changes that are not uploaded yet, which "
                    + "unmounting it would drop. Wait, or pass --force.")
        }
        var updated = location
        updated.mounted = false
        let saved = updated
        try await AgentCommandContext.manager.mutateConfiguration { file in
            if let index = file.locations.firstIndex(where: { $0.id == saved.id }) {
                file.locations[index] = saved
            }
        }
        try await AgentCommandContext.manager.removeDomain(for: location)
        await AgentCommandContext.manager.dropRuntime(locationID: location.id)
        // What the CLI prints with no `-v`: the changes `--force` let go.
        let warnings = unsent > 0
            ? ["unmount removes the File Provider domain, and \(unsent) change(s) not uploaded "
                + "yet are lost."]
            : []
        return try ControlCommands.json(["unmounted": saved.displayName, "warnings": warnings])
    }

    // MARK: status

    /// `sshdrive status [<name>]` (docs/design/cli.md).
    ///
    /// **Nothing here waits on the location's writer for anything it can read for
    /// itself.** A row is about eighteen facts - the hidden names, the held rows, the
    /// root set, one `item(identifier:)` per materialized file, the pin tree, the channel
    /// budget, the identity, the scheduler, the last error, the free space - and
    /// `LocationRuntime` is an actor whose index writes a directory listing in one
    /// synchronous SQLite transaction, so a hop onto it for any of them
    /// waits for a listing of a large folder to finish. So:
    ///
    /// - everything that is in the index is read through `runtime.statusIndex`, the
    ///   read-only WAL reader this database is opened with, off the writer entirely;
    /// - everything else the runtime knows is taken in **one** entry, `statusFacts()`;
    /// - the materialized set comes from the snapshot the change-detection cycle and the
    ///   eviction pass already publish, and is drained only when there is none that is
    ///   fresh;
    /// - with no `<name>` the locations run concurrently, printed back in the order
    ///   `config.json` holds them;
    /// - and each location's section is bounded by `Deadline.statusSeconds`, so one
    ///   location that has stopped answering costs its own row a note and not the report.
    private static func status(_ arguments: [String: String]) async throws -> Data {
        let manager = AgentCommandContext.manager
        let file = try await manager.configuration()
        let wanted: [Location]
        if let name = arguments["name"], !name.isEmpty {
            wanted = [try await manager.location(named: name)]
        } else {
            wanted = file.locations
        }
        let forceProbe = arguments["probe"] == "true"
        let domains = (try? await manager.existingDomainDescriptions()) ?? []

        var built = [StatusRow?](repeating: nil, count: wanted.count)
        if wanted.count <= 1 {
            for (index, location) in wanted.enumerated() {
                built[index] = await statusRow(
                    location: location,
                    mounted: domains.contains { $0.hasSuffix("(\(location.id))") },
                    forceProbe: forceProbe)
            }
        } else {
            // The sections are independent - separate runtimes, separate indexes, separate
            // gates - and one location backing off should not add its wait to the next
            // one's. The order is put back below, because the output is the order
            // `config.json` holds.
            await withTaskGroup(of: (Int, StatusRow).self) { group in
                for (index, location) in wanted.enumerated() {
                    let mounted = domains.contains { $0.hasSuffix("(\(location.id))") }
                    group.addTask {
                        (
                            index,
                            await statusRow(
                                location: location, mounted: mounted, forceProbe: forceProbe)
                        )
                    }
                }
                for await (index, row) in group { built[index] = row }
            }
        }
        return try ControlCommands.json(["locations": built.compactMap { $0?.fields }])
    }

    /// One row's worth of `[String: Any]`, as something a `Task` may carry.
    ///
    /// A class rather than a dictionary because `Deadline.run` and `withTaskGroup` want a
    /// `Sendable` result and `[String: Any]` is not one; the fields are only ever touched
    /// by the one task building this row, and then read after it has finished.
    final class StatusRow: @unchecked Sendable {
        var fields: [String: Any]
        init(_ fields: [String: Any]) { self.fields = fields }
    }

    /// The part of a row that costs nothing, then everything else under one deadline.
    private static func statusRow(
        location: Location, mounted: Bool, forceProbe: Bool
    ) async -> StatusRow {
        let row = StatusRow([
            "id": location.id,
            "name": location.displayName,
            "destination": destinationText(location),
            "mounted": mounted,
            "cacheTTL": location.cacheTTL.rawValue,
            "permissions": location.permissions.rawValue,
            "watchMode": location.watchMode.rawValue,
            "identity": location.agentDependent ? "key agent" : "IdentityAgent=none",
            "secrets": location.secrets.compactMap { SecretKey(account: $0)?.report },
            "secretsInQuestion":
                location.secretsInQuestion.compactMap { SecretKey(account: $0)?.report },
        ])
        let clock = AgentCommandContext.manager.environment.clock
        do {
            try await Deadline.race(
                "the \(location.displayName) section of status",
                seconds: Deadline.statusSeconds, clock: clock
            ) {
                await fillStatusRow(row, location: location, mounted: mounted, forceProbe: forceProbe)
            }
        } catch let expired as Deadline.Expired {
            // The row still prints. What it cannot say, it says it cannot say:
            // a report about the other locations is worth having, and the CLI's own 120 s
            // timeout would otherwise take the whole command with this one location.
            row.fields["note"] = expired.shortDescription
            if row.fields["state"] == nil { row.fields["state"] = "not answering" }
        } catch {
            row.fields["note"] = error.localizedDescription
        }
        return row
    }

    private static func fillStatusRow(
        _ row: StatusRow, location: Location, mounted: Bool, forceProbe: Bool
    ) async {
        let manager = AgentCommandContext.manager
        row.fields["state"] = await stateWord(location)

        // The location must be up for a live probe; a `status` that dialled a server the
        // user has not touched would be a surprise, so only `--probe` connects.
        var runtime = await manager.startedRuntime(locationID: location.id)
        if runtime == nil, forceProbe, location.mounted {
            runtime = try? await manager.runtime(for: location)
        }
        let detector = await manager.detector(locationID: location.id)

        guard let runtime else {
            // The start `--probe` asks for can fail after the state word was read.
            if let failure = await manager.startFailure(locationID: location.id) {
                row.fields["state"] = await stateWord(location)
                row.fields["lastError"] = failure
            }
            if let cached = capabilityCache.probe(locationID: location.id) {
                let budget = capabilityCache.channelBudget(locationID: location.id) ?? .unrestricted
                row.fields["capabilities"] = CapabilityReport.make(
                    probe: cached.probe, extensions: cached.extensions, location: location,
                    allowsExecChannel: budget.allowsExecChannel, probedAt: cached.probedAt,
                    cached: true,
                    freeSpace: await cachedFreeSpace(locationID: location.id),
                    advertisedExtensions: capabilityCache.advertisedExtensions(
                        locationID: location.id),
                    helper: helperState(location: location, cached: cached.probe),
                    software: capabilityCache.software(locationID: location.id)).asJSON
                row.fields["channels"] = budget.asJSON
            }
            if let detector { row.fields["watch"] = await detector.status() }
            return
        }

        // One entry on the writer's actor, for the things only it holds. Everything below
        // this line is either off it or out of the index's read-only reader.
        let facts = await runtime.statusFacts()
        row.fields["channels"] = facts.channels
        if let identity = facts.identity { row.fields["identityProbe"] = identity }
        row.fields["transfers"] = facts.transfers
        row.fields["lastError"] = facts.lastError ?? "none"
        // A restore of the index takes its markers back from `pins.json`, so a copy that
        // cannot be written is the user's to know about (docs/design/pinning.md).
        if let failure = facts.pinsSidecarFailure {
            row.fields["pinsCopy"] = ["error": failure.error, "since": failure.since]
        }
        if let capability = try? await capabilityReport(
            location: location, runtime: runtime, forceProbe: forceProbe, detector: detector,
            facts: forceProbe ? nil : facts)
        {
            row.fields["capabilities"] = capability.asJSON
        }

        // The Cache and Pins lines need the system's own materialized set. It is published
        // by the change-detection cycle, the eviction pass and the extension's
        // `materializedItemsDidChange`, and every *change* to it arrives as the last of
        // those - so a fresh entry is the current set, and `status` walks the replica only
        // when there is none.
        var materialized: [String]?
        if mounted {
            let now = manager.environment.clock.continuousTime()
            if let fresh = runtime.materialized.fresh(at: now) {
                materialized = fresh
            } else {
                materialized = await manager.environment.replica.materializedIdentifiers(
                    locationID: location.id)
                runtime.materialized.record(materialized, at: now)
            }
            materialized = materialized ?? []
        }

        // Everything the index can answer, from the read-only reader.
        let index = await runtime.statusIndex.report(
            hiddenReasons: facts.hiddenReasons, materialized: materialized,
            pending: facts.pendingPaths, now: manager.environment.clock.storedTime())
        row.fields["notShown"] = index.notShown
        row.fields["heldDeletions"] = index.held
        row.fields["heldLines"] = index.heldLines
        if let unavailable = index.unavailable {
            // An index rebuild, or a location that has never started. The row says so
            // rather than printing zeroes that read as facts about the server.
            row.fields["indexUnavailable"] = unavailable
        }
        if let recovery = facts.recoveryLine {
            // A restore or a rebuild at start, and the walk after it. Once the walk has
            // cleared `meta.reconciling` nothing else on the row shows that either happened.
            row.fields["indexRecovery"] = recovery
            row.fields["indexRecoveryReport"] = facts.recovery
        }

        // The tier in use, the cadence, the last sweep and where the location
        // sits on the fallback ladder. The detector is the authority where there is one,
        // which is why it is merged over the index's stored answer and not under it.
        var watch = index.watch
        if !facts.lastWatchCycle.isEmpty { watch["lastCycle"] = facts.lastWatchCycle }
        if let detector {
            watch.merge(await detector.status()) { _, live in live }
        }
        row.fields["watch"] = watch

        if mounted, index.unavailable == nil {
            let totals = EvictionPlan.totals(index.cacheCandidates)
            var cache: [String: Any] = [
                "files": totals.files,
                "bytes": totals.bytes,
                "keptFiles": totals.keptFiles,
                "keptBytes": totals.keptBytes,
                "ttl": location.cacheTTL.rawValue,
                "keptEvictedOutside": facts.keptEvictedOutside,
            ]
            if let evictor = await manager.evictor(locationID: location.id) {
                cache["nextPassInSeconds"] = await evictor.secondsUntilNextPass()
                let pass = await evictor.lastPass
                if !pass.isEmpty { cache["lastPass"] = pass }
            }
            row.fields["cache"] = cache
            row.fields["pins"] = index.pins
        }

        // A host-key stop is fixed by `sshdrive auth`, after `ssh-keygen -R` for a changed
        // key. Read from `facts.lastError`, not from the runtime again: `lastErrorText()`
        // reaches `SSHMaster` for the master's own stderr, and one report has no reason to
        // make that hop twice.
        if let advice = HostKeyAdvice.advice(
            lastError: facts.lastError, host: location.host, port: location.port,
            locationName: location.displayName)
        {
            row.fields["hostKeyProblem"] = advice.problem
            row.fields["hostKeyAdvice"] = advice.commands
        }
    }

    /// Deploying the helper puts our code on the remote machine, so `sshdrive add` says so
    /// plainly in its output, after the probe has chosen the directory so the message names
    /// the real one.
    ///
    /// Nil where no helper will be deployed - no shell, no directory, an unsupported
    /// platform, a build with no binaries - because a promise about a binary that is never
    /// uploaded is worse than silence.
    static func helperNotice(runtime: LocationRuntime, location: Location) async -> String? {
        guard location.helper else { return nil }
        let capabilities = await DomainManager.capabilities(of: runtime, location: location)
        guard capabilities.helperAvailable else { return nil }
        guard let probe = await runtime.probeForSweep(), !probe.cacheDirectory.isEmpty else {
            return nil
        }
        return "SSH Drive will upload a small helper binary to \(probe.cacheDirectory) on this "
            + "server to watch for changes; disable with "
            + "`sshdrive set \(location.displayName) helper off`"
    }

    /// The tail of `add`: the upload sentence, the bounded wait for the first deployment,
    /// and then the one capability report `add` prints.
    ///
    /// It is one function rather than three statements inside `add` because the **order**
    /// is the rule and the wait is the bound. The helper notice is printed first - it
    /// describes what is about to happen and names the directory the probe chose - and the
    /// report comes after `settleHelper`, which is bounded by `HelperSettle.addSeconds` so
    /// a server that never answers costs `add` a few seconds and nothing more. Without the
    /// wait the report describes a sweep and blames the server for it, ten seconds before
    /// `sshdrive status` says `helper 0.1.0`.
    ///
    /// Confidence: the ordering and the bound are ours and are measured here. That a
    /// deployment can hang rather than refuse is inferred from the helper's stream dying
    /// with its connection (measured on Debian, 2026-09-08), and is why the wait may not
    /// be unbounded.
    @discardableResult
    public static func firstDeploymentReport(
        location: Location, runtime: LocationRuntime, detector: ChangeDetector?,
        relay: (any TerminalRelaying)?
    ) async -> (helperNotice: String?, capabilities: [String: Any]?) {
        // `add` says this plainly in its output, after the probe has chosen the directory
        // so the message names the real one. It is said before the upload happens, and
        // before the report that describes its result.
        let notice = await helperNotice(runtime: runtime, location: location)
        if let notice { relay?.note(notice) }
        // The helper is deployed by the first change-detection cycle, which starts with
        // the location. `add` prints one capability report and the user reads it as the
        // truth about this server, so it waits - bounded - for that first attempt to
        // settle.
        if let detector { await detector.settleHelper() }
        // The report itself is not relayed: it goes back in the reply and the CLI renders
        // it (the CLI's `--json` is the same data). What the terminal is told here is
        // only what it could not work out for itself, and it is told before the wait.
        let capabilities = try? await capabilityReport(
            location: location, runtime: runtime, forceProbe: false, detector: detector)
        return (notice, capabilities?.asJSON)
    }

    /// The capability report for a live location, re-probing when asked.
    ///
    /// - Parameter detector: the location's change-detection ladder, which is the
    ///   authority on the running tier and on where tier 2 has got to. Passed in rather
    ///   than looked up so `add`'s report and `status`'s report are built by the same
    ///   code from the same source, and so a scenario can hand it one.
    /// - Parameter facts: what `status` already took from the runtime in its one entry
    ///   (`statusFacts()`). Passing them is what keeps the report from making three more
    ///   hops onto an actor a directory listing may be holding;
    ///   `add` and `--probe` pass nil, because `--probe` has just moved all three.
    public static func capabilityReport(
        location: Location, runtime: LocationRuntime, forceProbe: Bool,
        detector: ChangeDetector?, facts: LocationRuntime.StatusFacts? = nil
    ) async throws -> CapabilityReport {
        if forceProbe { await runtime.reprobeServer() }
        // The three values `status` already took in its one entry on the runtime; `add`
        // and `--probe` hand in nothing, so they are read here.
        let probe: (probe: ServerProbe.Result, extensions: SFTPServerExtensions)?
        if let facts { probe = facts.probe } else { probe = await runtime.serverProbe() }
        let allowsExecChannel: Bool
        if let facts {
            allowsExecChannel = facts.channelBudget.allowsExecChannel
        } else {
            allowsExecChannel = await runtime.channelBudgetValue().allowsExecChannel
        }
        let freeSpaceSentence: String
        if let facts {
            freeSpaceSentence = facts.freeSpace
        } else {
            freeSpaceSentence = await runtime.freeSpaceDescription()
        }
        guard let live = probe else {
            guard let cached = capabilityCache.probe(locationID: location.id) else {
                throw SSHDriveAgentError.notImplemented.asNSError("no probe for this location")
            }
            return CapabilityReport.make(
                probe: cached.probe, extensions: cached.extensions, location: location,
                allowsExecChannel: allowsExecChannel,
                probedAt: cached.probedAt, cached: true,
                freeSpace: freeSpaceSentence,
                advertisedExtensions: capabilityCache.advertisedExtensions(
                    locationID: location.id),
                helper: helperState(location: location, cached: cached.probe),
                software: capabilityCache.software(locationID: location.id))
        }
        // Read from `capabilities.json`, never from the wire: `--probe` has already
        // refreshed it above if that is what this call is, and `status` on its own may
        // not dial.
        let freeSpace = freeSpaceSentence
        // The tier the ladder is actually running, and where tier 2 has got to.
        let status = await detector?.status()
        return CapabilityReport.make(
            probe: live.probe, extensions: live.extensions, location: location,
            allowsExecChannel: allowsExecChannel,
            probedAt: capabilityCache.probe(locationID: location.id)?.probedAt ?? Date(),
            cached: false, freeSpace: freeSpace,
            advertisedExtensions: capabilityCache.advertisedExtensions(locationID: location.id),
            activeTier: status?["tier"] as? String,
            helper: await liveHelperState(location: location, runtime: runtime, status: status),
            software: capabilityCache.software(locationID: location.id))
    }

    /// Where tier 2 has got to, for a location that is up.
    ///
    /// Only a *running* stream describes the change-detection and rename lines as the
    /// helper's: the ladder offers the tier from the probe before anything is deployed,
    /// and a report taken in that window would otherwise print the sweep branch's "the
    /// server cannot run the remote helper", which is false for every server that can.
    private static func liveHelperState(
        location: Location, runtime: LocationRuntime, status: [String: Any]?
    ) async -> HelperState {
        guard location.helper else { return .off }
        if let helper = status?["helper"] as? [String: Any] {
            if helper["state"] as? String == "running" {
                return .running(
                    version: helper["version"] as? String ?? "?",
                    directory: helper["directory"] as? String ?? "?",
                    mechanism: helper["mechanism"] as? String ?? "inotify")
            }
            if let reason = helper["reason"] as? String, !reason.isEmpty {
                return .unavailable(reason)
            }
        }
        if let downgrades = status?["downgrades"] as? [[String: Any]], let last = downgrades.last {
            return .unavailable(
                "dropped from \(last["from"] as? String ?? "") to "
                    + "\(last["to"] as? String ?? "") at "
                    + "\(Date(timeIntervalSince1970: last["at"] as? Double ?? 0)): "
                    + "\(last["reason"] as? String ?? "")")
        }
        // The tier is offered and nothing has refused it yet: the binary is on its way up.
        if status?["tier"] as? String == "helper" { return .deploying }
        let capabilities = await DomainManager.capabilities(of: runtime, location: location)
        if capabilities.helperAvailable { return .deploying }
        return .unavailable(
            capabilities.helperBlockReason ?? "the server cannot run the remote helper")
    }

    /// The same for a location that is not up: what the cached probe can honestly say. A
    /// server that could run it is never reported as one that cannot.
    private static func helperState(location: Location, cached: ServerProbe.Result) -> HelperState {
        guard location.helper else { return .off }
        guard cached.hasShellAccess else {
            return .unavailable(cached.failure)
        }
        guard !cached.cacheDirectory.isEmpty else {
            return .unavailable(
                cached.cacheNote.isEmpty ? "no writable directory for helper" : cached.cacheNote)
        }
        return .unavailable("not connected; the helper starts on the next connection")
    }

    private static func resolve(_ arguments: [String: String]) async throws -> Location {
        guard let name = arguments["name"] else {
            throw SSHDriveAgentError.unknownDomain.asNSError("This command needs a location name.")
        }
        return try await AgentCommandContext.manager.location(named: name)
    }
}
