import Foundation
import SSHProcess

/// What runs on the far end of one exec channel.
protocol HostProcess: AnyObject, Sendable {
    func start()
    /// Bytes on the channel's stdin: heartbeat lines, and for the helper its root set.
    func input(_ data: Data)
    /// The agent closed stdin, which the heartbeat wrapper reads as "the agent is gone".
    func inputEOF()
    /// The agent closed the channel.
    func clientClosed()
    /// The connection under it went.
    func masterDied()
}

extension FakeRemoteHost {

    /// Which script this is, from its shape. The fake recognises the agent's scripts
    /// rather than sharing code with it, so a script that changes shape is reported in
    /// `unrecognisedScripts` instead of being answered by a guess.
    public static func classify(_ script: RemoteScript) -> ScriptKind {
        let body = script.body
        if script.heartbeat != nil, script.stdinRelay != nil { return .helper }
        if script.heartbeat != nil, body.hasPrefix("__sd_root=\"$1\"; shift") { return .sweep }
        if body.contains("probe_dir=") && body.contains("uname -s") && body.contains("id -u") {
            return .probe
        }
        if body.hasPrefix("__sd_f=\"$1\"") && body.contains("--version") { return .interrogate }
        if body.trimmingCharacters(in: .whitespacesAndNewlines)
            == "printf '%s\\000' \"$(date +%s)\""
        {
            return .serverTime
        }
        return .unknown
    }

    static func makeProcess(
        kind: ScriptKind, script: RemoteScript, host: FakeRemoteHost, channel: HostExecChannel,
        exited: @escaping @Sendable () -> Void
    ) -> HostProcess {
        switch kind {
        case .helper:
            return HelperProcess(host: host, script: script, channel: channel, exited: exited)
        case .sweep:
            host.noteSweepStarted()
            let stalls = host.takeScriptStall(.sweep)
            return OneShotProcess(
                host: host, channel: channel, exited: exited, stalls: stalls,
                stalledOutput: Self.record("\(Int64(host.serverNow))"), wrapped: true
            ) { [weak host] in
                guard let host else { return (Data(), 1, "") }
                host.noteSweep()
                return host.runSweep(script)
            }
        case .probe, .interrogate, .serverTime:
            let stalls = host.takeScriptStall(kind)
            return OneShotProcess(host: host, channel: channel, exited: exited, stalls: stalls) {
                [weak host] in
                guard let host else { return (Data(), 1, "") }
                switch kind {
                case .probe: return (host.probeOutput(), 0, "")
                case .interrogate: return (host.interrogationOutput(script), 0, "")
                default: return (Self.record("\(Int64(host.serverNow))"), 0, "")
                }
            }
        case .unknown:
            host.noteUnrecognised(script.body)
            return OneShotProcess(host: host, channel: channel, exited: exited, stalls: false) {
                (Data(), 127, "sh: the fake host does not recognise this script\n")
            }
        }
    }

    /// One NUL-terminated record, as `printf '%s\000'` prints it.
    static func record(_ text: String) -> Data {
        var data = Data(text.utf8)
        data.append(0)
        return data
    }

    // MARK: The server probe

    /// The eleven records of `ServerProbe.script`, from the profile and the cache
    /// directory's state. The probe's `mkdir -p` is real: the directory exists afterwards
    /// whenever the state lets it be made.
    func probeOutput() -> Data {
        let profile = self.profile
        let flavour = profile.findFlavour
        var versionLines: [String] = []
        if !flavour.versionBanner.line.isEmpty { versionLines.append(flavour.versionBanner.line) }
        if let banner = flavour.busyboxBanner { versionLines.append(banner) }
        let directory = cacheDirectory
        let state = cacheDirectoryState
        let cacheLine: String
        switch state {
        case .nodir:
            cacheLine = "nodir \(directory)"
        case .exec, .noexec, .unwritable:
            let now = Int64(serverNow)
            var path = ""
            for component in directory.split(separator: "/") {
                path += "/\(component)"
                if sftp.node(path) == nil { sftp.makeDirectory(path, at: now) }
            }
            cacheLine = "\(state.rawValue) \(directory)"
        }
        var out = Data()
        for value in [
            profile.unameSM, "\(uid)", "\(gid)", "\(gid)", user, profile.home,
            flavour.takesCmin ? "yes" : "no", flavour.takesPrintf ? "yes" : "no",
            versionLines.joined(separator: "\n"),
            profile.hasSHA256Sum ? "/usr/bin/sha256sum" : "",
            cacheLine,
        ] {
            out.append(Self.record(value))
        }
        return out
    }

    // MARK: The helper's interrogation

    /// `sha256sum` of the file and its own `--version`, from the bytes actually in the
    /// tree.
    func interrogationOutput(_ script: RemoteScript) -> Data {
        let path = script.arguments.first ?? ""
        let hasTool = profile.hasSHA256Sum
        var digest = ""
        if hasTool, let node = sftp.node(path), node.type == .file {
            digest = sha256(of: node.contents)
        }
        var out = Data()
        out.append(Self.record(hasTool ? "sha256sum" : "none"))
        out.append(Self.record(digest))
        out.append(Self.record(helperVersionLine(at: path) ?? ""))
        return out
    }

    // MARK: The sweep

