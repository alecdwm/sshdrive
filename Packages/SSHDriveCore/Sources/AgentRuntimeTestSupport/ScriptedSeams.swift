import AgentCore
import AgentRuntime
import Config
import Foundation
import SFTP
import SSHProcess
import Secrets
import XPCProtocols

// The rest of the agent's seams (docs/design/testing.md), in memory: a fake login item
// and launchd, scriptable power, network path, presence and screen lock, scripted peers,
// a recording reader table, a fake bundle and a fake transport launcher.

// MARK: The login item and launchd

/// Records `register`/`unregister` and answers a status a scenario set.
///
/// It reproduces on request a measured behaviour of `SMAppService` (macOS 26.4,
/// 2026-09-04): `register()` alone does **not** repair a registration whose bundle
/// was replaced, so with `bundleWasReplaced` set the status stays `enabled` while the
/// job is broken, and only `unregister()` clears it.
///
/// Given a clock it reproduces another as well, `unregister()` returning before launchd
/// has dropped the job (macOS 26.4, 2026-09-05, and 26.4.1, 2026-09-23): a `register()`
/// less than `AgentLifecycle.unregisterGraceSeconds` after an `unregister()` leaves the
/// job **constrained** - launchd holds it, `status` says `enabled`, and every spawn dies
/// on the previous bundle's launch constraint, so nothing answers the mach service. A
/// register after the grace produces a healthy job. `isConstrained` is what a scenario's
/// `reachable` closure reads.
public final class FakeLoginItem: LoginItemControlling, @unchecked Sendable {
    public enum Call: Equatable, Sendable { case register, unregister }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _status = "not registered"
    private var _bundleWasReplaced = false
    private var _registerError: Error?
    private var _unregisterError: Error?
    private let clock: (any AgentClock)?
    private var _unregisteredAt: Double?
    private var _constrained = false

    public init(status: String = "not registered", clock: (any AgentClock)? = nil) {
        self._status = status
        self.clock = clock
    }

    public var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }

    /// Whether the last `register()` landed inside the window `unregister()` left open.
    public var isConstrained: Bool {
        lock.lock(); defer { lock.unlock() }
        return _constrained
    }

    /// A registration whose bundle was deleted and replaced: the record names a bundle
    /// that is gone, every spawn fails, and `SMAppService` still says `enabled`.
    public func markBundleReplaced() {
        lock.lock(); _bundleWasReplaced = true; _status = "enabled"; lock.unlock()
    }

    /// Whether launchd's record still names the bundle that was replaced.
    public var isBroken: Bool { lock.lock(); defer { lock.unlock() }; return _bundleWasReplaced }

    public func failNextUnregister(with error: Error) {
        lock.lock(); _unregisterError = error; lock.unlock()
    }

    public func register() throws {
        lock.lock()
        _calls.append(.register)
        let error = _registerError
        _registerError = nil
        // `register()` is idempotent and not self-repairing: it returns success and leaves
        // the stale record exactly where it was.
        if !_bundleWasReplaced { _status = "enabled" }
        if error == nil, let clock, let unregisteredAt = _unregisteredAt {
            _constrained =
                clock.uptime() - unregisteredAt < AgentLifecycle.unregisterGraceSeconds
        }
        lock.unlock()
        if let error { throw error }
    }

    public func unregister() throws {
        lock.lock()
        _calls.append(.unregister)
        let error = _unregisterError
        _unregisterError = nil
        if error == nil {
            _bundleWasReplaced = false
            _constrained = false
            _unregisteredAt = clock?.uptime()
            // `unregister()` returns, and `status` reports `notRegistered`, *before*
            // launchd has dropped the job. That gap is `FakeLaunchd`'s.
            _status = "not registered"
        }
        lock.unlock()
        if let error { throw error }
    }

    public func status() -> String { lock.lock(); defer { lock.unlock() }; return _status }
}

/// `launchctl print`, as a countdown: the job is still loaded for the first
/// `probesBeforeGone` answers and gone after that.
///
/// That countdown is half of `unregister()` returning before launchd has dropped the
/// job (measured on macOS 26.4, 2026-09-05, and 26.4.1, 2026-09-23); `FakeLoginItem`'s
/// grace is the other half. A `register()` inside the window leaves the job carrying
/// the previous bundle's launch constraint and dying on a 10 s throttle for ever, so
/// what `theUnregisterRolePollsUntilTheJobIsGone` asserts is that the unregister role
/// kept asking until this said no and then waited the grace out.
public final class FakeLaunchd: LaunchdControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    public private(set) var probes = 0

    public init(probesBeforeGone: Int = 0) { self.remaining = probesBeforeGone }

    public func serviceIsLoaded(label: String) async -> Bool {
        lock.withLock {
            probes += 1
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }
}

