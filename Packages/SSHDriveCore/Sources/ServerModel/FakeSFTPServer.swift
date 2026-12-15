import Foundation
import SSHProcess

/// A real SFTP v3 **wire** server over a `ByteStream`, driven by a `ServerProfile`.
///
/// It speaks the protocol, not a mock of it (docs/design/testing.md): `SFTPClient` and
/// `RealSFTPTransport` run against it unmodified, because an SFTP channel
/// *is* a `ByteStream` - the same protocol a mux client's stdio satisfies - so every byte
/// of the client's codec, its pipelining, its deadlines and its extension handling are
/// exercised with no network and no server.
///
/// It is not `SFTP.FakeTransport`, which sits *above* the protocol and stays the fast
/// double for tests that do not care about the wire.
///
/// The rules it applies, each a measured row of `docs/quirks/servers.md`:
///
/// - The advertised extension list, in the profile's order: Go `pkg/sftp`'s three
///   (`ts-ssh`), OpenSSH `sftp-server`'s full list (`deb`), and `internal-sftp`'s, which
///   matches the external server's (`alp`).
/// - `limits@openssh.com` sizes the request, not the window (`deb`).
/// - Nine status codes and no errno: `ENOSPC`, `EEXIST`, `ENOTEMPTY` and `EXDEV` all
///   arrive as a bare `FAILURE` with the literal message "Failure".
/// - OpenSSH's `SSH2_FXP_SYMLINK` takes target first, then link path, the opposite of
///   the draft.
/// - `opendir` **follows a symlink** (`deb`).
/// - `readdir` carries attributes but no link target (`deb`).
/// - A write over a running executable is `ETXTBSY` on Linux, which on the wire is a bare
///   `FAILURE` (`deb`).
/// - `mkdir`'s attributes go through the server's umask (`deb`).
/// - A plain `rename` overwrites or refuses, by profile (`alp` refuses).
/// - A directory without read permission cannot be opened, and one without search
///   permission lists empty and refuses every path beneath it (OpenSSH
///   9.6p1 `sftp-server`).
public final class FakeSFTPServer: @unchecked Sendable {

    public struct Node: Sendable, Equatable {
        public var type: SFTPNodeType
        public var contents: Data
        /// Permission bits only; the format bits come from `type`.
        public var mode: UInt32
        public var mtime: Int64
        public var uid: UInt32
        public var gid: UInt32
        /// The raw target bytes of a symlink, exactly as the server would give them.
        public var target: Data?
        /// The inode change time, which `find -cmin` tests and SFTP v3 cannot carry. It
        /// moves with every content, mode or name change, and with a child's create,
        /// delete or rename for a directory.
        public var ctime: Int64
        /// What `find -printf %i` and the helper report. Zero for a node seeded before
        /// numbering mattered.
        public var inode: UInt64

        public init(
            type: SFTPNodeType, contents: Data = Data(), mode: UInt32? = nil,
            mtime: Int64 = 1_700_000_000, uid: UInt32 = 1000, gid: UInt32 = 1000,
            target: Data? = nil, ctime: Int64? = nil, inode: UInt64 = 0
        ) {
            self.type = type
            self.contents = contents
            self.mode = mode ?? (type == .directory ? 0o755 : (type == .symlink ? 0o777 : 0o644))
            self.mtime = mtime
            self.uid = uid
            self.gid = gid
            self.target = target
            self.ctime = ctime ?? mtime
            self.inode = inode
        }
    }

    /// One change to the tree, as an `inotify` watch on the server would see it. Paths
    /// are absolute server bytes.
    public struct Change: Sendable, Equatable {
        public enum Kind: String, Sendable { case create, modify, delete, rename }
        public var kind: Kind
        public var path: Data
        /// A rename's old path.
        public var from: Data?
        public var isDirectory: Bool

        public init(kind: Kind, path: Data, from: Data? = nil, isDirectory: Bool) {
            self.kind = kind
            self.path = path
            self.from = from
            self.isDirectory = isDirectory
        }
    }

    public enum SFTPNodeType: String, Sendable, Equatable {
        case file, directory, symlink, fifo, socket
    }

    public let profile: ServerProfile
    /// The canonical root the client's `RelativePath`s are joined to.
    public let root: String

    private let lock = NSLock()
    private var nodes: [Data: Node] = [:]
    private var handles: [Data: Data] = [:]
    private var directoryPages: [Data: [[Data]]] = [:]
    private var nextHandle = 1
    private var requestLog: [String] = []
    private var readdirRequestCount = 0

    /// Paths a write must fail on with `ETXTBSY` - a bare `FAILURE` on the wire. The
    /// temp-name-and-rename path is what gets past it.
    public var runningExecutables: Set<String> = []
    /// Paths the account may not read or traverse, so `PERMISSION_DENIED` is reachable
    /// without a real uid. A directory's mode is enforced as well.
    public var denied: Set<String> = []
    /// Zero means a full filesystem, which the wire reports as a bare `FAILURE` on write
    /// and only `statvfs` can explain.
    public var availableBlocks: UInt64 = 100_000
    public var readdirPageSize = 100
    /// Serve short reads, to exercise the client's "ask for the rest" path.
    public var shortReadFactor = 1.0
    /// The server's clock, in whole seconds. When set, every change a client makes over
    /// the wire is stamped with it - the node's mtime and ctime, and its parent
    /// directory's - as a real filesystem stamps them. Nil keeps every timestamp exactly
    /// as it was seeded.
    public var clock: (@Sendable () -> Int64)?
    /// OpenSSH's `realpath` is `realpath(3)`, which fails `NO_SUCH_FILE` for a path that
    /// does not exist. Off by default, where the path is echoed back unresolved.
    public var realpathRequiresExistence = false
    /// `realpath(3)` also resolves every link along the path, so a location root replaced
    /// by a link to a directory elsewhere resolves to that directory, which is what the
    /// agent's canonical-root check compares (docs/design/security.md). A relative path
    /// is read from the account's home directory. Off by default, with the path echoed.
    public var realpathResolvesLinks = false
    /// Called after every change to the tree, from the wire or from the mutation methods
    /// below, outside the server's lock.
    public var onChange: (@Sendable ([Change]) -> Void)?

    private var nextInode: UInt64 = 2
    private var pendingChanges: [Change] = []

    public init(profile: ServerProfile, root: String? = nil) {
        self.profile = profile
        self.root = root ?? profile.home
        nodes[Data(self.root.utf8)] = Node(type: .directory, mode: 0o755, inode: 1)
    }

    // MARK: - Seeding

