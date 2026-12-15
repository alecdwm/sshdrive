import Foundation

/// `posix_spawn` with the three things Foundation's `Process` cannot do and this module
/// needs: an `argv[0]` that differs from the executable path, a child in its own process
/// group, and raw file descriptors for the channel's `ByteStream`.
///
/// `argv[0]` matters because OpenSSH reuses it for any `ProxyJump` hop it builds itself
/// (docs/design/ssh.md); the process group matters because the login-shell snapshot
/// has to kill a shell whose rc file left background children behind, and killing our own
/// group would take the agent with it.
public struct SpawnedProcess: @unchecked Sendable {
    public let pid: pid_t
    /// Our end of the child's stdin. -1 when not requested.
    public let stdinFD: Int32
    /// Our end of the child's stdout. -1 when not requested.
    public let stdoutFD: Int32
    /// Our end of the child's stderr. -1 when not requested.
    public let stderrFD: Int32
    public let ownProcessGroup: Bool
    let child: TrackedChild

    /// The child's exit, or nil while it is still running. Never calls `waitpid`.
    public func poll() -> ProcessExit? { child.exit }

    /// Blocks until the child has exited. For a background thread.
    public func wait() -> ProcessExit { child.waitForExit() }
}

/// One child of `Spawn.run`, and the thread that reaps it.
///
/// Every child gets a thread blocked in `waitpid` on its pid from the moment it is
/// spawned, so it never lingers as a zombie whatever its owner does or forgets to do
/// with it. That thread is the only caller of `waitpid` for the pid: `poll` and `wait`
/// answer from the exit it stored, because a second `waitpid` gets `ECHILD` and the exit
/// status every classifier reads would come back as -1. Nothing here waits on pid -1,
/// which would take the children Foundation's `Process` reaps for itself.
final class TrackedChild: @unchecked Sendable {
    let pid: pid_t
    /// Guarded by `TrackedChild.condition`.
    private var storedExit: ProcessExit?

    private static let condition = NSCondition()
    /// The latest child spawned under each pid. An entry is replaced when a later spawn
    /// reuses the pid, which is also its whole lifetime: until then a late `Spawn.poll`
    /// still reads the real exit, and the table cannot outgrow the pid space.
    private static var byPID: [pid_t: TrackedChild] = [:]

    private init(pid: pid_t) { self.pid = pid }

    static func track(_ pid: pid_t) -> TrackedChild {
        let child = TrackedChild(pid: pid)
        condition.lock()
        byPID[pid] = child
        condition.unlock()
        let thread = Thread {
            var raw: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &raw, 0) } while result < 0 && errno == EINTR
            let exit = result == pid ? Spawn.decode(raw) : ProcessExit(status: -1, signal: nil)
            condition.lock()
            child.storedExit = exit
            condition.broadcast()
            condition.unlock()
        }
        thread.name = "org.shirls.sshdrive.reaper"
        thread.start()
        return child
    }

    static func lookup(_ pid: pid_t) -> TrackedChild? {
        condition.lock(); defer { condition.unlock() }
        return byPID[pid]
    }

    var exit: ProcessExit? {
        TrackedChild.condition.lock(); defer { TrackedChild.condition.unlock() }
        return storedExit
    }

    func waitForExit() -> ProcessExit {
        TrackedChild.condition.lock(); defer { TrackedChild.condition.unlock() }
        while true {
            if let storedExit { return storedExit }
            TrackedChild.condition.wait()
        }
    }
}

public struct ProcessExit: Sendable, Equatable {
    public var status: Int32
    public var signal: Int32?
    public var isClean: Bool { signal == nil && status == 0 }

    public init(status: Int32, signal: Int32? = nil) {
        self.status = status
        self.signal = signal
    }
}

public enum Spawn {