    /// What `RemoteSweep.script` would print on this server: the server's clock, the hits
    /// of every batch with the plan's window and output format applied to the tree's
    /// change times, the prunes applied to the recursive batches, a batch's `gone` and
    /// `unreadable` records for its roots ahead of its hits where the script prints them,
    /// a recursive batch's second walk where its `find` met an error, and the closing
    /// sentinel.
    ///
    /// The account's permissions are the SFTP model's (`FakeSFTPServer.permits`): `find`
    /// prints nothing below a directory the account cannot read and search and counts it
    /// an error, except that BSD `find` skips a directory it may read and not search
    /// without a word (`SQ-093`). GNU `find` with `-print0` and no window prints the names
    /// in such a directory from their directory entries; the agent never sends GNU that
    /// shape, so the model leaves it out.
    func runSweep(_ script: RemoteScript) -> (Data, Int32, String) {
        let arguments = script.arguments
        guard let canonical = arguments.first else { return (Data(), 1, "") }
        let body = script.body
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let excludedCount = lines.filter {
            $0.hasPrefix("__sd_x") && $0.hasSuffix("=\"$1\"")
        }.count
        let batchKinds = lines.compactMap { line -> Bool? in
            guard line.hasPrefix("# batch ") else { return nil }
            return line.hasSuffix("recursive")
        }
        let printf = body.contains("-printf")
        let testsRoots = body.contains("__sd_t=unreadable")
        let walksAgain = body.contains("-exec sh -c 'for __sd_d in")
        let quietSearch = profile.findFlavour == .bsd
        var window: (ctime: Bool, minutes: Int)?
        for (flag, ctime) in [("-cmin -", true), ("-mmin -", false)] {
            guard let range = body.range(of: flag) else { continue }
            let digits = body[range.upperBound...].prefix(while: \.isNumber)
            if let minutes = Int(digits) { window = (ctime, minutes) }
        }

        // `cd -- "$__sd_root" || exit 1`: nothing at all, not even the server time.
        guard let rootNode = sftp.node(canonical), rootNode.type == .directory else {
            return (Data(), 1, "sh: cd: \(canonical): No such file or directory\n")
        }

        var rest = Array(arguments.dropFirst())
        let excluded = Array(rest.prefix(excludedCount))
        rest.removeFirst(min(excludedCount, rest.count))
        let now = serverNow
        var out = Self.record("\(Int64(now))")
        var stderr = ""
        for recursive in batchKinds {
            guard let first = rest.first, let count = Int(first) else { break }
            rest.removeFirst()
            let roots = Array(rest.prefix(count))
            rest.removeFirst(min(count, rest.count))
            func absolute(_ spelled: String) -> String {
                spelled == "." ? canonical : canonical + "/" + spelled.dropFirst(2)
            }
            // The script's tests of each root, before the batch's `find`.
            if testsRoots {
                for spelled in roots {
                    guard let tag = rootTag(absolute(spelled), floor: canonical) else { continue }
                    out.append(Self.record(tag))
                    out.append(Self.record(spelled))
                }
            }
            var failed = false
            for spelled in roots {
                let absolute = absolute(spelled)
                guard sftp.node(absolute) != nil else {
                    stderr += "find: '\(spelled)': No such file or directory\n"
                    failed = true
                    continue
                }
                guard sftp.reachable(absolute) else {
                    stderr += "find: '\(spelled)': Permission denied\n"
                    failed = true
                    continue
                }
                walk(
                    absolute: absolute, printed: spelled, depth: 0,
                    maxDepth: recursive ? nil : 1, excluded: recursive ? excluded : [],
                    window: window, now: now, printf: printf, quietSearch: quietSearch,
                    failed: &failed, stderr: &stderr, into: &out)
            }
            // `find … || find … -type d -exec sh -c '…' sh {} +`.
            if recursive, walksAgain, failed {
                for spelled in roots {
                    nameUnreadable(
                        absolute: absolute(spelled), printed: spelled, excluded: excluded,
                        into: &out)
                }
            }
        }
        out.append(Data(script.sentinel.hex.utf8))
        out.append(0)
        return (out, 0, stderr)
    }

    /// What the script's tests of one root print ahead of its batch's `find`: `gone` for
    /// a root that is a link or not a directory the shell can see, unless the nearest
    /// directory above it that the shell can see, `floor` at the latest, cannot be
    /// searched, when whether it is there cannot be told and it is `unreadable`, as is a
    /// directory the account cannot read or search. Nil for a directory it can.
    private func rootTag(_ absolute: String, floor: String) -> String? {
        let node = sftp.reachable(absolute) ? sftp.node(absolute) : nil
        if node?.type == .symlink { return "gone" }
        if let node, node.type == .directory {
            return sftp.permits(node, [.read, .search]) ? nil : "unreadable"
        }
        var above = absolute
        while above.count > floor.count {
            above = (above as NSString).deletingLastPathComponent
            guard sftp.reachable(above), let node = sftp.node(above), node.type == .directory
            else { continue }
            return sftp.permits(node, .search) ? "gone" : "unreadable"
        }
        return "gone"
    }

