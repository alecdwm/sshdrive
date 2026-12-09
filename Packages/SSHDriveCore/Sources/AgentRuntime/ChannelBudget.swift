import Foundation
import AgentCore
import Config
import Logging
import SFTP
import SSHProcess

/// How many channels this server lets us hold at once, and what that costs
/// (docs/design/ssh.md, docs/design/sftp.md).
///
/// The master is `ssh -N` and carries **no session** of its own, so `MaxSessions` counts
/// exactly the mux clients: the metadata SFTP channel, the bulk SFTP channel, and the
/// exec channels the capability probe, the `id` identity lookup, the tier-1 sweep and the
/// helper run on.
///
/// The agent holds at most five per location: two SFTP, the helper stream, a sweep, and a
/// probe or delete walk. At 2 the bulk SFTP channel is dropped, transfers share the
/// metadata channel under the transfer scheduler, and the helper gets the one exec
/// channel. At 1 there is no exec channel at all and the location is SFTP-only in every
/// respect.
///
/// So the question the probe has to answer is not "what is `MaxSessions`" but "may I hold
/// **three** at once" - metadata, bulk, and one exec - because that is the smallest budget
/// under which the bulk channel is affordable. Two channel opens answer it, rather than
/// the ten that measuring `MaxSessions` outright would cost.
public struct ChannelBudget: Sendable, Equatable {
    /// The largest number of simultaneous channels the probe actually held. 3 means "3 or
    /// more": the probe stops there because nothing needs a fourth at the same time.
    public var concurrentChannels: Int
    /// Whether the location keeps the second, bulk SFTP channel.
    public var hasBulkChannel: Bool
    /// Whether an exec channel can be afforded at all (tier 1, the `id` probe, the helper).
    public var allowsExecChannel: Bool
    /// Whether one can be *held open for the life of the connection*, which is what tier 2
    /// needs and tier 1 does not: a sweep opens a channel, spends half a second on it and
    /// closes it, while the helper's stream lives as long as the location does. At a
    /// `MaxSessions` of 2 the one spare channel is shared by the probe and the sweep - and
    /// a sweep still runs every 30 minutes as insurance even at tier 2 - so a helper that
    /// never gave it back would cost the location the insurance sweep and the re-probe.
    /// It is refused there and `status` says why.
    public var allowsPersistentExecChannel: Bool
    /// The sentence `sshdrive status` shows. Empty when nothing was forced.
    public var note: String
    /// Whether the server said so. False when the probe met a channel that neither opened
    /// nor was refused in `ssh`'s own words (`ChannelProbeVerdict.inconclusive`): the
    /// connection runs on the channels it did get, nothing is cached, and the budget is
    /// asked again - on the live connection, and on every connect - until the server gives
    /// a clear answer.
    public var conclusive = true

    public static let unrestricted = ChannelBudget(
        concurrentChannels: 3, hasBulkChannel: true, allowsExecChannel: true,
        allowsPersistentExecChannel: true, note: "")

    /// The three cases: one channel, two, or three and up.
    public static func forConcurrentChannels(_ channels: Int) -> ChannelBudget {
        switch channels {
        case ...1:
            return ChannelBudget(
                concurrentChannels: 1, hasBulkChannel: false, allowsExecChannel: false,
                allowsPersistentExecChannel: false,
                note: "the server allows one channel at a time (MaxSessions 1): no bulk "
                    + "transfer channel and no shell access, so this location is SFTP-only "
                    + "(watch mode poll, no remote identity, no helper)")
        case 2:
            return ChannelBudget(
                concurrentChannels: 2, hasBulkChannel: false, allowsExecChannel: true,
                allowsPersistentExecChannel: false,
                note: "the server allows two channels at a time (MaxSessions 2): the bulk "
                    + "transfer channel is dropped and transfers share the metadata "
                    + "channel, so a large download slows listings; the second channel is "
                    + "kept for shell access, and is shared - the sweep and the probe take "
                    + "it in turns, and the helper cannot hold one open (watch mode sweep)")
        default:
            return .unrestricted
        }
    }

    /// The same budget, for one connection only: the probe got no clear answer past
    /// `concurrentChannels`.
    public var inconclusive: ChannelBudget {
        var budget = self
        budget.conclusive = false
        let lead =
            "the channel probe got no clear answer past \(concurrentChannels) channel(s), so "
            + "this connection uses \(concurrentChannels) and the server is asked again"
        budget.note = note.isEmpty ? lead : lead + "; " + note
        return budget
    }