    /// An absolute path from one relative to the root.
    public func absolute(_ path: String) -> Data {
        if path.isEmpty || path == "." { return Data(root.utf8) }
        if path.hasPrefix("/") { return Data(path.utf8) }
        return Data("\(root)/\(path)".utf8)
    }

    public func put(_ path: String, contents: Data = Data(), mode: UInt32 = 0o644,
                    mtime: Int64 = 1_700_000_000) {
        lock.withLock {
            nodes[absolute(path)] = Node(
                type: .file, contents: contents, mode: mode, mtime: mtime, inode: mintInode())
        }
    }

    public func putDirectory(_ path: String, mode: UInt32 = 0o755) {
        lock.withLock {
            nodes[absolute(path)] = Node(type: .directory, mode: mode, inode: mintInode())
        }
    }

    /// A symlink whose target is stored verbatim and never resolved on the server, exactly
    /// as path containment requires of the client's side too (docs/design/security.md).
    public func putSymlink(_ path: String, target: String) {
        lock.withLock {
            nodes[absolute(path)] = Node(type: .symlink, target: Data(target.utf8))
        }
    }

    /// A name that need not be valid UTF-8.
    public func putRawName(_ name: Data, in directory: String = "", contents: Data = Data()) {
        lock.withLock {
            var path = absolute(directory)
            path.append(0x2F)
            path.append(name)
            nodes[path] = Node(type: .file, contents: contents)
        }
    }

    /// A **directory** whose own name need not be valid UTF-8, and the names it holds.
    ///
    /// This is the shape tier 1 cannot reach at all - `set --` is a String pipeline,
    /// so such a root has no spelling that survives the trip to `find` - and tier 0's
    /// `readdir` must, in the same cycle. Nothing else in the model can build one,
    /// because `absolute(_:)` starts from a `String`.
    public func putRawDirectory(
        _ name: Data, in directory: String = "", containing children: [String] = [],
        mode: UInt32 = 0o755
    ) {
        lock.withLock {
            var path = absolute(directory)
            path.append(0x2F)
            path.append(name)
            nodes[path] = Node(type: .directory, mode: mode)
            for child in children {
                var childPath = path
                childPath.append(0x2F)
                childPath.append(Data(child.utf8))
                nodes[childPath] = Node(type: .file, contents: Data())
            }
        }
    }

    /// A FIFO or socket, which the enumerator drops: they get no row.
    public func putSpecial(_ path: String, type: SFTPNodeType) {
        lock.withLock { nodes[absolute(path)] = Node(type: type) }
    }

    public func remove(_ path: String) { lock.withLock { nodes[absolute(path)] = nil } }

    public func exists(_ path: String) -> Bool {
        lock.withLock { nodes[absolute(path)] != nil }
    }

    public func node(_ path: String) -> Node? { lock.withLock { nodes[absolute(path)] } }

    public func contents(of path: String) -> Data? {
        lock.withLock { nodes[absolute(path)]?.contents }
    }

    public func mode(of path: String) -> UInt32? { lock.withLock { nodes[absolute(path)]?.mode } }

    /// Every path that exists, as text, for the "nothing left behind" assertions.
    public var allPaths: [String] {
        lock.withLock { nodes.keys.map { String(decoding: $0, as: UTF8.self) }.sorted() }
    }

    /// Names directly under a directory, as text.
    public func names(in directory: String) -> [String] {
        lock.withLock {
            children(of: absolute(directory)).map { path in
                String(decoding: lastComponent(path), as: UTF8.self)
            }
        }
    }

    /// Every request the client has made, as `"opendir /home/alec/x"` lines. The order
    /// matters to the containment rule: a listing must `lstat` its own directory *before*
    /// it `opendir`s it.
    public var requests: [String] { lock.withLock { requestLog } }

    public func clearRequestLog() { lock.withLock { requestLog.removeAll() } }

    /// How many `SSH_FXP_READDIR`s have arrived, the ones answered `EOF` included.
    ///
    /// It is a counter rather than a `requestLog` line because a page carries no argument
    /// worth logging and a hundred of them would bury every other request in the log. The
    /// pipelining scenario is what reads it: a window deeper than the directory has pages
    /// over-issues by design, and what has to stay bounded is *how far* - at most one
    /// window short of a wasted round trip, never a wasted round trip per page.
    public var readdirRequests: Int { lock.withLock { readdirRequestCount } }

    // MARK: - The stream

    /// A `ByteStream` whose other end is this server. Hand it straight to `SFTPClient`.
    public func makeStream() -> FakeSFTPStream { FakeSFTPStream(server: self) }

    // MARK: - Serving

    /// Answers one framed packet, returning the bytes to send back.
    ///
    /// One `FakeSFTPServer` serves as many `FakeSFTPStream`s as a scenario makes - two
    /// locations on one host are two clients, and the metadata and bulk channels are two
    /// more - so this is reached on whichever thread each client's `write` was called
    /// from. The state those calls share is behind the lock `handle` takes, and it is
    /// taken **there** rather than here: the `.initialize` branch below reads only the
    /// immutable profile, and wrapping this method as well would take a non-recursive
    /// `NSLock` twice on one thread and wedge the channel.
    func answer(_ packet: SFTPWire.Packet) -> Data {
        guard let type = packet.packetType else { return Data() }
        if type == .initialize {
            // The extension list, in the profile's own order: `status` reads it and the
            // fingerprint is what identifies the server.
            var writer = SFTPWire.Writer(.version)
            writer.writeUInt32(3)
            for name in profile.extensions {
                writer.writeString(name)
                // OpenSSH sends a version string; `copy-data` and `home-directory` send
                // "1" like the rest.
                writer.writeString("1")
            }
            return writer.finish()
        }
        var reader = packet.reader()
        guard let id = try? reader.readUInt32() else { return Data() }
        let reply: Data
        do {
            reply = try handle(type: type, id: id, reader: &reader)
        } catch let status as SFTPWire.Status {
            reply = statusPacket(id: id, status)
        } catch {
            reply = statusPacket(id: id, .failure)
        }
        publishChanges()
        return reply
    }

    // MARK: - Change times and notifications

    /// Hands whatever the last call changed to `onChange`, outside the lock.
    private func publishChanges() {
        let (changes, observer) = lock.withLock { () -> ([Change], (@Sendable ([Change]) -> Void)?) in
            defer { pendingChanges.removeAll() }
            return (pendingChanges, onChange)
        }
        guard !changes.isEmpty, let observer else { return }
        observer(changes)
    }