    /// The second walk: every directory it reaches that the account cannot read or
    /// search, named, and nothing below one.
    private func nameUnreadable(
        absolute: String, printed: String, excluded: [String], into out: inout Data
    ) {
        guard sftp.reachable(absolute), let node = sftp.node(absolute), node.type == .directory
        else { return }
        if excluded.contains(where: { Self.globMatches($0, printed) }) { return }
        guard sftp.permits(node, [.read, .search]) else {
            out.append(Self.record("unreadable"))
            out.append(Self.record(printed))
            return
        }
        for name in sftp.names(in: absolute) {
            nameUnreadable(
                absolute: "\(absolute)/\(name)",
                printed: printed == "." ? "./\(name)" : "\(printed)/\(name)",
                excluded: excluded, into: &out)
        }
    }

    private func walk(
        absolute: String, printed: String, depth: Int, maxDepth: Int?, excluded: [String],
        window: (ctime: Bool, minutes: Int)?, now: Double, printf: Bool, quietSearch: Bool,
        failed: inout Bool, stderr: inout String, into out: inout Data
    ) {
        guard let node = sftp.node(absolute) else { return }
        // `-path <glob> -prune -o …`: a pruned path is neither printed nor descended.
        if excluded.contains(where: { Self.globMatches($0, printed) }) { return }
        if node.type == .directory || node.type == .file {
            let stamp = window.map { $0.ctime ? node.ctime : node.mtime }
            let inWindow = window.map { Double(stamp ?? 0) > now - Double($0.minutes * 60) } ?? true
            if inWindow {
                if printf {
                    let size = node.type == .directory ? 4096 : node.contents.count
                    for field in [
                        printed, node.type == .directory ? "d" : "f", "\(size)",
                        "\(node.mtime).0000000000", "\(node.inode)",
                        String(node.mode & 0o7777, radix: 8), "\(node.uid)", "\(node.gid)",
                    ] {
                        out.append(Self.record(field))
                    }
                } else {
                    out.append(Self.record(printed))
                }
            }
        }
        guard node.type == .directory else { return }
        if let maxDepth, depth >= maxDepth { return }
        guard sftp.permits(node, .read) else {
            stderr += "find: '\(printed)': Permission denied\n"
            failed = true
            return
        }
        guard sftp.permits(node, .search) else {
            if !quietSearch {
                stderr += "find: '\(printed)': Permission denied\n"
                failed = true
            }
            return
        }
        for name in sftp.names(in: absolute) {
            let childPrinted = printed == "." ? "./\(name)" : "\(printed)/\(name)"
            walk(
                absolute: "\(absolute)/\(name)", printed: childPrinted, depth: depth + 1,
                maxDepth: maxDepth, excluded: excluded, window: window, now: now,
                printf: printf, quietSearch: quietSearch, failed: &failed, stderr: &stderr,
                into: &out)
        }
    }

    /// `fnmatch` without `FNM_PATHNAME`, which is what `find -path` applies: `*` crosses
    /// `/`, and a backslash makes the next character literal.
    static func globMatches(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        func match(_ i: Int, _ j: Int) -> Bool {
            if i == p.count { return j == t.count }
            switch p[i] {
            case "*":
                var k = j
                while true {
                    if match(i + 1, k) { return true }
                    if k == t.count { return false }
                    k += 1
                }
            case "?":
                return j < t.count && match(i + 1, j + 1)
            case "[":
                guard j < t.count, let close = p[(i + 1)...].firstIndex(of: "]") else {
                    return j < t.count && t[j] == "[" && match(i + 1, j + 1)
                }
                let set = p[(i + 1) ..< close]
                return set.contains(t[j]) && match(close + 1, j + 1)
            case "\\":
                guard i + 1 < p.count else { return false }
                return j < t.count && t[j] == p[i + 1] && match(i + 2, j + 1)
            default:
                return j < t.count && t[j] == p[i] && match(i + 1, j + 1)
            }
        }
        return match(0, 0)
    }
}

/// A script that prints its answer and exits: the probe, the interrogation, `date +%s`
/// and a sweep. A stalled one opens and says nothing until the agent gives up on it, or
/// until `FakeRemoteHost.resumeStalledScripts()` lets it finish.
///
/// A sweep runs under the heartbeat wrapper, so its channel ends with the wrapper's
/// status rather than the script's (`SQ-089`).
final class OneShotProcess: HostProcess, @unchecked Sendable {
    private weak var host: FakeRemoteHost?
    private let channel: HostExecChannel
    private let exited: @Sendable () -> Void
    private let stalls: Bool
    private let stalledOutput: Data
    private let wrapped: Bool
    private let output: @Sendable () -> (Data, Int32, String)
    private let lock = NSLock()
    private var done = false

    init(
        host: FakeRemoteHost, channel: HostExecChannel, exited: @escaping @Sendable () -> Void,
        stalls: Bool, stalledOutput: Data = Data(), wrapped: Bool = false,
        output: @escaping @Sendable () -> (Data, Int32, String)
    ) {
        self.host = host
        self.channel = channel
        self.exited = exited
        self.stalls = stalls
        self.stalledOutput = stalledOutput
        self.wrapped = wrapped
        self.output = output
    }

    /// The status the channel ends with once the script has: the script's own, or the
    /// wrapper's.
    private func endStatus(_ status: Int32) -> Int32 {
        guard wrapped else { return status }
        return host?.profile.wrapperEndStatus ?? status
    }