// MARK: Power, the network path, presence and the screen lock

/// `IORegisterForSystemPower`, driven by hand. `willSleep()` and `didWake()` run the same
/// handlers the IOKit callback runs, and `await` them, so a scenario can assert on what
/// they did rather than on when.
public final class ScriptedPower: PowerObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var onWillSleep: (@Sendable () async -> Void)?
    private var onDidWake: (@Sendable () async -> Void)?
    public private(set) var willSleepCount = 0
    public private(set) var didWakeCount = 0

    public init() {}

    public func start(
        willSleep: @escaping @Sendable () async -> Void,
        didWake: @escaping @Sendable () async -> Void
    ) {
        lock.lock()
        onWillSleep = willSleep
        onDidWake = didWake
        lock.unlock()
    }

    public func sleepNow() async {
        let hook = lock.withLock {
            willSleepCount += 1
            return onWillSleep
        }
        await hook?()
    }

    public func wake() async {
        let hook = lock.withLock {
            didWakeCount += 1
            return onDidWake
        }
        await hook?()
    }

    public var report: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["willSleep": willSleepCount, "didWake": didWakeCount, "registered": true]
    }
}

/// `NWPathMonitor`, driven by hand.
public final class ScriptedNetwork: NetworkPathObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var onChange: (@Sendable (Bool) async -> Void)?
    public private(set) var available = true
    public private(set) var changes = 0

    public init() {}

    public func start(changed: @escaping @Sendable (Bool) async -> Void) {
        lock.lock(); onChange = changed; lock.unlock()
    }

    public func setAvailable(_ value: Bool) async {
        let (changed, hook) = lock.withLock { () -> (Bool, (@Sendable (Bool) async -> Void)?) in
            guard value != available else { return (false, nil) }
            available = value
            changes += 1
            return (true, onChange)
        }
        guard changed else { return }
        await hook?(value)
    }

    public var report: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["status": available ? "satisfied" : "unsatisfied", "changes": changes]
    }
}

/// The two presence readings, set by a scenario. The default is the honest one for a
/// machine nobody is at: idle for ever, screen locked.
public final class ScriptedPresence: PresenceReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var reading: PresenceReading

    public init(
        reading: PresenceReading = PresenceReading(
            secondsSinceLastInputEvent: 3600, screenLocked: true)
    ) {
        self.reading = reading
    }

    public func set(idleSeconds: TimeInterval, screenLocked: Bool) {
        lock.lock()
        reading = PresenceReading(
            secondsSinceLastInputEvent: idleSeconds, screenLocked: screenLocked)
        lock.unlock()
    }

    /// The reading that counts as "a human is demonstrably present"
    /// (docs/design/secrets.md).
    public func setPresent() { set(idleSeconds: 1, screenLocked: false) }

    public func read() -> PresenceReading {
        lock.lock(); defer { lock.unlock() }
        return reading
    }

    public var isOverridden: Bool { true }
}

/// `com.apple.screenIsUnlocked` / `com.apple.screenIsLocked`, driven by hand, because a
/// headless machine cannot lock or unlock a screen.
public final class ScriptedScreenLock: ScreenLockObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var onUnlocked: (@Sendable () async -> Void)?
    private var onLocked: (@Sendable () async -> Void)?
    public private(set) var unlocks = 0
    public private(set) var locks = 0

    public init() {}

    public func start(
        unlocked: @escaping @Sendable () async -> Void,
        locked: @escaping @Sendable () async -> Void
    ) {
        lock.lock()
        onUnlocked = unlocked
        onLocked = locked
        lock.unlock()
    }

    public func unlock() async {
        let hook = lock.withLock {
            unlocks += 1
            return onUnlocked
        }
        await hook?()
    }

    public func lockScreen() async {
        let hook = lock.withLock {
            locks += 1
            return onLocked
        }
        await hook?()
    }

    public var report: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["unlocks": unlocks, "locks": locks]
    }
}

// MARK: Peers

/// Which executable a pid is, from a table a scenario wrote.
public struct ScriptedPeers: PeerIdentifying {
    public var paths: [Int32: String]
    public init(paths: [Int32: String] = [:]) { self.paths = paths }
    public func executablePath(pid: Int32) -> String? { paths[pid] }
    public func isCLI(pid: Int32) -> Bool {
        guard let path = paths[pid] else { return false }
        return (path as NSString).lastPathComponent == "sshdrive"
    }
}