    public var asJSON: [String: Any] {
        [
            "concurrentChannels": concurrentChannels,
            "bulkChannel": hasBulkChannel,
            "execChannel": allowsExecChannel,
            "persistentExecChannel": allowsPersistentExecChannel,
            "note": note,
            "conclusive": conclusive,
        ]
    }
}

/// Opens channels until one is refused, and caches the answer.
public enum ChannelProbe {

    /// A channel that never speaks SFTP inside this many seconds is a refused session,
    /// not a slow server: a refusal is an immediate process exit with
    /// `mux_client_request_session: session request failed` on stderr, so the timeout is
    /// only the backstop.
    public static let handshakeSeconds: Double = 10

    public struct Opened {
        public let channel: any RemoteSFTPChannel
        public let transport: RealSFTPTransport
    }

    /// Why a channel did not open. `Result`'s failure type has to be an `Error`, and what
    /// we actually want to carry is `ssh`'s own stderr, which is the only explanation a
    /// refused session ever gives (`mux_client_request_session: session request failed`).
    public struct Refusal: Error {
        public let diagnostics: String
        /// Whether the server refused a session, the connection died under the open, or
        /// neither can be told. Only the first may be turned into a cached budget.
        public let verdict: ChannelProbeVerdict

        public var connectionDied: Bool { verdict == .connectionDied }
    }

    /// Spawns one SFTP mux client and completes the SFTP handshake on it, which is the
    /// only proof the session was actually granted: `ssh` exits at once when it was not,
    /// and the spawn itself always succeeds.
    ///
    /// `configuration` is the base the channel's client is built from; the handshake
    /// deadline is set on top of it.
    public static func openVerifiedChannel(
        master: any RemoteMaster, root: String, uploadTag: String,
        configuration base: SFTPClient.Configuration = SFTPClient.Configuration()
    ) async -> Result<Opened, Refusal> {
        let channel: any RemoteSFTPChannel
        do {
            channel = try await master.openSFTPChannel(readinessDeadline: 15)
        } catch {
            return .failure(
                Refusal(
                    diagnostics: "\(error)",
                    verdict: ChannelProbeVerdict.classify(
                        diagnostics: "\(error)", masterIsRunning: await master.isRunning)))
        }
        var configuration = base
        configuration.metadataDeadline = .seconds(handshakeSeconds)
        do {
            let transport = try await RealSFTPTransport.connect(
                stream: channel.stream, root: root, uploadTag: uploadTag,
                configuration: configuration)
            return .success(Opened(channel: channel, transport: transport))
        } catch {
            let diagnostics = channel.stderrText
            channel.close()
            let text = diagnostics.isEmpty ? "\(error)" : diagnostics
            return .failure(
                Refusal(
                    diagnostics: text,
                    verdict: ChannelProbeVerdict.classify(
                        diagnostics: text, masterIsRunning: await master.isRunning)))
        }
    }