    /// Records a change and stamps the times a filesystem would. Called with the lock
    /// held. Without a clock nothing is stamped, which is what every scenario written
    /// before the clock existed relies on.
    private func record(_ kind: Change.Kind, _ path: Data, from: Data? = nil) {
        let isDirectory = nodes[path]?.type == .directory
        if let last = pendingChanges.last, last.kind == .modify, kind == .modify,
            last.path == path
        {
            // A burst of writes to one handle is one change, as the helper's coalescing
            // would report it.
        } else {
            pendingChanges.append(
                Change(kind: kind, path: path, from: from, isDirectory: isDirectory))
        }
        guard let now = clock?() else { return }
        if kind != .delete, var node = nodes[path] {
            node.ctime = now
            if kind != .rename { node.mtime = now }
            nodes[path] = node
        }
        // A directory's own mtime and ctime move when a name in it is added or removed,
        // which is what lets a `-type d -cmin` sweep find a deletion at all.
        if kind != .modify {
            touchDirectory(parent(path), at: now)
            if let from { touchDirectory(parent(from), at: now) }
        }
    }

    private func touchDirectory(_ path: Data, at time: Int64) {
        guard var directory = nodes[path], directory.type == .directory else { return }
        directory.mtime = time
        directory.ctime = time
        nodes[path] = directory
    }

    /// A `setstat`: the ctime moves, and the mtime is whatever the client set.
    private func recordAttributeChange(_ path: Data) {
        pendingChanges.append(
            Change(kind: .modify, path: path, isDirectory: nodes[path]?.type == .directory))
        guard let now = clock?(), var node = nodes[path] else { return }
        node.ctime = now
        nodes[path] = node
    }

    /// `rename(2)`: whatever was at the destination goes, and the source's whole subtree
    /// moves under the new name. Called with the lock held.
    private func replace(_ destination: Data, withTreeAt source: Data) {
        if nodes[destination] != nil {
            for child in descendants(of: destination) { nodes[child] = nil }
            nodes[destination] = nil
        }
        moveTree(from: source, to: destination)
        record(.rename, destination, from: source)
    }

    private func mintInode() -> UInt64 {
        defer { nextInode += 1 }
        return nextInode
    }

    /// Every path strictly under `path`.
    private func descendants(of path: Data) -> [Data] {
        var prefix = path
        prefix.append(0x2F)
        return nodes.keys.filter { $0.count > prefix.count && $0.starts(with: prefix) }
    }

    /// Moves a node and everything under it, as `rename(2)` does.
    private func moveTree(from: Data, to: Data) {
        guard let node = nodes[from] else { return }
        let moved = descendants(of: from)
        nodes[from] = nil
        nodes[to] = node
        for path in moved {
            let child = nodes.removeValue(forKey: path)
            var target = to
            target.append(path.dropFirst(from.count))
            nodes[target] = child
        }
    }

    // MARK: - Mutations, as something on the server makes them

    /// Writes a file at `time`: a create when nothing is there, a modify otherwise. The
    /// parent must exist. Returns false when it does not.
    @discardableResult
    public func writeFile(
        _ path: String, contents: Data, mode: UInt32? = nil, at time: Int64
    ) -> Bool {
        let done = lock.withLock { () -> Bool in
            let key = absolute(path)
            guard nodes[parent(key)]?.type == .directory else { return false }
            if var node = nodes[key], node.type == .file {
                node.contents = contents
                if let mode { node.mode = mode }
                node.mtime = time
                node.ctime = time
                nodes[key] = node
                pendingChanges.append(Change(kind: .modify, path: key, isDirectory: false))
            } else {
                nodes[key] = Node(
                    type: .file, contents: contents, mode: mode, mtime: time, ctime: time,
                    inode: mintInode())
                touchDirectory(parent(key), at: time)
                pendingChanges.append(Change(kind: .create, path: key, isDirectory: false))
            }
            return true
        }
        publishChanges()
        return done
    }

    /// `mkdir`, with the parent's times moved. False when the parent is missing or the
    /// name is taken.
    @discardableResult
    public func makeDirectory(_ path: String, mode: UInt32 = 0o755, at time: Int64) -> Bool {
        let done = lock.withLock { () -> Bool in
            let key = absolute(path)
            guard nodes[key] == nil, nodes[parent(key)]?.type == .directory else { return false }
            nodes[key] = Node(type: .directory, mode: mode, mtime: time, ctime: time, inode: mintInode())
            touchDirectory(parent(key), at: time)
            pendingChanges.append(Change(kind: .create, path: key, isDirectory: true))
            return true
        }
        publishChanges()
        return done
    }

    /// `chown`: the ctime moves and the mtime does not.
    @discardableResult
    public func changeOwner(_ path: String, uid: UInt32, gid: UInt32, at time: Int64) -> Bool {
        let done = lock.withLock { () -> Bool in
            let key = absolute(path)
            guard var node = nodes[key] else { return false }
            node.uid = uid
            node.gid = gid
            node.ctime = time
            nodes[key] = node
            pendingChanges.append(Change(kind: .modify, path: key, isDirectory: node.type == .directory))
            return true
        }
        publishChanges()
        return done
    }

    /// `chmod`: the ctime moves and the mtime does not.
    @discardableResult
    public func changeMode(_ path: String, to mode: UInt32, at time: Int64) -> Bool {
        let done = lock.withLock { () -> Bool in
            let key = absolute(path)
            guard var node = nodes[key] else { return false }
            node.mode = mode
            node.ctime = time
            nodes[key] = node
            pendingChanges.append(Change(kind: .modify, path: key, isDirectory: node.type == .directory))
            return true
        }
        publishChanges()
        return done
    }

    /// `rm -rf`: the node, everything under it, and the parent's times.
    @discardableResult
    public func removeTree(_ path: String, at time: Int64) -> Bool {
        let done = lock.withLock { () -> Bool in
            let key = absolute(path)
            guard let node = nodes[key] else { return false }
            for child in descendants(of: key) { nodes[child] = nil }
            nodes[key] = nil
            touchDirectory(parent(key), at: time)
            pendingChanges.append(Change(kind: .delete, path: key, isDirectory: node.type == .directory))
            return true
        }
        publishChanges()
        return done
    }

    /// `mv`, over whatever was at the destination.
    @discardableResult
    public func moveNode(_ from: String, to: String, at time: Int64) -> Bool {
        let done = lock.withLock { () -> Bool in
            let source = absolute(from)
            let destination = absolute(to)
            guard var node = nodes[source], nodes[parent(destination)]?.type == .directory
            else { return false }
            if nodes[destination] != nil {
                for child in descendants(of: destination) { nodes[child] = nil }
                nodes[destination] = nil
            }
            moveTree(from: source, to: destination)
            node.ctime = time
            nodes[destination] = node
            touchDirectory(parent(source), at: time)
            touchDirectory(parent(destination), at: time)
            pendingChanges.append(
                Change(kind: .rename, path: destination, from: source,
                       isDirectory: node.type == .directory))
            return true
        }
        publishChanges()
        return done
    }