/// The extension readers an index restore has to ask to close before it truncates the
/// sidecars under them (docs/design/item-index.md). Records both calls; a scenario asserts
/// the *order* against the truncate.
public final class RecordingReaderPeers: IndexReaderPeering, @unchecked Sendable {
    public enum Call: Equatable, Sendable { case close, reopen }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _count: Int
    private var _onClose: (@Sendable () -> Void)?

    public init(peerCount: Int = 1) { self._count = peerCount }

    public var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }

    /// Runs on every `closeReaders`, once the call is recorded: the moment before a restore
    /// empties the index, which is where a scenario changes the files under it. Nil clears it.
    public func setOnClose(_ body: (@Sendable () -> Void)?) {
        lock.lock(); _onClose = body; lock.unlock()
    }

    public func closeReaders() async {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            _calls.append(.close)
            return _onClose
        }
        hook?()
    }

    public func reopenReaders() {
        lock.lock(); _calls.append(.reopen); lock.unlock()
    }

    public var peerCount: Int { lock.lock(); defer { lock.unlock() }; return _count }
}

// MARK: The bundle

/// A bundle described by a scenario: where it is, whether it is quarantined, what
/// PlugInKit says, and the inode of the executable, which the upgrade handover compares.
public final class FakeBundle: BundleInspecting, @unchecked Sendable {
    private let lock = NSLock()
    public var bundleURL: URL
    public var executableURL: URL
    public var helperResourcesURL: URL?
    private var quarantine: [String: String] = [:]
    private var plugIn: String?
    private var hiddenPlugIn: String?
    private var records: [String] = []
    private var unregistered: [String] = []
    /// How many times the LaunchServices record has been rebuilt, which is what bounds
    /// the launch to one forced registration.
    public private(set) var forcedRegistrations = 0
    /// How many times `lsregister -dump` has been read, which takes seconds on a real
    /// machine.
    public private(set) var recordDumps = 0
    /// An `lsregister` that will not run at all, for the launch that has to report
    /// rather than wait.
    public var forceSucceeds = true
    private var inodes: [String: UInt64] = [:]
    private var identifiers: [String: String] = [:]
    private var readable: Set<String> = []
    public var operatingSystemVersion: (major: Int, minor: Int, patch: Int)

    public init(
        bundleURL: URL = URL(fileURLWithPath: "/Applications/SSH Drive.app"),
        executableURL: URL = URL(
            fileURLWithPath: "/Applications/SSH Drive.app/Contents/MacOS/SSH Drive"),
        version: (major: Int, minor: Int, patch: Int) = (26, 4, 0)
    ) {
        self.bundleURL = bundleURL
        self.executableURL = executableURL
        self.operatingSystemVersion = version
    }

    public func setQuarantine(_ value: String?, atPath path: String) {
        lock.lock()
        if let value { quarantine[path] = value } else { quarantine.removeValue(forKey: path) }
        lock.unlock()
    }

    public func setPlugInRegistration(_ line: String?) {
        lock.lock(); plugIn = line; lock.unlock()
    }

    /// The record paths `lsregister -dump` lists for the app identifier, and the paths
    /// `lsregister -u` has been run on, in order.
    public var launchServicesRecords: [String] {
        get { lock.lock(); defer { lock.unlock() }; return records }
        set { lock.lock(); records = newValue; lock.unlock() }
    }

    public var unregisteredRecords: [String] {
        lock.lock(); defer { lock.unlock() }; return unregistered
    }

    /// Stages a record for a second copy of the app answering every registration of the
    /// installed one (measured on macOS 27.0, 2026-09-23): LaunchServices holds a record
    /// for another copy of the app, at `path`, alongside the installed bundle's own.
    /// While that record is there a forced registration registers nothing new and
    /// PlugInKit answers nothing about the extension; `line` is what `pluginkit` prints
    /// once the record is gone and the registration has been forced.
    public func setStaleLaunchServicesRecord(atPath path: String, revealing line: String) {
        lock.lock()
        plugIn = nil
        hiddenPlugIn = line
        records = [bundleURL.path, path]
        lock.unlock()
    }

    public func launchServicesRecordPaths(bundleID: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        recordDumps += 1
        return bundleID == SSHDriveIdentifiers.appBundleID ? records : []
    }

    public func unregisterLaunchServicesRecord(atPath path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        unregistered.append(path)
        guard let index = records.firstIndex(of: path) else { return false }
        records.remove(at: index)
        return true
    }