    /// The probe, run on a connect whenever the cache holds no trustworthy full budget.
    ///
    /// Returns the budget and, when the server allowed it, the bulk channel itself - the
    /// probe's second channel *is* the bulk channel, so nothing is opened twice.
    ///
    /// A **nil** budget means the connection died under the probe rather than the server
    /// refusing a session. Nothing is recorded then: the caller fails the connect attempt
    /// and the breaker tries again. A budget measured on a dying connection would be
    /// cached with nothing left to re-probe it.
    ///
    /// A budget that is not `conclusive` is what the connection got when a channel neither
    /// opened nor was refused: the connection runs on it, and the caller caches nothing.
    public static func probe(
        master: any RemoteMaster, root: String, uploadTag: String, locationID: String,
        configuration: SFTPClient.Configuration = SFTPClient.Configuration()
    ) async -> (budget: ChannelBudget?, bulk: Opened?) {
        // Channel 2: the bulk channel.
        let second = await openVerifiedChannel(
            master: master, root: root, uploadTag: uploadTag, configuration: configuration)
        guard case .success(let bulk) = second else {
            guard case .failure(let refusal) = second else { return (nil, nil) }
            switch refusal.verdict {
            case .connectionDied:
                Log.ssh.notice(
                    "\(locationID, privacy: .public): the connection died while probing the second channel (\(refusal.diagnostics, privacy: .public)); recording no budget"
                )
                return (nil, nil)
            case .inconclusive:
                Log.ssh.notice(
                    "\(locationID, privacy: .public): a second channel neither opened nor was refused (\(refusal.diagnostics, privacy: .public)); one channel for this connection, nothing recorded"
                )
                return (ChannelBudget.forConcurrentChannels(1).inconclusive, nil)
            case .sessionRefused:
                Log.ssh.notice(
                    "\(locationID, privacy: .public): a second channel was refused (\(refusal.diagnostics, privacy: .public))"
                )
                return (.forConcurrentChannels(1), nil)
            }
        }

        // Channel 3: not kept. It stands in for the exec channel the sweep, the `id`
        // probe and the helper each want alongside the two SFTP channels.
        let third = await openVerifiedChannel(
            master: master, root: root, uploadTag: uploadTag, configuration: configuration)
        switch third {
        case .success(let probe):
            await probe.transport.shutdown()
            probe.channel.close()
            Log.ssh.notice("\(locationID, privacy: .public): three channels held; full budget")
            return (.unrestricted, bulk)
        case .failure(let refusal):
            await bulk.transport.shutdown()
            bulk.channel.close()
            switch refusal.verdict {
            case .connectionDied:
                Log.ssh.notice(
                    "\(locationID, privacy: .public): the connection died while probing the third channel (\(refusal.diagnostics, privacy: .public)); recording no budget"
                )
                return (nil, nil)
            case .inconclusive:
                Log.ssh.notice(
                    "\(locationID, privacy: .public): a third channel neither opened nor was refused (\(refusal.diagnostics, privacy: .public)); two channels for this connection, nothing recorded"
                )
                return (ChannelBudget.forConcurrentChannels(2).inconclusive, nil)
            case .sessionRefused:
                Log.ssh.notice(
                    "\(locationID, privacy: .public): a third channel was refused (\(refusal.diagnostics, privacy: .public)); dropping the bulk channel"
                )
                return (.forConcurrentChannels(2), nil)
            }
        }
    }

    /// Asks the budget question again on a connection that is already up and running on
    /// an inconclusive budget, and answers only when the server gave a clear answer.
    ///
    /// The connection already holds its metadata channel, so two more opens ask "may I
    /// hold three at once" as the connect-time probe does. Both opening is a full budget.
    /// A refusal is a verdict only for a connection running on one channel: on two, the
    /// shared exec channel may be held by a sweep at that moment, and a refusal then says
    /// nothing about whether three would fit. Everything else answers nil, and the caller
    /// asks again later. Nothing opened here is kept.
    public static func recheck(
        master: any RemoteMaster, root: String, uploadTag: String, current: ChannelBudget,
        locationID: String,
        configuration: SFTPClient.Configuration = SFTPClient.Configuration()
    ) async -> ChannelBudget? {
        let refusalIsAVerdict = current.concurrentChannels <= 1
        let first = await openVerifiedChannel(
            master: master, root: root, uploadTag: uploadTag, configuration: configuration)
        guard case .success(let opened) = first else {
            if case .failure(let refusal) = first, refusal.verdict == .sessionRefused,
                refusalIsAVerdict
            {
                return .forConcurrentChannels(1)
            }
            return nil
        }
        let second = await openVerifiedChannel(
            master: master, root: root, uploadTag: uploadTag, configuration: configuration)
        await opened.transport.shutdown()
        opened.channel.close()
        switch second {
        case .success(let extra):
            await extra.transport.shutdown()
            extra.channel.close()
            Log.ssh.notice("\(locationID, privacy: .public): the re-check held three channels; full budget")
            return .unrestricted
        case .failure(let refusal):
            guard refusal.verdict == .sessionRefused, refusalIsAVerdict else { return nil }
            Log.ssh.notice(
                "\(locationID, privacy: .public): the re-check was refused a third channel (\(refusal.diagnostics, privacy: .public))"
            )
            return .forConcurrentChannels(2)
        }
    }
}

/// `domains/<id>/capabilities.json`, the capability report's cache.
///
/// Read-modify-write of a JSON object, touching only the keys it is given, so that the
/// capability report and this file can each own their own keys without either overwriting
/// the other. The file is in the container the cache was made with, which for the agent is
/// its environment's (`AgentEnvironment.capabilityCache`).
public struct CapabilityCache: Sendable {
    public let container: GroupContainer

