import Foundation

/// The root set (docs/design/root-set.md), as a pure value.
///
/// Every tier watches the same bounded set of directories, and the reasons a directory is
/// in it - it holds a materialized file, it is a pinned directory, a pinned item sits in
/// it, the extension has enumerated it this session - are kept together on one entry
/// rather than in separate lists, because most of the rules are about a directory that
/// has more than one of them: a `viewed` directory that also holds cached files is listed
/// every cycle and takes no rotation slot, and a directory under a pin root gets no reason
/// at all.
///
/// Every entry is a directory. A pinned file is never a root: it is watched through its
/// parent's listing, one level deep, because a `readdir`, a `find -maxdepth 1` and the
/// helper's watches are all things done to a directory.
///
/// This type does no I/O and reads no clock. It answers four questions and nothing else:
/// which roots one tier 0 cycle lists, how long a rotation takes, which `viewed` entries
/// the 256-entry cap evicts, and how the whole set splits into the shallow and recursive
/// roots one tier 1 `find` and the helper take.
///
/// Paths are index path bytes ("a/b/c", no leading slash, empty for the location root) and
/// every comparison here is byte-wise. A server name need not be valid UTF-8
/// (docs/design/names-and-attributes.md), so a `String` round trip would silently merge two
/// different directories into one.
public struct RootSet: Sendable {

    /// One directory, with every reason it is watched.
    public struct Entry: Equatable, Sendable {
        /// Index path bytes; empty `Data` is the location root.
        public var path: Data
        public var reasons: Set<RootReason>
        /// The most recent refresh of any reason, in the index's count
        /// (`IndexWriter.nextRootOrder`). This is the `viewed` LRU key: the cap evicts the
        /// least recently enumerated.
        public var seenOrder: Int64
        /// When tier 0 last `readdir`'d it, in the same count. This is the rotation key,
        /// and it is separate from `seenOrder` on purpose: a directory can be re-enumerated
        /// by the extension without the agent having listed it, and it is the listing that
        /// the round-robin is fair about.
        public var listedOrder: Int64
        /// The wall clock at those two moments, for `debug roots` to show. Nothing here
        /// orders by them: a step of the wall clock would reorder the set.
        public var lastSeen: Double
        public var lastListed: Double

        public init(
            path: Data, reasons: Set<RootReason>, seenOrder: Int64 = 0, listedOrder: Int64 = 0,
            lastSeen: Double = 0, lastListed: Double = 0
        ) {
            self.path = path
            self.reasons = reasons
            self.seenOrder = seenOrder
            self.listedOrder = listedOrder
            self.lastSeen = lastSeen
            self.lastListed = lastListed
        }

        /// True when the only reason to watch it is that it holds cached files. These are
        /// the entries the tier 0 rotation applies to; everything else is listed every
        /// cycle.
        public var isMaterializedOnly: Bool {
            reasons == [.materialized]
        }
    }

    /// The viewed set holds at most 256 directories per location, evicting the least
    /// recently enumerated (docs/design/root-set.md).
    public static let viewedCap = 256
    /// At most 64 materialized-only roots per cycle, taken round-robin in order of least
    /// recent listing (docs/design/root-set.md).
    public static let materializedPerCycle = 64

    public var entries: [Entry]
    /// The exclusions that sit inside a pinned subtree (`PinMarkerSet.prunedExclusions`).
    /// The recursive watch of a pin root skips them, so a directory at or under one is
    /// not covered by that watch and keeps its own reasons.
    public var exclusions: [Data]

    public init(entries: [Entry] = [], exclusions: [Data] = []) {
        self.entries = entries
        self.exclusions = exclusions
    }