    func start() {
        guard !stalls else {
            channel.stream.emit(stalledOutput)
            host?.noteStalled(self)
            return
        }
        let (stdout, status, stderr) = output()
        if !stderr.isEmpty { channel.appendStderr(stderr) }
        channel.stream.emit(stdout)
        finish(status: endStatus(status))
    }

    /// The stall ends: the rest of the answer, after the part already printed. A stalled
    /// sweep has printed its server-time record, which the full answer starts with too.
    func resume() {
        guard lock.withLock({ !done }) else { return }
        var (stdout, status, stderr) = output()
        if !stalledOutput.isEmpty, let end = stdout.firstIndex(of: 0) {
            stdout = Data(stdout[stdout.index(after: end)...])
        }
        if !stderr.isEmpty { channel.appendStderr(stderr) }
        channel.stream.emit(stdout)
        finish(status: endStatus(status))
    }

    func input(_ data: Data) {}

    /// The heartbeat wrapper reads EOF, kills what it started and ends.
    func inputEOF() { finish(status: endStatus(0)) }

    func clientClosed() { finish(status: 0, quietly: true) }

    func masterDied() { finish(status: 255, quietly: true) }

    private func finish(status: Int32, quietly: Bool = false) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        host?.forgetStalled(self)
        channel.setExit(ProcessExit(status: status, signal: nil))
        if !quietly { channel.stream.finishOutput() }
        exited()
    }
}

/// `sshdrive-helper watch --json` under the heartbeat wrapper.
///
/// It says `ready` after the host's `helperReadyDelay` - its first walk of the root set -
/// then a heartbeat every 15 s and one NDJSON line for every change under its roots, with
/// the same metadata the real helper attaches. The wrapper's half is here too: a line on
/// stdin is a heartbeat (and a `roots` line also replaces the root set), 60 s without
/// one kills it, and EOF on stdin kills it at once.
///
/// It is the inotify build (`helper/src/watch_inotify.rs`) on a Linux server and the
/// kqueue build (`watch_kqueue.rs`) elsewhere, and the two differ where `SQ-091` says:
/// in a watched directory the account cannot read in full (`kqueueReported(_:at:)`,
/// `inotifyFollowUp(_:at:)`).
final class HelperProcess: HostProcess, @unchecked Sendable {

    enum State { case starting, ready, exited }

    private unowned let host: FakeRemoteHost
    private let channel: HostExecChannel
    private let exited: @Sendable () -> Void
    private let helperPath: String
    private let rootBytes: Data
    /// The kqueue build, which reads a directory to learn what changed in it.
    private let kqueue: Bool
    private let lock = NSLock()
    private var state = State.starting
    private var shallow: [Data] = []
    private var recursive: [Data] = []
    private var excluded: [Data] = []
    /// The roots that were not directories when the helper was given them. It `lstat`s
    /// each root once, as it walks a new root set, and puts no watch on anything that is
    /// not a directory (`directories_under` in `helper/src/walk.rs`), so nothing is ever
    /// reported through one of these.
    private var unwatchable: Set<Data> = []
    private var lastInput: Double = 0
    private var inputBuffer = Data()
    private var tasks: [Task<Void, Never>] = []
    private var frozen = false
    /// While the server's clock is before this, the helper is walking a new root set:
    /// heartbeats are not written and events are held for the end of the walk.
    private var walkingUntil: Double = -.infinity
    private var heldDuringWalk: [Data] = []
    /// The kqueue build's watched directories whose last reading failed, each with its
    /// last complete reading, name to inode.
    private var lastReadings: [Data: [Data: UInt64]] = [:]
    /// The kqueue build's watched directories it has not read in full since their watch
    /// began.
    private var neverRead: Set<Data> = []
    /// The inotify build's watched directories a change arrived in while the account could
    /// not read them in full.
    private var owed: Set<Data> = []
    /// The ordinal of the master whose session runs this helper.
    var connection = 0

    static let heartbeatSeconds: Double = 15
    static let silenceSeconds: Double = 60

    init(
        host: FakeRemoteHost, script: RemoteScript, channel: HostExecChannel,
        exited: @escaping @Sendable () -> Void
    ) {
        self.host = host
        self.channel = channel
        self.exited = exited
        kqueue = host.profile.helperWatchesWithKqueue
        let arguments = script.arguments
        helperPath = arguments.first ?? ""
        rootBytes = Data((arguments.count > 1 ? arguments[1] : host.root).utf8)
        var index = 2
        while index + 1 < arguments.count {
            let value = Data(arguments[index + 1].utf8)
            switch arguments[index] {
            case "--shallow": shallow.append(value)
            case "--recursive": recursive.append(value)
            case "--exclude": excluded.append(value)
            default: break
            }
            index += 2
        }
        unwatchable = nonDirectories(shallow + recursive)
    }

    /// The roots that exist on the server and are not directories, as the walk of a new
    /// root set finds them.
    private func nonDirectories(_ roots: [Data]) -> Set<Data> {
        Set(roots.filter { root in
            guard let node = host.sftp.node(absolute: absolute(root)) else { return false }
            return node.type != .directory
        })
    }

    /// The server path of one relative to the location root.
    private func absolute(_ path: Data) -> Data {
        var absolute = rootBytes
        if !path.isEmpty {
            absolute.append(0x2F)
            absolute.append(path)
        }
        return absolute
    }