    public func forceLaunchServicesRegistration() -> Bool {
        lock.lock(); defer { lock.unlock() }
        forcedRegistrations += 1
        guard forceSucceeds else { return false }
        // A record for another path under the same identifier answers the registration,
        // so the force runs and reveals nothing until that record has been dropped.
        guard records.allSatisfy({ $0 == bundleURL.path }) else { return true }
        if let hidden = hiddenPlugIn {
            plugIn = hidden
            hiddenPlugIn = nil
        }
        return true
    }

    /// The two facts the upgrade handover reads (docs/design/packaging.md): the
    /// executable's inode and the bundle's `CFBundleIdentifier`. Setting them is how a
    /// scenario stages a half-copied bundle, a replaced one, and a `brew reinstall` of
    /// the same version.
    public func setInode(_ inode: UInt64?, atPath path: String) {
        lock.lock()
        if let inode { inodes[path] = inode } else { inodes.removeValue(forKey: path) }
        lock.unlock()
    }

    public func setBundleIdentifier(_ identifier: String?, atPath path: String) {
        lock.lock()
        if let identifier {
            identifiers[path] = identifier
        } else {
            identifiers.removeValue(forKey: path)
        }
        lock.unlock()
    }

    public func quarantineValue(atPath path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return quarantine[path]
    }

    public func plugInRegistration(bundleID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return plugIn
    }

    /// A path is readable once something has been staged at it; a half-copied bundle is
    /// one whose executable has a new inode and whose `Info.plist` is not there yet.
    public func setReadable(_ value: Bool, atPath path: String) {
        lock.lock()
        if value { readable.insert(path) } else { readable.remove(path) }
        lock.unlock()
    }

    public func isReadable(path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return readable.contains(path) || inodes[path] != nil
    }

    public func inode(ofPath path: String) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return inodes[path]
    }

    public func bundleIdentifier(atPath path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return identifiers[path]
    }
}

// MARK: The endpoint

/// Records the exit status instead of taking the process with it, which is what lets
/// `terminationShutsEveryMasterAndExitsZero` assert that SIGTERM exits **0** -
/// `KeepAlive`/`SuccessfulExit` reads any other status as a crash and restarts the
/// old bundle.
public final class RecordingEndpoint: AgentEndpoint, @unchecked Sendable {
    private let lock = NSLock()
    private var _statuses: [Int32] = []
    private var _onTerminate: (@Sendable (Int32) -> Void)?

    public init() {}

    public var statuses: [Int32] { lock.lock(); defer { lock.unlock() }; return _statuses }

    /// Run at the moment the exit is asked for, before the status is visible.
    ///
    /// `terminationShutsEveryMasterAndExitsZero` uses it to assert the **order**: the
    /// masters are already down when the agent exits, because an exit that came first
    /// would leave every location's `ssh -N` behind with a control socket the next start
    /// unlinks out from under it.
    public func onTerminate(_ hook: @escaping @Sendable (Int32) -> Void) {
        lock.lock(); _onTerminate = hook; lock.unlock()
    }

    public func terminate(status: Int32) {
        lock.lock()
        let hook = _onTerminate
        lock.unlock()
        hook?(status)
        lock.lock(); _statuses.append(status); lock.unlock()
    }
}

// MARK: The terminal

/// The tty `add`, `set` and `auth` relay their prompts and notes to, as a recorder.
///
/// `addWaitsBoundedForTheFirstDeployment` asserts the **order** of what `add`
/// printed: the upload sentence before the report, because the sentence describes
/// what is about to happen and the report describes what happened.
public final class RecordingRelay: TerminalRelaying, @unchecked Sendable {
    private let lock = NSLock()
    private var _notes: [String] = []
    private var _answers: [String]
    private var _onNote: (@Sendable (String) -> Void)?

    public init(answers: [String] = []) { self._answers = answers }

    public var notes: [String] { lock.lock(); defer { lock.unlock() }; return _notes }

    /// Whether one note came before another, by the first line that contains each.
    public func noteIndex(containing text: String) -> Int? {
        notes.firstIndex { $0.contains(text) }
    }

    /// Run as each note is relayed, so a scenario can read the clock at that moment.
    /// `addWaitsBoundedForTheFirstDeployment` is about *when* the upload sentence is
    /// said - before the wait, not after it - and after the fact everything looks
    /// the same.
    public func onNote(_ hook: @escaping @Sendable (String) -> Void) {
        lock.lock(); _onNote = hook; lock.unlock()
    }

    public func note(_ text: String) {
        lock.lock()
        _notes.append(text)
        let hook = _onNote
        lock.unlock()
        hook?(text)
    }

    public func prompt(kind: String, prompt text: String, detail: String, secret: Bool) -> String? {
        lock.lock(); defer { lock.unlock() }
        return _answers.isEmpty ? nil : _answers.removeFirst()
    }
}