    public static func run(
        executable: String,
        argv: [String],
        environment: [String: String],
        wantsStdin: Bool = false,
        wantsStdout: Bool = false,
        wantsStderr: Bool = false,
        stdinFromDevNull: Bool = false,
        newProcessGroup: Bool = false,
        joinProcessGroup: pid_t? = nil,
        newSession: Bool = false
    ) throws -> SpawnedProcess {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        if wantsStdin, pipe(&inPipe) != 0 { throw ByteStreamError.posix(errno) }
        if wantsStdout, pipe(&outPipe) != 0 { throw ByteStreamError.posix(errno) }
        if wantsStderr, pipe(&errPipe) != 0 { throw ByteStreamError.posix(errno) }

        // Our ends must never raise SIGPIPE: writing a script to a mux client whose
        // socket has just gone is an ordinary, expected EPIPE, not a reason to kill the
        // agent.
        #if canImport(Darwin)
            for fd in [inPipe[1], outPipe[0], errPipe[0]] where fd >= 0 {
                _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            }
        #else
            // Linux has no per-descriptor equivalent, so the signal is ignored process
            // wide instead. Same effect at these call sites: the write returns EPIPE.
            _ = ignoreSIGPIPEOnce
        #endif

        #if canImport(Darwin)
            var actions: posix_spawn_file_actions_t?
        #else
            var actions = posix_spawn_file_actions_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if wantsStdin {
            posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
            posix_spawn_file_actions_addclose(&actions, inPipe[0])
            posix_spawn_file_actions_addclose(&actions, inPipe[1])
        } else if stdinFromDevNull {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        if wantsStdout {
            posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
            posix_spawn_file_actions_addclose(&actions, outPipe[0])
            posix_spawn_file_actions_addclose(&actions, outPipe[1])
        }
        if wantsStderr {
            posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
            posix_spawn_file_actions_addclose(&actions, errPipe[0])
            posix_spawn_file_actions_addclose(&actions, errPipe[1])
        }
        // The child holds these three and no other descriptor of ours. Anything else open
        // here when it is spawned would reach it: our ends of other channels' pipes, and
        // both ends of a pipe another thread is setting up for a child of its own. A pipe
        // end held by a second child keeps the pipe open for as long as that child runs,
        // and a channel's end of file, or the end of the input written to it, then waits
        // for a process that has nothing to do with it.
        #if canImport(Darwin)
            // `POSIX_SPAWN_CLOEXEC_DEFAULT`, among the flags below, closes in the child
            // every descriptor these actions do not name, the standard three included.
            // So a standard descriptor the child shares with this process is named as
            // well, and only while it is open: naming a closed one fails the spawn.
            let shared: [(fd: Int32, isSetUp: Bool)] = [
                (0, wantsStdin || stdinFromDevNull), (1, wantsStdout), (2, wantsStderr),
            ]
            for (fd, isSetUp) in shared where !isSetUp && fcntl(fd, F_GETFD) != -1 {
                posix_spawn_file_actions_addinherit_np(&actions, fd)
            }
        #else
            // Last, once the actions above have put the child's three in place.
            posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        #endif

        #if canImport(Darwin)
            var attributes: posix_spawnattr_t?
        #else
            var attributes = posix_spawnattr_t()
        #endif
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Every child starts with no signal blocked and every signal at its default
        // action, as a session sshd starts does. Without the two flags it inherits the
        // spawning thread's mask - a libdispatch worker blocks nearly every signal,
        // SIGTERM and SIGCHLD among them - and every signal this process ignores, which
        // in the agent includes SIGTERM, taken on a dispatch source instead (measured
        // on macOS 27.2, 2026-12-08). `ssh` neither unblocks a signal nor handles one
        // it starts out ignoring, so `terminate`'s TERM would reach no master and no
        // mux client, only the KILL after it; and a shell started with SIGCHLD blocked
        // may never reap a background child, which keeps the heartbeat wrapper's
        // `kill -0` answering for a zombie.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var flags = Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_SETSIGDEF)
        #if canImport(Darwin)
            // Only what the file actions name reaches the child (above).
            flags |= Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        // `joinProcessGroup` is the one test seam here: `ServerModel.FakeExecChannel`
        // puts every session of a `.sharedWith("tailscaled")` profile into one existing
        // group, as Tailscale SSH puts every session of every client in `tailscaled`'s
        // process group, and is the only way `kill -TERM -$$` versus `kill -TERM 0` can
        // be told apart by running them for real. Nothing in the product passes it;
        // `newProcessGroup` behaves exactly as before.
        if let joinProcessGroup {
            flags |= Int32(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attributes, joinProcessGroup)
        } else if newSession {
            // A session of its own is a group of its own, with no controlling terminal.
            // The group flag is never added to it: a session leader cannot change its
            // group, and the spawn would fail.
            flags |= spawnSetSID
        } else if newProcessGroup {
            flags |= Int32(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgv.append(nil)
        var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer {
            for pointer in cArgv where pointer != nil { free(pointer) }
            for pointer in cEnv where pointer != nil { free(pointer) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, &cArgv, &cEnv)
        // The child's ends belong to the child now.
        if inPipe[0] >= 0 { close(inPipe[0]) }
        if outPipe[1] >= 0 { close(outPipe[1]) }
        if errPipe[1] >= 0 { close(errPipe[1]) }
        guard result == 0 else {
            if inPipe[1] >= 0 { close(inPipe[1]) }
            if outPipe[0] >= 0 { close(outPipe[0]) }
            if errPipe[0] >= 0 { close(errPipe[0]) }
            throw SSHProcessError.spawnFailed(executable: executable, code: result)
        }
        return SpawnedProcess(
            pid: pid,
            stdinFD: inPipe[1],
            stdoutFD: outPipe[0],
            stderrFD: errPipe[0],
            ownProcessGroup: newProcessGroup,
            child: TrackedChild.track(pid)
        )
    }

    /// Blocks until the child has exited, for a background thread. A pid `run` spawned
    /// is answered by its reaper; any other pid is waited on directly.
    public static func wait(pid: pid_t) -> ProcessExit {
        if let child = TrackedChild.lookup(pid) { return child.waitForExit() }
        var raw: Int32 = 0
        while waitpid(pid, &raw, 0) < 0 {
            if errno != EINTR { return ProcessExit(status: -1, signal: nil) }
        }
        return decode(raw)
    }

    /// Nil while the child is still running. A pid `run` spawned is answered by its
    /// reaper; any other pid is reaped here with `WNOHANG`.
    public static func poll(pid: pid_t) -> ProcessExit? {
        if let child = TrackedChild.lookup(pid) { return child.exit }
        var raw: Int32 = 0
        let result = waitpid(pid, &raw, WNOHANG)
        if result == 0 { return nil }
        if result < 0 { return ProcessExit(status: -1, signal: nil) }
        return decode(raw)
    }

    static func decode(_ raw: Int32) -> ProcessExit {
        if (raw & 0o177) == 0 { return ProcessExit(status: (raw >> 8) & 0xFF, signal: nil) }
        return ProcessExit(status: -1, signal: raw & 0o177)
    }

    /// TERM, then KILL after `grace`, to the process group when the child has its own.
    ///
    /// A lone child that has already been reaped is not signalled: its reaper runs as soon
    /// as it exits, so its pid is free and may already name another process. A process
    /// group is signalled either way, because its leader's exit says nothing about the
    /// members it left behind.
    public static func terminate(_ process: SpawnedProcess, grace: TimeInterval = 2) {
        let target = process.ownProcessGroup ? -process.pid : process.pid
        guard process.ownProcessGroup || process.poll() == nil else { return }
        kill(target, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            guard process.ownProcessGroup || process.poll() == nil else { return }
            kill(target, SIGKILL)
        }
    }

    /// `capture`, awaited instead of waited on.
    ///
    /// `capture` blocks the calling thread on a `DispatchGroup` until the child exits or
    /// the deadline passes, so an `actor` calling it holds both itself and a cooperative
    /// pool thread for as long as the child runs, and every other caller of that actor
    /// queues behind. This does the same work on a Dispatch thread and suspends the
    /// caller, leaving the actor free and no cooperative thread parked.
    public static func captureAsync(
        executable: String,
        argv: [String],
        environment: [String: String],
        timeout: TimeInterval,
        newProcessGroup: Bool = false
    ) async throws -> (exit: ProcessExit, stdout: Data, stderr: Data) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    continuation.resume(
                        returning: try capture(
                            executable: executable, argv: argv, environment: environment,
                            timeout: timeout, newProcessGroup: newProcessGroup))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs to completion, capturing stdout and stderr, with a deadline on uptime.
    /// Every call in this module has one: nothing here may wait for a server for ever.
    ///
    /// Uptime rather than the clock that counts sleep, because the deadline bounds how
    /// long a local child runs, and a child runs only while the Mac is awake: `ssh -G`,
    /// `ssh -O`, `ssh-keygen` and `launchctl` caught by a sleep would otherwise be killed at
    /// the wake as timed out, having had a fraction of their time. No step of the wall
    /// clock moves it.
    public static func capture(
        executable: String,
        argv: [String],
        environment: [String: String],
        timeout: TimeInterval,
        newProcessGroup: Bool = false
    ) throws -> (exit: ProcessExit, stdout: Data, stderr: Data) {
        let process = try run(
            executable: executable, argv: argv, environment: environment,
            wantsStdout: true, wantsStderr: true,
            stdinFromDevNull: true, newProcessGroup: newProcessGroup
        )
        let captured = CapturedOutput()
        let group = DispatchGroup()
        for (fd, isOut) in [(process.stdoutFD, true), (process.stderrFD, false)] {
            group.enter()
            DispatchQueue.global().async {
                var chunk = [UInt8](repeating: 0, count: 32 * 1024)
                while true {
                    let n = chunk.withUnsafeMutableBytes { sshRead(fd, $0.baseAddress, $0.count) }
                    if n > 0 {
                        captured.append(chunk[0 ..< n], toStdout: isOut)
                        continue
                    }
                    if n < 0, errno == EINTR { continue }
                    break
                }
                close(fd)
                group.leave()
            }
        }
        let deadline = DispatchTime.now() + timeout
        let waiter = DispatchGroup()
        waiter.enter()
        DispatchQueue.global().async {
            captured.finish(process.wait())
            waiter.leave()
        }
        if waiter.wait(timeout: deadline) == .timedOut {
            terminate(process, grace: 1)
            _ = waiter.wait(timeout: .now() + 3)
            _ = group.wait(timeout: .now() + 3)
            let (o, e, _) = captured.snapshot()
            throw SSHProcessError.timedOut(command: argv.joined(separator: " "), stdout: o, stderr: e)
        }
        _ = group.wait(timeout: .now() + 5)
        let (o, e, exit) = captured.snapshot()
        return (exit ?? ProcessExit(status: -1, signal: nil), o, e)
    }
}

/// What `Spawn.capture`'s two readers and its waiter hand back, under one lock.
private final class CapturedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data(), stderr = Data()
    private var exit: ProcessExit?

    func append(_ bytes: ArraySlice<UInt8>, toStdout: Bool) {
        lock.withLock {
            if toStdout { stdout.append(contentsOf: bytes) } else { stderr.append(contentsOf: bytes) }
        }
    }

    func finish(_ result: ProcessExit) { lock.withLock { exit = result } }

    func snapshot() -> (stdout: Data, stderr: Data, exit: ProcessExit?) {
        lock.withLock { (stdout, stderr, exit) }
    }
}

#if canImport(Darwin)
    private let spawnSetSID = Int32(POSIX_SPAWN_SETSID)
#else
    /// glibc's `POSIX_SPAWN_SETSID`, which its `spawn.h` defines only under `_GNU_SOURCE`
    /// and Swift's Glibc module therefore does not see.
    private let spawnSetSID: Int32 = 0x80
#endif

#if !canImport(Darwin)
    /// `SIGPIPE` ignored once, in place of Darwin's per-descriptor `F_SETNOSIGPIPE`.
    private let ignoreSIGPIPEOnce: Bool = {
        signal(SIGPIPE, SIG_IGN)
        return true
    }()
#endif