    var isReady: Bool { lock.withLock { state == .ready } }

    func start() {
        guard let line = host.helperVersionLine(at: helperPath) else {
            let why = host.sftp.node(helperPath) == nil ? "not found" : "Permission denied"
            channel.appendStderr("sh: 1: exec: \(helperPath): \(why)\n")
            // The `exec` fails in the wrapper's child, and the wrapper ends the channel.
            finish(status: host.profile.wrapperEndStatus)
            return
        }
        let fields = line.split(separator: " ").map(String.init)
        let target = fields.count > 2 ? fields[2].split(separator: "/").map(String.init) : []
        let version = fields.count > 1 ? fields[1] : "?"
        let os = target.first ?? "?"
        let arch = target.count > 1 ? target[1] : "?"
        // The master can die between the channel opening and this line, and `masterDied`
        // has then finished a process that never registered. It stays finished.
        guard lock.withLock({ state == .starting }) else { return }
        host.register(self)
        if lock.withLock({ state == .exited }) {
            host.unregister(self)
            return
        }
        let clock = host.clock
        // The server's own clock: a jump of the Mac's wall clock is nothing to the wrapper
        // counting its 60 s.
        lock.withLock { lastInput = host.serverNow }

        let watchdog = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let due = self.lock.withLock { self.lastInput } + Self.silenceSeconds
                let now = self.host.serverNow
                if now >= due {
                    self.finish(status: self.host.profile.wrapperEndStatus)
                    return
                }
                await clock.sleep(seconds: due - now)
            }
        }
        lock.withLock { tasks.append(watchdog) }

        guard !host.helperNeverReady else { return }
        let delay = host.helperReadyDelay
        let ready = Task { [weak self] in
            await clock.sleep(seconds: delay)
            guard !Task.isCancelled else { return }
            self?.becomeReady(version: version, os: os, arch: arch)
        }
        lock.withLock { tasks.append(ready) }
    }

    private func becomeReady(version: String, os: String, arch: String) {
        let roots = lock.withLock { () -> Int? in
            guard state == .starting else { return nil }
            state = .ready
            return shallow.count + recursive.count
        }
        guard let roots else { return }
        readWatchedDirectories()
        emit([
            "op": "ready", "version": version, "os": os, "arch": arch,
            "mechanism": kqueue ? "kqueue + 60s sweep" : "inotify", "roots": roots,
        ])
        let clock = host.clock
        let beat = Task { [weak self] in
            while !Task.isCancelled {
                await clock.sleep(seconds: Self.heartbeatSeconds)
                guard !Task.isCancelled, let self else { return }
                self.emit(["op": "heartbeat", "t": Int64(self.host.serverNow)])
            }
        }
        lock.withLock { tasks.append(beat) }
    }

    func input(_ data: Data) {
        let now = host.serverNow
        let lines = lock.withLock { () -> [Data] in
            lastInput = now
            inputBuffer.append(data)
            var out: [Data] = []
            while let newline = inputBuffer.firstIndex(of: 0x0A) {
                out.append(Data(inputBuffer[inputBuffer.startIndex ..< newline]))
                inputBuffer = Data(inputBuffer[inputBuffer.index(after: newline)...])
            }
            return out
        }
        for line in lines where line.first == UInt8(ascii: "{") {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                object["op"] as? String == "roots"
            else { continue }
            var written = line
            written.append(0x0A)
            host.noteHelperRootsLine(written)
            func paths(_ key: String) -> [Data] {
                (object[key] as? [Any] ?? []).compactMap { item in
                    if let text = item as? String { return Data(text.utf8) }
                    if let encoded = (item as? [String: Any])?["b64"] as? String {
                        return Data(base64Encoded: encoded)
                    }
                    return nil
                }
            }
            let newShallow = paths("shallow")
            let newRecursive = paths("recursive")
            let skipped = nonDirectories(newShallow + newRecursive)
            lock.withLock {
                shallow = newShallow
                recursive = newRecursive
                excluded = paths("excluded")
                unwatchable = skipped
            }
            readWatchedDirectories()
            startWalk()
        }
    }

    /// The silent re-walk a new root set costs, when the host asks for one.
    private func startWalk() {
        let seconds = host.helperRootsWalkSeconds
        guard seconds > 0 else { return }
        let until = host.serverNow + seconds
        lock.withLock { walkingUntil = max(walkingUntil, until) }
        let clock = host.clock
        let end = Task { [weak self] in
            await clock.sleep(seconds: seconds)
            guard !Task.isCancelled, let self else { return }
            let now = self.host.serverNow
            let held = self.lock.withLock { () -> [Data]? in
                guard now >= self.walkingUntil else { return nil }
                defer { self.heldDuringWalk.removeAll() }
                return self.heldDuringWalk
            }
            for line in held ?? [] { self.channel.stream.emit(line) }
        }
        lock.withLock { tasks.append(end) }
    }

    func inputEOF() { finish(status: host.profile.wrapperEndStatus) }
    func clientClosed() { finish(status: 0, quietly: true) }
    func masterDied() { finish(status: 255, quietly: true) }

    /// The helper stops producing output and never starts again; the wrapper around it
    /// is untouched.
    func freeze() { lock.withLock { frozen = true } }

    /// One `error` or `overflow` line (`FakeRemoteHost.helpersReport`).
    func report(_ report: FakeRemoteHost.HelperReport) {
        switch report {
        case .error(let message): emit(["op": "error", "message": message])
        case .overflow(let reason): emit(["op": "overflow", "reason": reason])
        }
    }

    /// `kill -9` of the helper: the wrapper sees its child gone and ends the channel, with
    /// nothing on stderr (`SQ-089`).
    func kill() { finish(status: host.profile.wrapperEndStatus) }

    /// The wrapper gives up, as `start`'s watchdog does once the server's clock passes its
    /// limit. For a Mac that slept: the server's clock ran on, while the watchdog's own
    /// sleep, on the same driven clock as the agent's timers, waits for the wake.
    func wrapperGaveUp() { finish(status: host.profile.wrapperEndStatus) }

    private func finish(status: Int32, quietly: Bool = false) {
        let pending = lock.withLock { () -> [Task<Void, Never>]? in
            guard state != .exited else { return nil }
            state = .exited
            defer { tasks.removeAll() }
            return tasks
        }
        guard let pending else { return }
        for task in pending { task.cancel() }
        host.unregister(self)
        channel.setExit(ProcessExit(status: status, signal: nil))
        if !quietly { channel.stream.finishOutput() }
        exited()
    }

    // MARK: Events

    func treeChanged(_ changes: [FakeSFTPServer.Change]) {
        guard isReady else { return }
        for change in changes {
            let to = relative(change.path)
            if kqueue, kqueueReported(change, at: to) { continue }
            defer { if !kqueue { inotifyFollowUp(change, at: to) } }
            switch change.kind {
            case .create, .modify:
                guard let to, watched(to), let node = host.sftp.node(absolute: change.path)
                else { continue }
                emit(event(change.kind.rawValue, path: to, node: node))
            case .delete:
                guard let to else { continue }
                if watched(to) { emit(event("delete", path: to, node: nil)) }
                rootsGone(at: to, renamed: false)
            case .rename:
                let from = change.from.flatMap(relative)
                let fromWatched = from.map(watched) ?? false
                let toWatched = to.map(watched) ?? false
                let node = host.sftp.node(absolute: change.path)
                if fromWatched, toWatched, let from, let to {
                    var object = event("rename", path: to, node: node)
                    Self.put(from, as: "from", into: &object)
                    emit(object)
                } else if fromWatched, let from {
                    emit(event("delete", path: from, node: nil))
                } else if toWatched, let to {
                    emit(event("create", path: to, node: node))
                }
                if let from { rootsGone(at: from, renamed: true) }
            }
        }
    }

    // MARK: The inotify build (`SQ-091`)

    /// The inotify build names every entry whatever its directory's mode, and the agent
    /// learns about a new name by listing the directory, which fails while the account
    /// cannot read or search it. So a change in a watched directory the account cannot
    /// read in full leaves the directory owed a `rescan`, which the helper writes once the
    /// account can. The helper checks every 15 s; the model writes it at once, after the
    /// `modify` the directory's own mode change is reported as. As in the kqueue build, a
    /// directory the real helper could not watch at all is modelled as watched.
    private func inotifyFollowUp(_ change: FakeSFTPServer.Change, at path: Data?) {
        var touched: [Data] = []
        if let path { touched.append(path) }
        if change.kind == .rename, let from = change.from.flatMap(relative) { touched.append(from) }
        for entry in touched {
            let parent = Self.parent(of: entry)
            if hasWatch(parent), !readable(parent) {
                _ = lock.withLock { owed.insert(parent) }
            }
        }
        guard let path else { return }
        switch change.kind {
        case .modify where change.isDirectory && readable(path):
            if lock.withLock({ owed.remove(path) != nil }) { emitRescan(path) }
        case .delete:
            lock.withLock { owed = owed.filter { !Self.isAtOrUnder($0, path) } }
        default:
            break
        }
    }

    // MARK: The kqueue build (`SQ-091`)

    /// A kqueue vnode event says only that a directory changed, so the kqueue build reads
    /// the directory and compares the reading with its last complete one. Between two
    /// complete readings that reports what the inotify build reports, and is modelled by
    /// the inotify build's lines; the 60 s content sweep is not modelled, and what it
    /// would find is reported at once. A directory the account cannot read in full, by
    /// its own mode, is where the two builds differ: the kqueue build reports `rescan`
    /// for it whenever a change in it makes it try, and keeps its last complete reading,
    /// so that the first reading that works reports, against that one, whatever changed
    /// in between. Returns true when the change has been reported, or reports nothing.
    ///
    /// The real helper puts no watch on a directory it cannot open at all, one without
    /// read permission when its root set arrives, and tries it again every 15 s; the
    /// model watches it as one it could open and not read, and answers at once.
    private func kqueueReported(_ change: FakeSFTPServer.Change, at path: Data?) -> Bool {
        switch change.kind {
        case .modify:
            // A `chmod` of a watched directory raises an event on that directory, which
            // is read again. Its own new ctime is the content sweep's to report, after.
            if change.isDirectory, let path, hasWatch(path) { reread(path) }
            // A change to an entry of a directory the helper cannot read raises no event
            // on that directory, and the content sweep cannot reach the entry either.
            guard let path, blockedParent(of: path) != nil else { return false }
            return true
        case .create, .delete:
            if change.kind == .delete, let path { forgetReadings(under: path) }
            guard let path, let blocked = blockedParent(of: path) else { return false }
            emitRescan(blocked)
            return true
        case .rename:
            let from = change.from.flatMap(relative)
            if let from { forgetReadings(under: from) }
            let fromBlocked = from.flatMap { blockedParent(of: $0) }
            let toBlocked = path.flatMap { blockedParent(of: $0) }
            guard fromBlocked != nil || toBlocked != nil else { return false }
            if let fromBlocked { emitRescan(fromBlocked) }
            if let toBlocked { emitRescan(toBlocked) }
            // The side the helper can still read reports its half, as a rename whose
            // other side is not watched does.
            if fromBlocked == nil, let from, watched(from) {
                emit(event("delete", path: from, node: nil))
            } else if toBlocked == nil, let path, watched(path) {
                emit(event("create", path: path, node: host.sftp.node(absolute: change.path)))
            }
            if let from { rootsGone(at: from, renamed: true) }
            return true
        }
    }

    /// The watched directory `path` sits in, when the helper's last attempt to read it
    /// failed.
    private func blockedParent(of path: Data) -> Data? {
        let parent = Self.parent(of: path)
        let blocked = lock.withLock {
            lastReadings[parent] != nil || neverRead.contains(parent)
        }
        return blocked && hasWatch(parent) ? parent : nil
    }

    /// Whether the account can read a directory in full: list it, and `lstat` what is in
    /// it.
    private func readable(_ directory: Data) -> Bool {
        guard let node = host.sftp.node(absolute: absolute(directory)),
            node.type == .directory
        else { return false }
        return host.sftp.permits(node, [.read, .search])
    }

    private func reading(of directory: Data) -> [Data: UInt64] {
        host.sftp.children(absolute: absolute(directory)).mapValues(\.inode)
    }

    /// The walk of a new root set, which starts either build afresh: nothing is owed a
    /// `rescan`, every watched directory starts with no reading, and one the kqueue build
    /// cannot read has none to compare its first complete one with.
    private func readWatchedDirectories() {
        lock.withLock { owed = [] }
        guard kqueue else { return }
        let (shallow, recursive) = lock.withLock { (self.shallow, self.recursive) }
        var directories = Set(shallow)
        for root in recursive {
            for (path, node) in host.sftp.entries(absolute: absolute(root))
            where node.type == .directory {
                if path == rootBytes {
                    directories.insert(Data())
                } else if let relative = relative(path) {
                    directories.insert(relative)
                }
            }
        }
        let unread = Set(directories.filter { directory in
            host.sftp.node(absolute: absolute(directory))?.type == .directory
                && hasWatch(directory) && !readable(directory)
        })
        lock.withLock {
            lastReadings = [:]
            neverRead = unread
        }
    }

    /// An event on a watched directory: it is read again.
    private func reread(_ directory: Data) {
        let canRead = readable(directory)
        let current = reading(of: directory)
        enum Outcome { case nothing, rescan, compare([Data: UInt64]) }
        let outcome = lock.withLock { () -> Outcome in
            guard canRead else {
                if lastReadings[directory] == nil, !neverRead.contains(directory) {
                    // A `chmod` leaves the names where they were, so what the directory
                    // holds now is its last complete reading.
                    lastReadings[directory] = current
                }
                return .rescan
            }
            if let last = lastReadings.removeValue(forKey: directory) { return .compare(last) }
            if neverRead.remove(directory) != nil { return .rescan }
            return .nothing
        }
        switch outcome {
        case .nothing:
            break
        case .rescan:
            emitRescan(directory)
        case .compare(let last):
            compare(directory, last: last, now: current)
        }
    }

    /// Two complete readings of one directory, compared as `watch_kqueue.rs` compares
    /// them: a name whose inode went to another name in the same reading is a rename.
    private func compare(_ directory: Data, last: [Data: UInt64], now: [Data: UInt64]) {
        func path(_ name: Data) -> Data {
            guard !directory.isEmpty else { return name }
            var joined = directory
            joined.append(0x2F)
            joined.append(name)
            return joined
        }
        var removed = last.filter { now[$0.key] != $0.value }.map(\.key)
        var added = now.filter { last[$0.key] != $0.value }.map(\.key)
        removed.sort { $0.lexicographicallyPrecedes($1) }
        added.sort { $0.lexicographicallyPrecedes($1) }
        func node(_ name: Data) -> FakeSFTPServer.Node? {
            host.sftp.node(absolute: absolute(path(name)))
        }
        for name in removed {
            let inode = last[name] ?? 0
            let moved = inode == 0 ? nil : added.firstIndex { now[$0] == inode && $0 != name }
            if let moved {
                let to = added.remove(at: moved)
                var object = event("rename", path: path(to), node: node(to))
                Self.put(path(name), as: "from", into: &object)
                emit(object)
            } else {
                emit(event("delete", path: path(name), node: nil))
            }
        }
        for name in added {
            emit(event("create", path: path(name), node: node(name)))
        }
    }

    private func emitRescan(_ directory: Data) {
        var object: [String: Any] = ["op": "rescan"]
        Self.put(directory, as: "path", into: &object)
        emit(object)
    }

    /// A directory that went takes its watch, and with it what the helper knew of it.
    private func forgetReadings(under path: Data) {
        lock.withLock {
            lastReadings = lastReadings.filter { !Self.isAtOrUnder($0.key, path) }
            neverRead = neverRead.filter { !Self.isAtOrUnder($0, path) }
        }
    }

    /// `root_gone` for each root whose own watch sees it go (`IN_DELETE_SELF`,
    /// `IN_MOVE_SELF`) where nothing watches the directory it sat in
    /// (`helper/src/watch_inotify.rs`): every root at or under a deleted path, and a
    /// renamed root itself, since a directory below the renamed one did not move. Those
    /// watches are gone from then on, as the real helper's are, until a new root set.
    private func rootsGone(at path: Data, renamed: Bool) {
        let gone = lock.withLock { () -> [Data] in
            var seen = Set<Data>()
            return (shallow + recursive).filter { root in
                !unwatchable.contains(root) && seen.insert(root).inserted
                    && (renamed ? root == path : Self.isAtOrUnder(root, path))
            }
        }
        for root in gone.sorted(by: { $0.count > $1.count })
        where !root.isEmpty && !hasWatch(Self.parent(of: root)) {
            var object: [String: Any] = ["op": "root_gone"]
            Self.put(root, as: "path", into: &object)
            emit(object)
        }
        lock.withLock { unwatchable.formUnion(gone) }
    }

    /// Relative to the location root, or nil for a path outside it (and the root itself).
    private func relative(_ path: Data) -> Data? {
        var prefix = rootBytes
        prefix.append(0x2F)
        guard path.count > prefix.count, path.starts(with: prefix) else { return nil }
        return Data(path.dropFirst(prefix.count))
    }

    /// Whether an inotify watch on the root set sees this path: the directory it sits in
    /// has a watch. A root's own creation, deletion or rename is therefore seen only where
    /// the directory it sits in is watched; elsewhere its own watch reports it as
    /// `root_gone` (`rootsGone(at:renamed:)`).
    private func watched(_ path: Data) -> Bool {
        hasWatch(Self.parent(of: path))
    }

    /// Whether the helper holds a watch on this directory: a shallow root, or a
    /// directory a recursive root's walk reaches. An exclusion prunes the walk of the
    /// recursive root it sits in and nothing else (`RootSet::prunes` in
    /// `helper/src/paths.rs`): a shallow root inside one still sees its children, and the
    /// excluded directory's own entry is still seen from the directory it sits in. A root
    /// that was not a directory when the set was given, or that has gone since, has none.
    private func hasWatch(_ directory: Data) -> Bool {
        let (shallow, recursive, excluded, unwatchable) = lock.withLock {
            (self.shallow, self.recursive, self.excluded, self.unwatchable)
        }
        if shallow.contains(directory) && !unwatchable.contains(directory) { return true }
        return recursive.contains { root in
            !unwatchable.contains(root) && Self.isAtOrUnder(directory, root)
                && !excluded.contains {
                    Self.isStrictlyUnder($0, root) && Self.isAtOrUnder(directory, $0)
                }
        }
    }

    /// The directory a relative path sits in; the location root's children sit in `""`.
    private static func parent(of path: Data) -> Data {
        path.lastIndex(of: 0x2F).map { Data(path[path.startIndex ..< $0]) } ?? Data()
    }

    /// `path == root` or `path` under `root/`; everything is under the location root.
    private static func isAtOrUnder(_ path: Data, _ root: Data) -> Bool {
        if root.isEmpty || path == root { return true }
        var prefix = root
        prefix.append(0x2F)
        return path.starts(with: prefix)
    }

    private static func isStrictlyUnder(_ path: Data, _ root: Data) -> Bool {
        path != root && isAtOrUnder(path, root)
    }

    private func event(_ op: String, path: Data, node: FakeSFTPServer.Node?) -> [String: Any] {
        var object: [String: Any] = ["op": op]
        Self.put(path, as: "path", into: &object)
        if let node {
            object["type"] = node.type == .directory ? "d" : "f"
            object["size"] = node.type == .directory ? 4096 : node.contents.count
            object["mtime_ns"] = node.mtime * 1_000_000_000
            object["inode"] = node.inode
            object["mode"] = node.mode & 0o7777
            object["uid"] = node.uid
            object["gid"] = node.gid
        }
        return object
    }

    /// `path` when the bytes are UTF-8, `path_b64` when they are not.
    private static func put(_ path: Data, as key: String, into object: inout [String: Any]) {
        if let text = String(data: path, encoding: .utf8) {
            object[key] = text
        } else {
            object[key + "_b64"] = path.base64EncodedString()
        }
    }

    private func emit(_ object: [String: Any]) {
        guard !lock.withLock({ frozen }) else { return }
        if let op = object["op"] as? String, op != "heartbeat", op != "ready" {
            let path = object["path"] as? String ?? object["path_b64"] as? String ?? ""
            host.noteHelperEvent("\(op) \(path)")
        }
        guard var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return }
        line.append(0x0A)
        let now = host.serverNow
        let held = lock.withLock { () -> Bool in
            guard now < walkingUntil else { return false }
            if object["op"] as? String != "heartbeat" { heldDuringWalk.append(line) }
            return true
        }
        guard !held else { return }
        channel.stream.emit(line)
    }
}