    /// The set every tier reads: the reasons the index stores, plus what the pin markers
    /// add.
    ///
    /// Only `materialized` and `viewed` are stored, one `roots` row per reason; any other
    /// reason in `stored` is ignored. The pin markers (`pin_state`) are the one authority
    /// for pins (docs/design/pinning.md), so the pin reasons are read from them each time
    /// rather than kept in a second table that a deletion or a rename would have to keep
    /// in step:
    ///
    /// - a pin on a directory makes it a `pinned` entry, the recursive root;
    /// - every pin gives the directory it sits in the `holdsPin` reason, a shallow root,
    ///   unless a recursive pin watch already covers that directory. A pinned file has
    ///   nothing else watching it, and a pinned directory's own name - its deletion, its
    ///   rename - is in that listing and nowhere in its recursive watch.
    ///
    /// `directoryPins` holds the pinned paths whose row is a directory. The location root
    /// is one whatever it says, and sits in nothing.
    public init(stored: [Entry], markers: PinMarkerSet, directoryPins: Set<Data>) {
        var byPath: [Data: Entry] = [:]
        func merge(_ entry: Entry) {
            if var existing = byPath[entry.path] {
                existing.reasons.formUnion(entry.reasons)
                // The later of the two in each order, with the wall clock read at that moment.
                if entry.seenOrder > existing.seenOrder {
                    existing.seenOrder = entry.seenOrder
                    existing.lastSeen = entry.lastSeen
                }
                if entry.listedOrder > existing.listedOrder {
                    existing.listedOrder = entry.listedOrder
                    existing.lastListed = entry.lastListed
                }
                byPath[entry.path] = existing
            } else {
                byPath[entry.path] = entry
            }
        }
        for entry in stored {
            let reasons = entry.reasons.filter(\.isStored)
            guard !reasons.isEmpty else { continue }
            var kept = entry
            kept.reasons = reasons
            merge(kept)
        }
        for pin in markers.pinRoots where pin.isEmpty || directoryPins.contains(pin) {
            merge(Entry(path: pin, reasons: [.pinned]))
        }
        let exclusions = markers.prunedExclusions()
        let recursive = byPath.values.filter { $0.reasons.contains(.pinned) }.map(\.path)
        for pin in markers.pinRoots where !pin.isEmpty {
            let parent = RootSet.parent(of: pin)
            guard !RootSet.isCovered(parent, recursive: recursive, exclusions: exclusions)
            else { continue }
            merge(Entry(path: parent, reasons: [.holdsPin]))
        }
        self.entries = byPath.values.sorted { $0.path.lexicographicallyPrecedes($1.path) }
        self.exclusions = exclusions
    }

    // MARK: Tier 0

    /// The roots one tier 0 cycle lists: every `viewed`, `pinned` and `holdsPin` root,
    /// plus at most `perCycle` materialized-only roots in order of least recent listing.
    ///
    /// The rotation is the whole point of the cap on tier 0's cost. A photo library
    /// browsed under a one-month TTL leaves thousands of directories holding one
    /// downloaded file each, and a `readdir` of every one per cycle is not proportional to
    /// anything the user is looking at.
    ///
    /// `fullSweep` suspends the rotation for that one cycle: at tier 0 a full sweep is a
    /// `readdir` of every root with the rotation suspended
    /// (docs/design/change-detection.md). Those are the reconnect and insurance passes,
    /// where missing a directory for another `ceil(M / 64)` cycles is exactly what the
    /// pass exists to prevent.
    ///
    /// The `viewed` cap and the pin-root exclusions are invariants of the set the caller
    /// maintains as it adds entries (`viewedEvictions`, `isUnderPinRoot`); this returns
    /// what is in `entries` and does not re-apply them, so one cycle is not silently
    /// different from the table `status` prints.
    public func tier0Cycle(fullSweep: Bool = false, perCycle: Int = RootSet.materializedPerCycle) -> [Data] {
        var out: [Data] = []
        var seen: Set<Data> = []
        var rotating: [Entry] = []

        for entry in entries {
            if entry.isMaterializedOnly {
                rotating.append(entry)
            } else if !entry.reasons.isDisjoint(with: [.viewed, .pinned, .holdsPin]) {
                if seen.insert(entry.path).inserted { out.append(entry.path) }
            }
        }

        // Least recent listing first, and the path as a tiebreak so a set that has never
        // been listed still rotates in a stable order rather than in dictionary order.
        rotating.sort { left, right in
            left.listedOrder == right.listedOrder
                ? RootSet.isOrderedBefore(left.path, right.path)
                : left.listedOrder < right.listedOrder
        }
        let take = fullSweep ? rotating.count : max(0, perCycle)
        for entry in rotating.prefix(take) where seen.insert(entry.path).inserted {
            out.append(entry.path)
        }
        return out
    }