    /// Takes a subtree out of the tree and hands it back, for a root that is missing for
    /// a while (an autofs mount, a locked dataset). No change is reported: nothing on the
    /// server was deleted, the path simply stopped resolving.
    public func detachTree(_ path: String) -> [Data: Node] {
        lock.withLock {
            let key = absolute(path)
            var taken: [Data: Node] = [:]
            for child in descendants(of: key) { taken[child] = nodes.removeValue(forKey: child) }
            if let node = nodes.removeValue(forKey: key) { taken[key] = node }
            return taken
        }
    }

    /// Puts back what `detachTree` took.
    public func attachTree(_ taken: [Data: Node]) {
        lock.withLock { for (path, node) in taken { nodes[path] = node } }
    }

    /// Every node at or under `path`, absolute paths, in no particular order.
    public func entries(under path: String) -> [(path: Data, node: Node)] {
        lock.withLock {
            let key = absolute(path)
            var out: [(path: Data, node: Node)] = []
            if let node = nodes[key] { out.append((key, node)) }
            for child in descendants(of: key) {
                if let node = nodes[child] { out.append((child, node)) }
            }
            return out
        }
    }

    /// The node at an absolute path given as bytes.
    public func node(absolute path: Data) -> Node? { lock.withLock { nodes[path] } }

    /// Every node at or under an absolute path given as bytes, in no particular order.
    public func entries(absolute path: Data) -> [(path: Data, node: Node)] {
        lock.withLock {
            var out: [(path: Data, node: Node)] = []
            if let node = nodes[path] { out.append((path, node)) }
            for child in descendants(of: path) {
                if let node = nodes[child] { out.append((child, node)) }
            }
            return out
        }
    }

    /// The nodes directly under a directory given as absolute bytes, by name.
    public func children(absolute path: Data) -> [Data: Node] {
        lock.withLock {
            var out: [Data: Node] = [:]
            for child in children(of: path) {
                if let node = nodes[child] { out[lastComponent(child)] = node }
            }
            return out
        }
    }

    private func statusPacket(id: UInt32, _ status: SFTPWire.Status) -> Data {
        var writer = SFTPWire.Writer(.status, requestID: id)
        writer.writeUInt32(status.rawValue)
        // The literal message OpenSSH sends. "Failure" for everything from ENOSPC to
        // EXDEV: SFTP v3 carries nine status codes and no errno.
        writer.writeString(status.message)
        writer.writeString("")
        return writer.finish()
    }

    private func log(_ line: String) { requestLog.append(line) }

    private func text(_ path: Data) -> String { String(decoding: path, as: UTF8.self) }

    private func lastComponent(_ path: Data) -> Data {
        guard let slash = path.lastIndex(of: 0x2F) else { return path }
        return Data(path[path.index(after: slash)...])
    }

    private func parent(_ path: Data) -> Data {
        guard let slash = path.lastIndex(of: 0x2F) else { return path }
        return Data(path[path.startIndex ..< slash])
    }

    /// Case folding, where the profile says the server has it.
    private func lookup(_ path: Data) -> Node? {
        if let node = nodes[path] { return node }
        guard profile.caseInsensitive else { return nil }
        let wanted = text(path).lowercased()
        for (key, node) in nodes where text(key).lowercased() == wanted { return node }
        return nil
    }

    private func key(_ path: Data) -> Data {
        if nodes[path] != nil { return path }
        guard profile.caseInsensitive else { return path }
        let wanted = text(path).lowercased()
        for key in nodes.keys where text(key).lowercased() == wanted { return key }
        return path
    }

    private func children(of path: Data) -> [Data] {
        var prefix = path
        prefix.append(0x2F)
        // Decorated with the text form before sorting rather than converting inside the
        // comparator: a directory of ten thousand entries is 130,000 comparisons, and a
        // `String(decoding:)` in each of them would put most of a large listing's time on
        // the model server rather than on the code under test.
        return nodes.keys.filter { candidate in
            guard candidate.count > prefix.count, candidate.starts(with: prefix) else { return false }
            return !candidate.dropFirst(prefix.count).contains(0x2F)
        }
        .map { (text($0), $0) }
        .sorted { $0.0 < $1.0 }
        .map(\.1)
    }

    // MARK: - The account