    /// Held across every read-modify-write of a location's file in this process
    /// (`update`). The writers run on different actors at once - a connect storing its
    /// probe and channel budget, a lost connection marking the budget suspect, `add`
    /// storing the server's version - and each rewrites the whole object, so two that
    /// read it together each write back only their own change and the second drops the
    /// first's. A cache is made wherever one is needed (`AgentEnvironment.capabilityCache`),
    /// so the locks are the type's. There is one per location rather than one for all: a
    /// write in the container can block on file coordination for minutes
    /// (`GroupContainer`), and one location's write must not hold up another's connect.
    /// Only the agent writes the file.
    private static let locks = LocationLocks()

    public init(container: GroupContainer) {
        self.container = container
    }

    public func read(locationID: String) -> [String: Any] {
        guard let url = try? container.capabilitiesURL(locationID: locationID),
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    public func merge(locationID: String, _ values: [String: Any]) {
        update(locationID: locationID) { object in
            for (key, value) in values { object[key] = value }
            return true
        }
    }

    /// Reads the object, lets `change` edit it and, when `change` answers true, writes it
    /// back, all under the location's lock, so nothing another writer stores in between is
    /// lost. `change` must not write the file itself: the lock is not recursive.
    private func update(locationID: String, _ change: (inout [String: Any]) -> Bool) {
        CapabilityCache.locks.lock(for: locationID).withLock {
            var object = read(locationID: locationID)
            guard change(&object) else { return }
            do {
                try container.createDomainDirectory(locationID: locationID)
                let url = try container.capabilitiesURL(locationID: locationID)
                let data = try JSONSerialization.data(
                    withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: url, options: .atomic)
            } catch {
                Log.agent.error(
                    "\(locationID, privacy: .public): cannot write capabilities.json: \(error, privacy: .public)")
            }
        }
    }

    /// The cached channel budget, or nil when it has never been probed.
    ///
    /// The cache is keyed by the location rather than by the server banner, because the
    /// agent never sees a banner: its `ssh` runs at `LogLevel=ERROR`, which prints no
    /// remote version, and a mux client learns nothing at all because it speaks to the
    /// master's socket rather than to the server.
    public func channelBudget(locationID: String) -> ChannelBudget? {
        guard let stored = read(locationID: locationID)["channels"] as? [String: Any],
            let channels = stored["concurrentChannels"] as? Int
        else { return nil }
        // Measured while the connection was going away, or measured before one did: either
        // way it is not evidence any more, and the next connect re-probes. The values stay
        // in the file so an offline `status` still has something to print.
        if stored["suspect"] as? Bool == true { return nil }
        return ChannelBudget(
            concurrentChannels: channels,
            hasBulkChannel: (stored["bulkChannel"] as? Bool) ?? (channels >= 3),
            allowsExecChannel: (stored["execChannel"] as? Bool) ?? (channels >= 2),
            allowsPersistentExecChannel:
                (stored["persistentExecChannel"] as? Bool) ?? (channels >= 3),
            note: (stored["note"] as? String) ?? "")
    }

    /// Records a budget the server gave a clear answer for. An inconclusive one is never
    /// passed here.
    public func store(_ budget: ChannelBudget, locationID: String) {
        guard budget.conclusive else { return }
        var values = budget.asJSON
        values["probedAt"] = Date().timeIntervalSince1970
        values["suspect"] = false
        merge(locationID: locationID, ["channels": values])
    }

    /// Whether the cached budget is marked suspect.
    public func channelBudgetIsSuspect(locationID: String) -> Bool {
        (read(locationID: locationID)["channels"] as? [String: Any])?["suspect"] as? Bool == true
    }

    /// Marks the cached budget as suspect, so the next connect probes again.
    ///
    /// Called on every abrupt loss of a connection that was up - a master that died, two
    /// consecutive deadline misses, a path that went away, the will-sleep drop. A budget
    /// below the full three is re-probed on every connect anyway; this is what makes a
    /// full one be asked again too, so a location that probed in a bad moment does not keep
    /// that answer. Two extra channel opens on the next connect is the whole cost.
    public func markChannelBudgetSuspect(locationID: String) {
        update(locationID: locationID) { object in
            guard var channels = object["channels"] as? [String: Any],
                channels["suspect"] as? Bool != true
            else { return false }
            channels["suspect"] = true
            object["channels"] = channels
            return true
        }
    }

    /// The capability report's own half of the file. The agent never sees a server banner
    /// on this path, so what is stored beside the timestamp is `uname -sm`, the closest
    /// thing the probe can actually read.
    ///
    /// An unanswered probe (`ServerProbe.Result.unanswered`) is not a verdict about the
    /// server and does not replace one: where a probe is already stored only the SFTP
    /// extensions are refreshed, and where none is it is stored marked `unanswered`, so an
    /// offline `status` has something to print and nothing reads it as "no shell".
    public func storeProbe(
        _ probe: ServerProbe.Result, extensions: SFTPServerExtensions,
        advertised: [String] = [], locationID: String
    ) {
        update(locationID: locationID) { object in
            if probe.unanswered, var stored = object["probe"] as? [String: Any],
                stored["unanswered"] as? Bool != true
            {
                stored["sftpExtensions"] = SFTPExtensionNames.list(extensions)
                stored["sftpExtensionsAdvertised"] = advertised
                object["probe"] = stored
            } else {
                object["probe"] = [
                    "probedAt": Date().timeIntervalSince1970,
                    "uname": probe.uname,
                    "home": probe.home,
                    "shellAccess": probe.hasShellAccess,
                    "shellFailure": probe.failure,
                    "shellPrefix": probe.shellPrefix,
                    "identityKnown": probe.identity.isKnown,
                    "identity": probe.description,
                    "uid": Int(probe.identity.uid ?? 0),
                    "gid": Int(probe.identity.gid ?? 0),
                    "groups": probe.identity.supplementaryGroups.sorted().map(Int.init),
                    "findFlavour": probe.findFlavour,
                    "findTakesCmin": probe.findTakesCmin,
                    "findTakesPrintf": probe.findTakesPrintf,
                    "checksumTool": probe.checksumTool,
                    "cacheDirectory": probe.cacheDirectory,
                    "cacheNote": probe.cacheNote,
                    "helperDirectory": probe.helperDirectory,
                    "sftpExtensions": SFTPExtensionNames.list(extensions),
                    // Everything the server offered, so a missing `fsync@openssh.com` can
                    // be told from a client that failed to read one.
                    "sftpExtensionsAdvertised": advertised,
                    "unanswered": probe.unanswered,
                ] as [String: Any]
            }
            return true
        }
    }

    /// The cached probe, for a `status` that has no live connection: it is shown as
    /// `(cached; offline)` and no guesses are made from it.
    public func probe(locationID: String)
        -> (probe: ServerProbe.Result, extensions: SFTPServerExtensions, probedAt: Date)?
    {
        guard let stored = read(locationID: locationID)["probe"] as? [String: Any] else {
            return nil
        }
        var result = ServerProbe.Result()
        result.uname = stored["uname"] as? String ?? ""
        result.home = stored["home"] as? String ?? ""
        result.failure = stored["shellFailure"] as? String ?? ""
        result.shellPrefix = stored["shellPrefix"] as? String ?? ""
        result.description = stored["identity"] as? String ?? ""
        if stored["identityKnown"] as? Bool == true {
            let groups = Set((stored["groups"] as? [Int] ?? []).map { UInt32($0) })
            result.identity = ServerIdentity(
                uid: UInt32(stored["uid"] as? Int ?? 0),
                gid: UInt32(stored["gid"] as? Int ?? 0),
                supplementaryGroups: groups)
        }
        result.findFlavour = stored["findFlavour"] as? String ?? ""
        result.findTakesCmin = stored["findTakesCmin"] as? Bool ?? false
        result.findTakesPrintf = stored["findTakesPrintf"] as? Bool ?? false
        result.checksumTool = stored["checksumTool"] as? String ?? ""
        result.cacheDirectory = stored["cacheDirectory"] as? String ?? ""
        result.cacheNote = stored["cacheNote"] as? String ?? ""
        result.helperDirectory = stored["helperDirectory"] as? String ?? ""
        result.unanswered = stored["unanswered"] as? Bool ?? false
        let extensions = SFTPExtensionNames.parse(stored["sftpExtensions"] as? [String] ?? [])
        let at = Date(timeIntervalSince1970: stored["probedAt"] as? Double ?? 0)
        return (result, extensions, at)
    }

    /// The last probe the server actually answered, for a connection whose own probe went
    /// unanswered: the ladder decides on this until the re-check answers.
    public func lastAnsweredProbe(locationID: String) -> ServerProbe.Result? {
        guard let cached = probe(locationID: locationID)?.probe, !cached.unanswered else {
            return nil
        }
        return cached
    }

    /// The "Server free space" line of `status`, taken at probe time.
    ///
    /// `statvfs` is a wire call and `status` may not make one (the connection gate would
    /// hold it behind a connect attempt, or start one), so the figure is captured where a
    /// connection already exists - the probe, on every connection and on `--probe` - and
    /// read from here afterwards. A `capabilities.json` with no free-space key yields no
    /// line, which is what `status` prints as "unknown".
    public func storeFreeSpace(_ space: ServerFreeSpace, locationID: String) {
        merge(
            locationID: locationID,
            [
                "freeSpace": [
                    "freeBytes": Int(clamping: space.freeBytes),
                    "totalBytes": Int(clamping: space.totalBytes),
                    "capturedAt": space.capturedAt,
                ] as [String: Any]
            ])
    }

    public func freeSpace(locationID: String) -> ServerFreeSpace? {
        guard let stored = read(locationID: locationID)["freeSpace"] as? [String: Any],
            let total = CapabilityCache.double(stored["totalBytes"]), total > 0
        else { return nil }
        return ServerFreeSpace(
            freeBytes: UInt64(max(0, CapabilityCache.double(stored["freeBytes"]) ?? 0)),
            totalBytes: UInt64(total),
            capturedAt: CapabilityCache.double(stored["capturedAt"]) ?? 0)
    }

    /// `JSONSerialization` hands back an `Int`, a `Double` or an `NSNumber` depending on
    /// what was written and which Foundation is under us; the numbers here are byte counts
    /// well inside a `Double`'s exact range, so one reader covers all three.
    private static func double(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    /// The server's identification string, captured once by the collect connection
    /// (`add`, `set host|user|port|identity`), which is the only `ssh` the agent
    /// runs that ever sees one.
    public func storeServerVersion(_ version: String?, locationID: String) {
        guard let version, !version.isEmpty else { return }
        merge(locationID: locationID, ["serverVersion": version])
    }

    public func serverVersion(locationID: String) -> String? {
        read(locationID: locationID)["serverVersion"] as? String
    }

    /// What names the server software in `status`: the captured banner plus the SFTP
    /// extension fingerprint, which every connection has for free.
    public func software(locationID: String) -> ServerSoftware {
        ServerSoftware(
            banner: serverVersion(locationID: locationID),
            advertisedExtensions: advertisedExtensions(locationID: locationID))
    }

    /// Every extension name the last connection's SSH_FXP_VERSION carried.
    public func advertisedExtensions(locationID: String) -> [String] {
        guard let stored = read(locationID: locationID)["probe"] as? [String: Any] else {
            return []
        }
        return stored["sftpExtensionsAdvertised"] as? [String] ?? []
    }

    public func forgetChannelBudget(locationID: String) {
        update(locationID: locationID) { object in
            object.removeValue(forKey: "channels") != nil
        }
    }

    /// What a `set` that moves the location to another server or account leaves of the
    /// file (docs/design/cli.md#set): nothing the old server answered - the channel
    /// budget, the probe with the account's identity, its `find`, its checksum tool and
    /// the helper's directory, and the free space. The server's version stays only as
    /// `serverVersion`, the one the move's own collect connection read from the new
    /// server; without one the old server's goes too.
    public func forgetServer(locationID: String, keepingServerVersion serverVersion: String?) {
        update(locationID: locationID) { object in
            var kept: [String: Any] = [:]
            if let serverVersion, !serverVersion.isEmpty { kept["serverVersion"] = serverVersion }
            object = kept
            return true
        }
    }
}

/// A lock per location, made the first time it is asked for and kept for the life of the
/// process.
private final class LocationLocks: @unchecked Sendable {
    private let lock = NSLock()
    private var locks: [String: NSLock] = [:]

    func lock(for locationID: String) -> NSLock {
        lock.withLock {
            if let existing = locks[locationID] { return existing }
            let made = NSLock()
            locks[locationID] = made
            return made
        }
    }
}

extension AgentEnvironment {
    /// `capabilities.json` in this agent's own container.
    public var capabilityCache: CapabilityCache { CapabilityCache(container: container) }
}