    /// `ceil(M / perCycle)`: how many cycles a materialized-only directory waits before it is
    /// listed again. `status` shows it when it exceeds one cycle (docs/design/root-set.md).
    /// Zero when there is nothing rotating.
    public func rotationPeriod(perCycle: Int = RootSet.materializedPerCycle) -> Int {
        let count = entries.reduce(into: 0) { total, entry in
            if entry.isMaterializedOnly { total += 1 }
        }
        guard count > 0 else { return 0 }
        let slots = max(1, perCycle)
        return (count + slots - 1) / slots
    }

    // MARK: The viewed cap

    /// The paths whose `viewed` reason the cap evicts, least recently enumerated first.
    ///
    /// This reason is bounded because "Finder has enumerated" is not "the user has
    /// looked at": `ls -R`, a Spotlight pass or `grep -r` enumerates every directory it
    /// touches, and each would otherwise stay a polled root for good.
    ///
    /// Only the `viewed` reason is evicted. A path returned here that is also `pinned` or
    /// `materialized` stays in the set for those reasons; the caller removes the reason,
    /// not the row.
    public func viewedEvictions(cap: Int = RootSet.viewedCap) -> [Data] {
        let viewed = entries.filter { $0.reasons.contains(.viewed) }
        let limit = max(0, cap)
        guard viewed.count > limit else { return [] }
        let sorted = viewed.sorted { left, right in
            left.seenOrder == right.seenOrder
                ? RootSet.isOrderedBefore(left.path, right.path)
                : left.seenOrder < right.seenOrder
        }
        return sorted.prefix(viewed.count - limit).map(\.path)
    }

    // MARK: Pin roots

    /// A directory under a recursive pin root is never added to `viewed`, since the pin's
    /// recursive watch already covers it, and the `materialized` and `holdsPin` reasons
    /// skip it too (docs/design/root-set.md).
    ///
    /// True when `path` is *strictly* under some pinned root and no exclusion inside that
    /// root lies between them: the recursive watch prunes an excluded subtree, so a
    /// directory at or under the exclusion is watched for its own reasons, as it would be
    /// with no pin at all. The pin root itself is not under itself: it is in the set on
    /// its own account, as the recursive root.
    public func isUnderPinRoot(_ path: Data) -> Bool {
        let recursive = entries.filter { $0.reasons.contains(.pinned) }.map(\.path)
        return RootSet.isCovered(path, recursive: recursive, exclusions: exclusions)
    }

    /// True when a change to the directory at `path` can still get it listed: it is an
    /// entry, a recursive pin watch covers it, or it sits directly in a shallow root,
    /// whose one-level watch sees its own entry change, and a change to a directory whose
    /// last listing failed lists it. A directory's listing error is kept only while this
    /// holds (docs/design/change-detection.md). A directory directly
    /// in a pinned root is the pin's to watch, so one an exclusion prunes is not watched.
    public func watches(_ path: Data) -> Bool {
        if entries.contains(where: { $0.path == path }) || isUnderPinRoot(path) { return true }
        guard !path.isEmpty else { return false }
        let parent = RootSet.parent(of: path)
        return entries.contains { $0.path == parent && !$0.reasons.contains(.pinned) }
    }

    /// The rule behind `isUnderPinRoot`, over a list of recursive roots the caller has
    /// already picked out, so that a pass over the whole set does not pick them out again
    /// for every entry.
    private static func isCovered(_ path: Data, recursive: [Data], exclusions: [Data]) -> Bool {
        for root in recursive where isStrictlyUnder(path, root: root) {
            let pruned = exclusions.contains { exclusion in
                isStrictlyUnder(exclusion, root: root)
                    && (exclusion == path || isStrictlyUnder(path, root: exclusion))
            }
            if !pruned { return true }
        }
        return false
    }

    // MARK: Tier 1