    /// What the account may do to a node, as `access(2)` answers it.
    public struct Access: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let read = Access(rawValue: 4)
        public static let write = Access(rawValue: 2)
        public static let search = Access(rawValue: 1)
    }

    private var _accountUID: UInt32 = 1000
    private var _accountGroups: Set<UInt32> = [1000]

    /// The account's uid, and every group it is in. A node's owner and group decide which
    /// of its three classes of mode bits count for the account: the owner's where the
    /// account owns it, the group's where the account is in its group, everyone else's
    /// otherwise. A node is made with uid and gid 1000, the account's unless a scenario
    /// says otherwise, so the owner's bits count.
    public var accountUID: UInt32 {
        get { lock.withLock { _accountUID } }
        set { lock.withLock { _accountUID = newValue } }
    }

    public var accountGroups: Set<UInt32> {
        get { lock.withLock { _accountGroups } }
        set { lock.withLock { _accountGroups = newValue } }
    }

    /// Whether the account may do all of `access` to `node`.
    public func permits(_ node: Node, _ access: Access) -> Bool {
        lock.withLock { allows(node, access) }
    }

    /// Whether the account can search every directory above an absolute path, which is
    /// what a `stat` of the path needs.
    public func reachable(_ path: String) -> Bool {
        lock.withLock { searchable(Data(path.utf8)) }
    }

    /// `permits`, under the lock.
    private func allows(_ node: Node, _ access: Access) -> Bool {
        let shift: UInt32 =
            node.uid == _accountUID ? 6 : (_accountGroups.contains(node.gid) ? 3 : 0)
        let bits = access.rawValue << shift
        return node.mode & bits == bits
    }

    /// OpenSSH's `sftp-server` makes the system calls a shell would, so a directory's
    /// mode, read for the account (`allows`), decides what the account can do in it.
    /// Without search permission on a directory, every path beneath it fails
    /// `PERMISSION_DENIED`; the directory's own `lstat` still works.
    private func searchable(_ path: Data) -> Bool {
        var current = parent(path)
        while !current.isEmpty {
            if let node = lookup(current), node.type == .directory, !allows(node, .search) {
                return false
            }
            let next = parent(current)
            if next == current { break }
            current = next
        }
        return true
    }

    private func requireSearch(_ path: Data) throws {
        guard searchable(path) else { throw SFTPWire.Status.permissionDenied }
    }

    private func formatBits(_ node: Node) -> UInt32 {
        switch node.type {
        case .directory: return SFTPWire.ModeBits.directory
        case .symlink: return SFTPWire.ModeBits.symlink
        case .file: return SFTPWire.ModeBits.regular
        case .fifo: return 0x1000
        case .socket: return 0xC000
        }
    }

    private func writeAttributes(_ node: Node, into writer: inout SFTPWire.Writer) {
        writer.writeUInt32(
            SFTPWire.AttributeFlags.size | SFTPWire.AttributeFlags.uidgid
                | SFTPWire.AttributeFlags.permissions
                | SFTPWire.AttributeFlags.accessModifiedTime)
        writer.writeUInt64(UInt64(node.contents.count))
        writer.writeUInt32(node.uid)
        writer.writeUInt32(node.gid)
        writer.writeUInt32(formatBits(node) | (node.mode & 0o7777))
        writer.writeUInt32(UInt32(truncatingIfNeeded: node.mtime))
        writer.writeUInt32(UInt32(truncatingIfNeeded: node.mtime))
    }

    /// `opendir` follows a symlink. A directory swapped on the server for a link to `/etc`
    /// is read straight through, which is why every listing has to re-`lstat` its own
    /// directory before `readdir` (docs/design/security.md).
    private func resolvingForOpendir(_ path: Data) -> Data {
        var current = path
        var hops = 0
        while let node = lookup(current), node.type == .symlink, let target = node.target, hops < 8 {
            current = target.first == 0x2F ? target : {
                var joined = parent(current)
                joined.append(0x2F)
                joined.append(target)
                return joined
            }()
            hops += 1
        }
        return current
    }

    /// `realpath(3)`: each component in turn, a link replaced by its target where it is
    /// met, `.` and `..` taken after that, and a relative path read from the home
    /// directory. Nil past 40 links, which `realpath(3)` fails with `ELOOP`.
    private func resolvingEveryLink(_ path: Data) -> Data? {
        let slash: UInt8 = 0x2F
        func components(_ bytes: Data) -> [Data] {
            bytes.split(separator: slash, omittingEmptySubsequences: true).map { Data($0) }
        }
        func joined(_ parts: [Data]) -> Data {
            var out = Data()
            for part in parts {
                out.append(slash)
                out.append(part)
            }
            return out.isEmpty ? Data([slash]) : out
        }
        var remaining = components(path)
        var resolved = path.first == slash ? [] : components(Data(profile.home.utf8))
        var links = 0
        while !remaining.isEmpty {
            let component = remaining.removeFirst()
            if component == Data(".".utf8) { continue }
            if component == Data("..".utf8) {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            resolved.append(component)
            guard let node = lookup(joined(resolved)), node.type == .symlink,
                let target = node.target
            else { continue }
            links += 1
            if links > 40 { return nil }
            resolved.removeLast()
            if target.first == slash { resolved = [] }
            remaining = components(target) + remaining
        }
        return joined(resolved)
    }

    private func handle(
        type: SFTPWire.PacketType, id: UInt32, reader: inout SFTPWire.Reader
    ) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        switch type {
        case .realpath:
            let asked = try reader.readString()
            log("realpath \(text(asked))")
            var path = asked
            if realpathResolvesLinks {
                // `ELOOP` arrives as a bare FAILURE, like every errno SFTP v3 has no
                // status for.
                guard let resolved = resolvingEveryLink(asked) else {
                    throw SFTPWire.Status.failure
                }
                path = resolved
            }
            if realpathRequiresExistence, lookup(path) == nil {
                throw SFTPWire.Status.noSuchFile
            }
            var writer = SFTPWire.Writer(.name, requestID: id)
            writer.writeUInt32(1)
            writer.writeString(path)
            writer.writeString(path)
            writer.writeUInt32(0)
            return writer.finish()

        case .lstat, .stat:
            let path = try reader.readString()
            log("\(type == .lstat ? "lstat" : "stat") \(text(path))")
            try requireSearch(path)
            // lstat never follows; stat does, which is the only difference the client
            // ever relies on.
            let target = type == .stat ? resolvingForOpendir(path) : path
            try requireSearch(target)
            guard let node = lookup(target) else { throw SFTPWire.Status.noSuchFile }
            var writer = SFTPWire.Writer(.attrs, requestID: id)
            writeAttributes(node, into: &writer)
            return writer.finish()

        case .fstat:
            let handle = try reader.readString()
            guard let path = handles[handle], let node = lookup(path) else {
                throw SFTPWire.Status.failure
            }
            var writer = SFTPWire.Writer(.attrs, requestID: id)
            writeAttributes(node, into: &writer)
            return writer.finish()

        case .setstat, .fsetstat:
            let target: Data
            if type == .setstat {
                target = try reader.readString()
            } else {
                let handle = try reader.readString()
                guard let path = handles[handle] else { throw SFTPWire.Status.failure }
                target = path
            }
            let attributes = try reader.readAttributes()
            log("setstat \(text(target))")
            if type == .setstat { try requireSearch(target) }
            let resolved = key(target)
            guard var node = nodes[resolved] else { throw SFTPWire.Status.noSuchFile }
            // A `setstat` is *not* filtered by the umask; that is `mkdir`'s rule
            // alone, and is exactly why the deployment asserts 0700 afterwards.
            if let permissions = attributes.permissions { node.mode = permissions & 0o7777 }
            if let mtime = attributes.mtime { node.mtime = Int64(mtime) }
            if let size = attributes.size {
                let wanted = Int(size)
                if node.contents.count > wanted {
                    node.contents = node.contents.prefix(wanted)
                } else if node.contents.count < wanted {
                    node.contents.append(Data(repeating: 0, count: wanted - node.contents.count))
                }
            }
            nodes[resolved] = node
            recordAttributeChange(resolved)
            return statusPacket(id: id, .ok)

        case .open:
            let path = try reader.readString()
            let flags = try reader.readUInt32()
            let attributes = try reader.readAttributes()
            log("open \(text(path))")
            if denied.contains(text(path)) { throw SFTPWire.Status.permissionDenied }
            try requireSearch(path)
            let wants = flags & (SFTPWire.OpenFlags.write | SFTPWire.OpenFlags.truncate)
            // Writing over a *running* executable is ETXTBSY, and ETXTBSY has no code
            // of its own on the wire - it is a bare FAILURE, like every errno SFTP v3
            // has no status code for.
            if wants != 0, runningExecutables.contains(text(path)) {
                throw SFTPWire.Status.failure
            }
            let resolved = key(path)
            if nodes[resolved] == nil {
                guard flags & SFTPWire.OpenFlags.create != 0 else {
                    throw SFTPWire.Status.noSuchFile
                }
                guard nodes[parent(resolved)]?.type == .directory else {
                    throw SFTPWire.Status.noSuchFile
                }
                // A **create**'s attributes go through the server's umask too, exactly as
                // `mkdir`'s do, which is why an upload sets the mode back with a `setstat`
                // after the rename rather than trusting the `open` (docs/design/writes.md).
                // Confidence: the umask itself is measured (`deb`, 2026-09-05, on `mkdir`);
                // that `open(O_CREAT)` takes the same filter is POSIX and is what the write
                // protocol already assumes ("the server's umask still applies"), not a
                // separate measurement.
                nodes[resolved] = Node(
                    type: .file,
                    mode: ((attributes.permissions ?? 0o644) & ~profile.umask) & 0o7777,
                    inode: mintInode())
                record(.create, resolved)
            } else if flags & SFTPWire.OpenFlags.exclusive != 0,
                      flags & SFTPWire.OpenFlags.create != 0 {
                // EEXIST, which is also a bare FAILURE.
                throw SFTPWire.Status.failure
            } else if flags & SFTPWire.OpenFlags.truncate != 0 {
                nodes[resolved]?.contents = Data()
                record(.modify, resolved)
            }
            let handle = makeHandle()
            handles[handle] = resolved
            var writer = SFTPWire.Writer(.handle, requestID: id)
            writer.writeString(handle)
            return writer.finish()

        case .opendir:
            let path = try reader.readString()
            log("opendir \(text(path))")
            if denied.contains(text(path)) { throw SFTPWire.Status.permissionDenied }
            try requireSearch(path)
            // `opendir` following a symlink is this one line: the link is resolved,
            // not refused.
            let resolved = resolvingForOpendir(path)
            try requireSearch(resolved)
            guard let directory = lookup(resolved), directory.type == .directory else {
                throw SFTPWire.Status.noSuchFile
            }
            // `opendir(3)` needs read permission. Search permission it does not need, but
            // the server `lstat`s every name `readdir(3)` gives it and leaves out each one
            // that fails, `.` and `..` with them, so a directory the account cannot search
            // lists as one with nothing in it.
            guard allows(directory, .read) else { throw SFTPWire.Status.permissionDenied }
            let handle = makeHandle()
            handles[handle] = key(resolved)
            let all = allows(directory, .search) ? children(of: key(resolved)) : []
            var pages: [[Data]] = []
            var index = 0
            while index < all.count {
                pages.append(Array(all[index ..< min(index + readdirPageSize, all.count)]))
                index += readdirPageSize
            }
            directoryPages[handle] = pages
            var writer = SFTPWire.Writer(.handle, requestID: id)
            writer.writeString(handle)
            return writer.finish()

        case .readdir:
            let handle = try reader.readString()
            readdirRequestCount += 1
            guard var pages = directoryPages[handle], !pages.isEmpty else {
                return statusPacket(id: id, .endOfFile)
            }
            let page = pages.removeFirst()
            directoryPages[handle] = pages
            // The count is what is **written**, not the size of the page.
            //
            // The pages are cut at `opendir`, and a name can go between then and the
            // `readdir` that reports it - our own stale-temp sweep removes
            // `.sshdrive-upload-*` while a listing of the same directory is in flight,
            // which is exactly how this was found. Skipping the entry while still
            // announcing the page's size produced a `SSH_FXP_NAME` whose header promised
            // more entries than its body held; the client read past the end of the packet
            // into the next one, and the channel died `badMessage` a millisecond after it
            // came up. A real server cannot emit that packet, and neither may this one.
            let entries = page.compactMap { path -> (Data, Node)? in
                guard let node = nodes[path] else { return nil }
                return (path, node)
            }
            var writer = SFTPWire.Writer(.name, requestID: id)
            writer.writeUInt32(UInt32(entries.count))
            for (path, node) in entries {
                writer.writeString(lastComponent(path))
                let kind: String
                switch node.type {
                case .directory: kind = "d"
                case .symlink: kind = "l"
                case .fifo: kind = "p"
                case .socket: kind = "s"
                case .file: kind = "-"
                }
                // Attributes, but **no link target**. Every symlink a listing reports
                // therefore costs a `readlink` before its row can be built.
                writer.writeString(Data("\(kind)rw-r--r-- 1 alec alec".utf8))
                writeAttributes(node, into: &writer)
            }
            return writer.finish()

        case .close:
            let handle = try reader.readString()
            handles[handle] = nil
            directoryPages[handle] = nil
            return statusPacket(id: id, .ok)

        case .read:
            let handle = try reader.readString()
            let offset = try reader.readUInt64()
            let length = Int(try reader.readUInt32())
            guard let path = handles[handle], let node = nodes[path] else {
                throw SFTPWire.Status.failure
            }
            guard offset < UInt64(node.contents.count) else {
                return statusPacket(id: id, .endOfFile)
            }
            let start = Int(offset)
            let want = max(1, Int(Double(length) * shortReadFactor))
            let end = min(node.contents.count, start + want)
            var writer = SFTPWire.Writer(.data, requestID: id)
            writer.writeString(node.contents.subdata(in: start ..< end))
            return writer.finish()

        case .write:
            let handle = try reader.readString()
            let offset = Int(try reader.readUInt64())
            let payload = try reader.readString()
            guard let path = handles[handle], var node = nodes[path] else {
                throw SFTPWire.Status.failure
            }
            // ENOSPC. A bare FAILURE, so only a second question - `statvfs` - can say
            // that the disk is what is wrong.
            guard availableBlocks > 0 else { throw SFTPWire.Status.failure }
            if node.contents.count < offset + payload.count {
                node.contents.append(
                    Data(repeating: 0, count: offset + payload.count - node.contents.count))
            }
            node.contents.replaceSubrange(offset ..< (offset + payload.count), with: payload)
            nodes[path] = node
            record(.modify, path)
            return statusPacket(id: id, .ok)

        case .mkdir:
            let path = try reader.readString()
            let attributes = try reader.readAttributes()
            log("mkdir \(text(path))")
            try requireSearch(path)
            guard nodes[key(path)] == nil else { throw SFTPWire.Status.failure }
            guard nodes[parent(path)]?.type == .directory else { throw SFTPWire.Status.noSuchFile }
            // The attributes go through the server's **umask**, so an asked-for 0700
            // lands 0755 on a 022 server and the mode has to be asserted with a
            // `setstat` afterwards.
            let asked = attributes.permissions ?? 0o777
            nodes[path] = Node(
                type: .directory, mode: (asked & ~profile.umask) & 0o7777, inode: mintInode())
            record(.create, path)
            return statusPacket(id: id, .ok)

        case .rmdir:
            let path = try reader.readString()
            log("rmdir \(text(path))")
            try requireSearch(path)
            let resolved = key(path)
            guard nodes[resolved]?.type == .directory else { throw SFTPWire.Status.noSuchFile }
            // ENOTEMPTY: a bare FAILURE, which is why the caller confirms with a readdir.
            guard children(of: resolved).isEmpty else { throw SFTPWire.Status.failure }
            record(.delete, resolved)
            nodes[resolved] = nil
            return statusPacket(id: id, .ok)

        case .remove:
            let path = try reader.readString()
            log("remove \(text(path))")
            try requireSearch(path)
            let resolved = key(path)
            guard let node = nodes[resolved] else { throw SFTPWire.Status.noSuchFile }
            guard node.type != .directory else { throw SFTPWire.Status.failure }
            record(.delete, resolved)
            nodes[resolved] = nil
            return statusPacket(id: id, .ok)

        case .rename:
            let source = try reader.readString()
            let destination = try reader.readString()
            log("rename \(text(source)) -> \(text(destination))")
            try requireSearch(source)
            try requireSearch(destination)
            let from = key(source)
            guard nodes[from] != nil else { throw SFTPWire.Status.noSuchFile }
            // Some servers refuse an existing name and some overwrite it, and the probe
            // is what decides. busybox + internal-sftp refuses.
            if nodes[key(destination)] != nil, !profile.renameOverwrites {
                throw SFTPWire.Status.failure
            }
            replace(destination, withTreeAt: from)
            return statusPacket(id: id, .ok)

        case .readlink:
            let path = try reader.readString()
            log("readlink \(text(path))")
            try requireSearch(path)
            guard let node = lookup(path), node.type == .symlink, let target = node.target else {
                throw SFTPWire.Status.noSuchFile
            }
            var writer = SFTPWire.Writer(.name, requestID: id)
            writer.writeUInt32(1)
            writer.writeString(target)
            writer.writeString(target)
            writer.writeUInt32(0)
            return writer.finish()

        case .symlink:
            // OpenSSH takes its two paths in the **opposite order from the draft** -
            // target first, then the link path.
            let target = try reader.readString()
            let linkPath = try reader.readString()
            log("symlink \(text(linkPath)) -> \(text(target))")
            try requireSearch(linkPath)
            guard nodes[key(linkPath)] == nil else { throw SFTPWire.Status.failure }
            nodes[linkPath] = Node(type: .symlink, target: target, inode: mintInode())
            record(.create, linkPath)
            return statusPacket(id: id, .ok)

        case .extended:
            let name = try reader.readText()
            log("extended \(name)")
            // An extension the profile does not advertise is refused, which is how a
            // client that ignored the fingerprint would be caught.
            guard profile.extensions.contains(name) else {
                throw SFTPWire.Status.operationUnsupported
            }
            switch name {
            case "limits@openssh.com":
                // Measured on `deb`: it sizes the *request*, and says nothing about how
                // many may be outstanding.
                var writer = SFTPWire.Writer(.extendedReply, requestID: id)
                writer.writeUInt64(262_144)   // maxPacketLength
                writer.writeUInt64(261_120)   // maxReadLength
                writer.writeUInt64(261_120)   // maxWriteLength
                writer.writeUInt64(20_475)    // maxOpenHandles
                return writer.finish()
            case "posix-rename@openssh.com":
                let source = try reader.readString()
                let destination = try reader.readString()
                log("posix-rename \(text(source)) -> \(text(destination))")
                try requireSearch(source)
                try requireSearch(destination)
                let from = key(source)
                guard nodes[from] != nil else { throw SFTPWire.Status.noSuchFile }
                // Always overwrites: that is the point of it.
                replace(destination, withTreeAt: from)
                return statusPacket(id: id, .ok)
            case "fsync@openssh.com":
                _ = try? reader.readString()
                return statusPacket(id: id, .ok)
            case "lsetstat@openssh.com":
                let path = try reader.readString()
                let attributes = try reader.readAttributes()
                try requireSearch(path)
                let resolved = key(path)
                guard var node = nodes[resolved] else { throw SFTPWire.Status.noSuchFile }
                if let permissions = attributes.permissions { node.mode = permissions & 0o7777 }
                if let mtime = attributes.mtime { node.mtime = Int64(mtime) }
                nodes[resolved] = node
                recordAttributeChange(resolved)
                return statusPacket(id: id, .ok)
            case "statvfs@openssh.com":
                _ = try reader.readString()
                var writer = SFTPWire.Writer(.extendedReply, requestID: id)
                writer.writeUInt64(4096)              // f_bsize
                writer.writeUInt64(4096)              // f_frsize
                writer.writeUInt64(1_000_000)         // f_blocks
                writer.writeUInt64(availableBlocks)   // f_bfree
                writer.writeUInt64(availableBlocks)   // f_bavail
                writer.writeUInt64(100_000)           // f_files
                writer.writeUInt64(availableBlocks == 0 ? 0 : 50_000)  // f_ffree
                writer.writeUInt64(availableBlocks == 0 ? 0 : 50_000)  // f_favail
                return writer.finish()
            default:
                throw SFTPWire.Status.operationUnsupported
            }

        default:
            return statusPacket(id: id, .operationUnsupported)
        }
    }

    private func makeHandle() -> Data {
        defer { nextHandle += 1 }
        return Data("h\(nextHandle)".utf8)
    }
}

/// The client's end of a `FakeSFTPServer`.
///
/// A `ByteStream` and nothing more, which is the whole point: `SFTPClient` cannot tell it
/// from a mux client's stdio, so the codec, the pipelining and the deadlines all run
/// unmodified (docs/design/testing.md).
public final class FakeSFTPStream: ByteStream, @unchecked Sendable {

    private let server: FakeSFTPServer
    private let lock = NSLock()
    private var outbound = Data()
    /// The parked reader, the size **it asked for**, its ticket and its deadline's timer.
    ///
    /// `ByteStream.read(upTo:)` is a ceiling: the reader is handed at most `limit` bytes
    /// and the rest waits for its next read, because more than `SFTPClient` asked for
    /// overruns its buffer and reads as `SFTP reply could not be parsed; the channel is
    /// dead`. A read that ends before its deadline cancels the timer, as `HostStream`'s
    /// does, so it leaves no sleeper on a driven clock; the ticket keeps a timer that has
    /// already fired to its own read, never the one parked after it.
    private var waiter: (continuation: CheckedContinuation<Data, Error>, limit: Int, ticket: Int,
                         timer: Task<Void, Never>?)?
    private var nextTicket = 0
    private var scratch: [UInt8] = []
    private var closed = false
    /// Set to drop the connection mid-flight, which is what a dying master looks like to
    /// the client.
    public var refusesWrites = false
    /// When set, `SSH_FXP_READDIR` replies are held until this many are waiting and then
    /// sent together, so a client that pipelines a window of this size has all of it in
    /// the air when the first page reaches it. Otherwise each reply goes back inside the
    /// client's own `write`, and how much of a window is outstanding at once is up to
    /// the scheduler.
    ///
    /// A window that has not filled within `readdirWindowPatience` is sent as it stands
    /// and the stream holds nothing after that, so a client with a smaller window is
    /// answered late rather than never, and an assertion on its window fails instead of
    /// hanging.
    public var readdirWindow: Int?
    /// Real seconds, a quarter of `SFTPClient`'s default 20 s request deadline.
    static let readdirWindowPatience = 5.0
    private var heldReaddirReplies = Data()
    private var heldReaddirCount = 0
    /// Moves on every release, so the patience timer of a window that has since filled
    /// cannot release the next one.
    private var readdirWindowTicket = 0
    private var stoppedHoldingReaddirReplies = false