    /// A sweep passes the whole set to one `find` per shape
    /// (docs/design/change-detection.md), and the helper takes the same two lists, so this
    /// splits it in two: the shallow roots take `-maxdepth 1` and the recursive ones do
    /// not.
    ///
    /// A pinned entry is recursive whatever else it is; everything else is shallow,
    /// including a directory that is here only because a pinned item sits in it. A shallow
    /// root the recursive watch covers is dropped, because the recursive `find` already
    /// walks it and a duplicate root only costs the server another walk of the same
    /// subtree. That can only happen if the caller let the pin-root exclusion slip, so it
    /// is a guard rather than the normal path. A shallow root inside an excluded subtree
    /// is not covered, and stays.
    public func sweepRoots() -> (shallow: [Data], recursive: [Data]) {
        var recursive: [Data] = []
        var recursiveSeen: Set<Data> = []
        for entry in entries where entry.reasons.contains(.pinned) {
            if recursiveSeen.insert(entry.path).inserted { recursive.append(entry.path) }
        }

        var shallow: [Data] = []
        var shallowSeen: Set<Data> = []
        for entry in entries {
            guard !entry.reasons.contains(.pinned) else { continue }
            guard !entry.reasons.isDisjoint(with: [.materialized, .viewed, .holdsPin]) else { continue }
            guard !RootSet.isCovered(entry.path, recursive: recursive, exclusions: exclusions)
            else { continue }
            if shallowSeen.insert(entry.path).inserted { shallow.append(entry.path) }
        }
        return (shallow, recursive)
    }

    // MARK: Byte-wise path containment

    /// True when `path` lies strictly under `root`.
    ///
    /// A path P is under a root R when R is the location root (the empty path, which contains
    /// everything) or P starts with R followed by "/". The separator test is what keeps
    /// `Photos2` from being read as a child of `Photos`. Bytes, never `String`s: a server
    /// name need not be valid UTF-8 (docs/design/names-and-attributes.md), and two names that
    /// differ only in an invalid byte would compare equal after a lossy decode.
    public static func isStrictlyUnder(_ path: Data, root: Data) -> Bool {
        if root.isEmpty { return !path.isEmpty }
        guard path.count > root.count else { return false }
        var pathIndex = path.startIndex
        var rootIndex = root.startIndex
        while rootIndex < root.endIndex {
            if path[pathIndex] != root[rootIndex] { return false }
            pathIndex = path.index(after: pathIndex)
            rootIndex = root.index(after: rootIndex)
        }
        return path[pathIndex] == 0x2F
    }

    /// The directory a path sits in: everything before the last "/", or the location root
    /// for a top-level name.
    public static func parent(of path: Data) -> Data {
        guard let slash = path.lastIndex(of: 0x2F) else { return Data() }
        return Data(path[path.startIndex ..< slash])
    }

    /// A total byte order, used only as a tiebreak so that two entries with the same
    /// timestamp still sort deterministically.
    private static func isOrderedBefore(_ left: Data, _ right: Data) -> Bool {
        var leftIndex = left.startIndex
        var rightIndex = right.startIndex
        while leftIndex < left.endIndex, rightIndex < right.endIndex {
            let a = left[leftIndex], b = right[rightIndex]
            if a != b { return a < b }
            leftIndex = left.index(after: leftIndex)
            rightIndex = right.index(after: rightIndex)
        }
        return left.count < right.count
    }
}

/// Why a directory is in the root set (docs/design/root-set.md).
///
/// `materialized` and `viewed` are stored, one `roots` row each. `pinned` and `holdsPin`
/// are read from the pin markers whenever the set is built, so they leave with the
/// marker - an unpin, or the deletion of the pinned item, whose marker goes with its
/// row - and follow a rename without a write of their own.
public enum RootReason: String, Sendable, CaseIterable {
    /// It contains at least one materialized file. Leaves when the last one is evicted.
    case materialized
    /// It is a pinned directory, watched recursively with excluded subtrees pruned.
    case pinned
    /// A pinned item sits directly in it, and it is listed one level deep like any other
    /// shallow root. A pinned file is kept current through this listing, since a file has
    /// nothing beneath it to walk; a pinned directory's deletion or rename is seen here,
    /// since its own recursive watch starts inside it. Leaves when no pin is left in it.
    case holdsPin
    /// The extension has been asked to enumerate it. Leaves when the 256-entry cap evicts
    /// it, and is kept across an agent restart: the system enumerates a folder once, ever,
    /// so a restarted agent is never asked again and could not put it back.
    case viewed

    /// True for the reasons the `roots` table holds a row for.
    public var isStored: Bool { self == .materialized || self == .viewed }
}