    init(server: FakeSFTPServer) { self.server = server }

    /// Ends the stream as a server that went away does: EOF, not an error.
    public func endOfStream() {
        lock.lock()
        closed = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.timer?.cancel()
        pending?.continuation.resume(returning: Data())
    }

    public func read(upTo count: Int, deadline: ReadDeadline) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !outbound.isEmpty {
                let take = min(outbound.count, count)
                let out = Data(outbound.prefix(take))
                outbound.removeFirst(take)
                lock.unlock()
                continuation.resume(returning: out)
                return
            }
            if closed {
                lock.unlock()
                continuation.resume(returning: Data())
                return
            }
            nextTicket += 1
            let ticket = nextTicket
            // Every read takes a deadline (`ByteStream`): a server that never answers must
            // time the caller out, not hang it. `never` gets no timer. The timer is made
            // under the lock, so one that goes off at once still finds this read parked.
            let timer = deadline.timer { [weak self] in self?.timeOut(ticket: ticket) }
            waiter = (continuation, count, ticket, timer)
            lock.unlock()
        }
    }

    private func timeOut(ticket: Int) {
        lock.lock()
        guard let pending = waiter, pending.ticket == ticket else { lock.unlock(); return }
        waiter = nil
        lock.unlock()
        pending.continuation.resume(throwing: ByteStreamError.readTimedOut)
    }

    public func write(_ data: Data) async throws {
        // Both halves are synchronous by construction: `NSLock` may not be held across a
        // suspension point, and nothing here needs to be - framing is a byte split and the
        // server answers a packet without awaiting anything.
        let packets = try frame(data)
        var replies = Data()
        for packet in packets {
            let reply = server.answer(packet)
            replies.append(packet.packetType == .readdir ? releasingReaddirWindow(reply) : reply)
        }
        guard !replies.isEmpty else { return }
        if let (continuation, handoff, timer) = enqueue(replies) {
            timer?.cancel()
            continuation.resume(returning: handoff)
        }
    }

    /// What to send for one `readdir` reply under `readdirWindow`: the reply itself when
    /// the stream is not holding, nothing while the window fills, and every held reply,
    /// in the order the requests arrived, when this one fills it.
    private func releasingReaddirWindow(_ reply: Data) -> Data {
        let (release, timerTicket) = lock.withLock { () -> (Data, Int?) in
            guard let window = readdirWindow, !stoppedHoldingReaddirReplies else {
                return (reply, nil)
            }
            heldReaddirReplies.append(reply)
            heldReaddirCount += 1
            guard heldReaddirCount >= window else {
                return (Data(), heldReaddirCount == 1 ? readdirWindowTicket : nil)
            }
            return (takeHeldReaddirReplies(), nil)
        }
        if let timerTicket {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.readdirWindowPatience) {
                [weak self] in self?.giveUpOnReaddirWindow(ticket: timerTicket)
            }
        }
        return release
    }

    /// Sends a window that did not fill in time, and stops holding for good.
    private func giveUpOnReaddirWindow(ticket: Int) {
        let release = lock.withLock { () -> Data in
            guard ticket == readdirWindowTicket else { return Data() }
            stoppedHoldingReaddirReplies = true
            return takeHeldReaddirReplies()
        }
        guard !release.isEmpty, let (continuation, handoff, timer) = enqueue(release) else {
            return
        }
        timer?.cancel()
        continuation.resume(returning: handoff)
    }

    /// Empties the held replies and starts the next window. Called with `lock` held.
    private func takeHeldReaddirReplies() -> Data {
        defer {
            heldReaddirReplies = Data()
            heldReaddirCount = 0
            readdirWindowTicket += 1
        }
        return heldReaddirReplies
    }

    /// Appends to the inbound buffer and splits whole packets out of it.
    private func frame(_ data: Data) throws -> [SFTPWire.Packet] {
        try lock.withLock {
            if closed || refusesWrites { throw ByteStreamError.closed }
            scratch.append(contentsOf: data)
            return SFTPWire.frame(&scratch)
        }
    }

    /// Queues the replies and hands the parked reader **at most what it asked for**,
    /// leaving the rest for its next read. A `ByteStream` read is `upTo:`, and a real
    /// pipe never returns more than the buffer handed to it. Answers the reader's timer
    /// with it, for the caller to cancel.
    private func enqueue(_ replies: Data)
        -> (CheckedContinuation<Data, Error>, Data, Task<Void, Never>?)?
    {
        lock.withLock {
            outbound.append(replies)
            guard let pending = waiter else { return nil }
            waiter = nil
            let take = min(outbound.count, pending.limit)
            let handoff = Data(outbound.prefix(take))
            outbound.removeFirst(take)
            return (pending.continuation, handoff, pending.timer)
        }
    }

    public func closeWrite() {}

    public func close() { endOfStream() }
}
