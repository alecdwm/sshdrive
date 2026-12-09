import Foundation

/// One tier 1 sweep, as a plan: which roots go to which `find`, in which flavour's
/// dialect, over which window, and the POSIX `sh` body that runs it
/// (docs/design/change-detection.md, docs/design/security.md).
///
/// Nothing here talks to a server. The plan is built from what the probe measured and
/// turned into a script body plus a list of values; `RemoteScript` embeds the values
/// through `set --` and the body reads them as `"$@"`, so a directory named `$(rm -rf ~)`
/// never reaches a shell as text (docs/design/security.md).
public struct SweepPlan: Sendable, Equatable {

    /// One `find` invocation's worth of roots. Two invocations, because `-maxdepth`
    /// applies to every starting point of one `find`, and each is run in batches of at most
    /// 64 KB of root arguments, since the roots reach `find` as its argv and a few thousand
    /// `materialized` roots would otherwise brush a kernel's argument limit.
    public struct Batch: Sendable, Equatable {
        /// Remote paths, exactly as `find` will see them in its argv.
        public var roots: [String]
        /// False adds `-maxdepth 1`: the working-set roots are listed one level deep, the
        /// pin roots are walked whole.
        public var recursive: Bool

        public init(roots: [String], recursive: Bool) {
            self.roots = roots
            self.recursive = recursive
        }
    }

    /// 64 KB of root arguments per invocation.
    public static let argumentByteBudget = 64 * 1024

    /// The GNU format, byte for byte. With it every hit arrives with its type, size,
    /// nanosecond mtime, inode, mode and owner and needs no follow-up `stat`.
    /// The field order is what `SweepParser` reads: path, type, size, mtime, inode, mode,
    /// uid, gid.
    public static let gnuPrintfFormat = #"%p\0%y\0%s\0%T@\0%i\0%m\0%U\0%G\0"#

    public var batches: [Batch]
    public var flavour: FindFlavour
    /// Nil is unbounded: a full sweep with no stored server stamp, which reports every
    /// file under the roots (docs/design/change-detection.md).
    public var windowMinutes: Int?
    /// Excluded subtrees, pruned with `-path <glob> -prune` from the recursive batches.
    /// Already glob-escaped.
    public var excluded: [String]
    /// False means the busybox `-mmin` fallback, which misses `chmod`, `chown` and
    /// preserved-mtime writes; `status` says so.
    public var usesCmin: Bool
    /// What the probe measured, kept because `usesPrintf` is `takesPrintf` narrowed to the
    /// one flavour that has `-printf`.
    public var takesPrintf: Bool

    public init(shallowRoots: [String], recursiveRoots: [String], excluded: [String] = [],
                flavour: FindFlavour, takesCmin: Bool, takesPrintf: Bool, windowMinutes: Int?) {
        self.batches =
            SweepPlan.batched(shallowRoots, recursive: false) + SweepPlan.batched(recursiveRoots, recursive: true)
        self.flavour = flavour
        self.windowMinutes = windowMinutes
        self.excluded = excluded.map(SweepPlan.escapeGlob)
        // The probe is the authority, but busybox is checked again here: busybox has no
        // `-cmin` at all, and BusyBox v1.36.1 as shipped by current Alpine answers
        // `find: unrecognized: -cmin`. A probe that got that wrong would not lose one
        // field, it would make every sweep on that server exit non-zero with nothing on
        // stdout.
        self.usesCmin = takesCmin && flavour != .busybox
        self.takesPrintf = takesPrintf
    }

    /// True when the sweep asks for the `-printf` record rather than `-print0`, so every hit
    /// arrives complete and needs no follow-up `stat` over SFTP
    /// (docs/design/change-detection.md, docs/design/item-index.md). Only GNU `find` has
    /// `-printf`; BSD and busybox get bare paths.
    public var usesPrintf: Bool { takesPrintf && flavour == .gnu }

    // MARK: Batching

    /// Splits roots into invocations of at most `argumentByteBudget` bytes of argv.
    ///
    /// Each root is charged its UTF-8 length plus one, which is the NUL the kernel copies
    /// with it; that is the thing the limit is actually on. A single root longer than the
    /// whole budget still gets a batch of its own - dropping it would silently stop
    /// watching a directory, which is worse than one oversized `execve`.
    private static func batched(_ roots: [String], recursive: Bool) -> [Batch] {
        var batches: [Batch] = []
        var current: [String] = []
        var used = 0
        for root in roots {
            let cost = root.utf8.count + 1
            if !current.isEmpty, used + cost > argumentByteBudget {
                batches.append(Batch(roots: current, recursive: recursive))
                current = []
                used = 0
            }
            current.append(root)
            used += cost
        }
        if !current.isEmpty { batches.append(Batch(roots: current, recursive: recursive)) }
        return batches
    }

    // MARK: Roots that can travel

    /// How one cycle's roots divide between the two tiers (docs/design/change-detection.md).
    ///
    /// `tierZero` is not a failure list. Those roots are watched at the same cadence by
    /// tier 0's `readdir` in the **same** cycle; all that is lost is the server-side walk.
    public struct RootPartition: Equatable, Sendable {
        /// Shallow roots, spelled `./name`, in the order they were given.
        public var shallow: [String]
        /// Recursive (pin) roots, spelled `./name`.
        public var recursive: [String]
        /// The roots that cannot reach `find`'s argv at all, as raw server bytes.
        public var tierZero: [Data]

        public init(shallow: [String], recursive: [String], tierZero: [Data]) {
            self.shallow = shallow
            self.recursive = recursive
            self.tierZero = tierZero
        }
    }

    /// One root as `find` must see it, or nil where it cannot travel.
    ///
    /// Two rules in one place, because they are one decision about one string:
    ///
    /// - **Every root is spelled `./name`** (`SQ-007`). `find` has no portable `--`, so a
    ///   top-level directory named `-name` would be read as an option and take the whole
    ///   sweep with it; the `./` is what makes a name a path. The prefix comes back on
    ///   every hit and is stripped before the path reaches `RelativePath`.
    /// - **A root whose bytes are not valid UTF-8 cannot travel at all** (`SQ-055`).
    ///   `set --` is a String pipeline end to end (docs/design/security.md):
    ///   `RemoteScript` builds one `set --` line out of `[String]`, so such a root has no
    ///   spelling that survives the trip. It is left out of the argv and listed at tier 0
    ///   in the same cycle instead.
    ///
    /// The conversion is `String(data:encoding:)` and never `String(decoding:as:)`: the
    /// second one *succeeds* on invalid bytes by substituting U+FFFD, and a root spelled
    /// with a replacement character names a directory that exists on no server. `find`
    /// then reports `No such file or directory` for it, the real directory is never
    /// walked, and the root is silently unwatched - which is the bug this returns nil for.
    ///
    /// The root itself (empty bytes) is `.`, which is where the script already `cd`ed.
    public static func argvRoot(_ path: Data) -> String? {
        if path.isEmpty { return "." }
        guard let text = String(data: path, encoding: .utf8) else { return nil }
        return "./" + text
    }

    /// Splits a cycle's roots into the ones `find` can be given and the ones tier 0 takes.
    public static func partitionRoots(shallow: [Data], recursive: [Data]) -> RootPartition {
        RootPartition(
            shallow: shallow.compactMap(argvRoot),
            recursive: recursive.compactMap(argvRoot),
            tierZero: (shallow + recursive).filter { argvRoot($0) == nil })
    }

    // MARK: Glob escaping

    /// `-path` takes a glob, so `*`, `?`, `[` and `\` in an excluded path are
    /// backslash-escaped before the pattern is embedded: `-path 't/[x]'` does not match a
    /// directory named `[x]` (verified on GNU `find`), and an exclusion that silently
    /// stopped applying would put an excluded subtree back under the recursive watch.
    ///
    /// The backslash goes first, or it would escape the escapes added after it.
    public static func escapeGlob(_ path: String) -> String {
        var out = String()
        out.reserveCapacity(path.count)
        for character in path {
            switch character {
            case "\\", "*", "?", "[":
                out.append("\\")
                out.append(character)
            default:
                out.append(character)
            }
        }
        return out
    }

    // MARK: The script

    /// The POSIX `sh` body for the exec channel, and the values it reads as `"$@"`.
    ///
    /// Nothing from the user is in the body: a directory on a shared NAS named
    /// `$(rm -rf ~)` must never reach that shell, so every root and every excluded
    /// glob is in `arguments`, which `RemoteScript` single-quotes into one `set --`, and
    /// the body only ever refers to `"$@"` and to positional parameters it has shifted.
    ///
    /// **The argument layout.** `RemoteScript` passes one `set --` list for the whole
    /// script, so the body has to find its own way through it:
    ///
    ///     [excluded globs..., batch1 count, batch1 roots..., batch2 count, batch2 roots..., …]
    ///
    /// The excluded globs come first and have no count in front of them, because the body
    /// needs them in hand before the first `find` runs and there are exactly as many
    /// `__sd_xN="$1"; shift` lines generated as there are globs. The batches then follow in
    /// the count-led form: a count, that many roots, the next count, and so on, walked with
    /// `shift`. Whether a batch is recursive is not in the arguments at all - it is baked
    /// into the generated `find` line for that batch, which is ours and not the user's.
    ///
    /// **How one batch is isolated.** POSIX `sh` has no arrays and `shift` only drops from
    /// the front, so a batch's roots are rotated to the back (`set -- "$@" "$1"; shift`,
    /// `n` times) and the rest is then shifted off the front, leaving exactly that batch's
    /// roots in `"$@"`. That happens inside a subshell, so the parent's list survives for
    /// the next batch, and the parent then shifts the batch off in the ordinary way.
    ///
    /// **A root that is no longer a directory.** `find` reports a root that is not there on
    /// stderr alone, and a root deleted or renamed moves nothing inside it, so nothing on
    /// stdout would say it went. Each batch's subshell therefore prints a record before its
    /// `find` for every root in the batch that is not a directory - gone, renamed, or
    /// replaced by a file or a link: a tag, a NUL, the root as spelled, a NUL, each from a
    /// `printf` of its own. The tag is `gone` (`SweepParser.goneTag`), or `unreadable`
    /// (`SweepParser.unreadableTag`) when the nearest directory above the root that the
    /// shell can see cannot be searched, since then whether the root is still there cannot
    /// be told.
    ///
    /// **A directory the sweep cannot read** (`SQ-093`). `find` leaves out what is below a
    /// directory it cannot read or search, says so on stderr in words that differ between
    /// flavours and locales, and exits non-zero; BSD `find` passes over a directory inside
    /// the tree that it may read and not search without a word, and exits 0. Whatever
    /// changes inside such a directory is never printed, and once the window has moved
    /// past those changes no later sweep prints them either, so the sweep names every such
    /// directory, `unreadable`, a NUL, the path, a NUL, and the agent lists it once a
    /// sweep no longer does (docs/design/change-detection.md). A root is tested by the
    /// shell before `find` runs, with `[ -r ]` and `[ -x ]`: a shallow batch has no second
    /// walk, and `find` prints nothing at all for a root behind a directory it cannot
    /// search or, on BSD, for a root it may read and not search. Inside a recursive batch,
    /// and only when its `find` exits non-zero, a second `find` over the same roots and
    /// prunes hands every directory it reaches to `sh -c` in batches
    /// (`SweepPlan.unreadableTest`), which prints the record for each one that fails the
    /// same tests. A sweep whose `find` reported no error costs nothing more.
    ///
    /// The server's own clock is printed first, before any `find` runs. The window `N` is
    /// computed from the **server's** clock, never the Mac's: measured on the Mac's clock,
    /// a server running a few minutes behind would silently miss every change until the
    /// 30-minute insurance sweep.
    ///
    /// Every batch's subshell ends in `|| true`. One unreadable root makes `find` exit
    /// non-zero, and losing the whole sweep for it would mean losing every other root's
    /// changes too.
    public func script() -> (body: String, arguments: [String]) {
        var arguments: [String] = []
        var lines: [String] = []

        // The server's clock, then a NUL, in two printfs: a single `printf '%s\000'` is
        // fine but the split form is what RemoteScript uses for the sentinel and there is
        // no reason for two spellings. An empty substitution - no `date` - leaves an empty
        // first record, which the parser reports as an unknown server time rather than as
        // the epoch.
        lines.append("printf '%s' \"$(date +%s 2>/dev/null)\"")
        lines.append("printf '\\000'")

        for (offset, glob) in excluded.enumerated() {
            arguments.append(glob)
            lines.append("__sd_x\(offset + 1)=\"$1\"")
            lines.append("shift")
        }

        for (offset, batch) in batches.enumerated() {
            arguments.append(String(batch.roots.count))
            arguments.append(contentsOf: batch.roots)
            lines.append("# batch \(offset + 1): \(batch.recursive ? "recursive" : "shallow")")
            lines.append("__sd_n=$1")
            lines.append("shift")
            lines.append("(")
            // Rotate this batch's roots to the back, then shift the remaining batches off
            // the front. What is left is exactly this batch.
            lines.append("  __sd_i=0")
            lines.append("  while [ \"$__sd_i\" -lt \"$__sd_n\" ]; do")
            lines.append("    set -- \"$@\" \"$1\"")
            lines.append("    shift")
            lines.append("    __sd_i=$((__sd_i + 1))")
            lines.append("  done")
            lines.append("  while [ $# -gt \"$__sd_n\" ]; do shift; done")
            // A root that is not a directory, or that the account cannot read, says so
            // before `find` runs: `find` itself reports either only on stderr. For a root
            // that is not a directory the walk goes up to the nearest directory the shell
            // can see, and the root is gone where that one can be searched.
            lines.append("  for __sd_r in \"$@\"; do")
            lines.append("    __sd_t=")
            lines.append("    if [ -h \"$__sd_r\" ]; then")
            lines.append("      __sd_t=gone")
            lines.append("    elif [ ! -d \"$__sd_r\" ]; then")
            lines.append("      __sd_t=gone")
            lines.append("      __sd_p=$__sd_r")
            lines.append("      while :; do")
            lines.append("        case $__sd_p in */*) __sd_p=${__sd_p%/*} ;; *) break ;; esac")
            lines.append("        if [ -d \"$__sd_p\" ]; then")
            lines.append("          [ -x \"$__sd_p\" ] || __sd_t=unreadable")
            lines.append("          break")
            lines.append("        fi")
            lines.append("      done")
            lines.append("    elif [ ! -r \"$__sd_r\" ] || [ ! -x \"$__sd_r\" ]; then")
            lines.append("      __sd_t=unreadable")
            lines.append("    fi")
            lines.append("    if [ -n \"$__sd_t\" ]; then")
            lines.append("      printf '%s' \"$__sd_t\"; printf '\\000'")
            lines.append("      printf '%s' \"$__sd_r\"; printf '\\000'")
            lines.append("    fi")
            lines.append("  done")
            if batch.recursive {
                // Only a `find` that reported an error pays for the second walk.
                lines.append("  find \"$@\" \(expression(recursive: true)) ||")
                lines.append(
                    "    find \"$@\" \((prunes() + ["-type d"]).joined(separator: " ")) "
                        + "-exec sh -c '\(SweepPlan.unreadableTest)' sh {} + 2>/dev/null")
            } else {
                // A shallow root's children are only ever printed, never read, so the root
                // test above is all a shallow batch needs.
                lines.append("  find \"$@\" \(expression(recursive: false)) || true")
            }
            lines.append(") || true")
            lines.append("__sd_i=0")
            lines.append("while [ \"$__sd_i\" -lt \"$__sd_n\" ]; do")
            lines.append("  shift")
            lines.append("  __sd_i=$((__sd_i + 1))")
            lines.append("done")
        }

        return (lines.joined(separator: "\n") + "\n", arguments)
    }

    /// The `find` expression appended after the roots, in the order
    /// docs/design/change-detection.md states it: the depth limit or the prunes, then the
    /// type test, then the time test, then the output.
    ///
    /// The prunes come **before** the type test and are `-o`-joined, so a pruned directory
    /// is never descended into and never printed: `-a` binds tighter than `-o`, so the
    /// output action belongs to the last branch only.
    ///
    /// Only a recursive batch takes them. An exclusion is what the recursive watch of a
    /// pin root skips; a shallow root is a directory watched for a reason of its own, and
    /// one that is itself an excluded directory - opened in Finder, or holding a pinned
    /// file - would otherwise be pruned at its own starting point and report nothing.
    ///
    /// Both files and directories are matched: a directory's ctime changes on create,
    /// delete and rename inside it, but an in-place edit changes only the file's own, so
    /// the file test is needed too. There is no `-xdev`: a NAS root routinely contains
    /// separate mounts, and containment comes from not following links
    /// (docs/design/security.md), not from staying on one filesystem.
    private func expression(recursive: Bool) -> String {
        var parts: [String] = []
        if recursive {
            parts.append(contentsOf: prunes())
        } else {
            parts.append("-maxdepth 1")
        }
        parts.append("'(' -type d -o -type f ')'")
        if let windowMinutes {
            // `-cmin` (change time) rather than `-mmin`: ctime moves whenever mtime does, and
            // also on chmod, chown and on writes that preserve mtime (rsync -t, cp -p, touch
            // -r), all of which change our content or metadata version
            // (docs/design/item-index.md). busybox has none, so it takes -mmin and loses
            // those cases, which `status` reports as a note. An integer of our own is the
            // only literal in this string.
            parts.append("\(usesCmin ? "-cmin" : "-mmin") -\(max(1, windowMinutes))")
        }
        parts.append(usesPrintf ? "-printf '\(SweepPlan.gnuPrintfFormat)'" : "-print0")
        return parts.joined(separator: " ")
    }

    /// One `-path <glob> -prune -o` per excluded subtree, for a recursive batch's `find`
    /// and for the second walk that names what it could not read.
    private func prunes() -> [String] {
        excluded.indices.map { "-path \"$__sd_x\($0 + 1)\" -prune -o" }
    }

    /// What the second walk of a recursive batch runs, as `sh -c '<this>' sh <dirs...>`:
    /// an `unreadable` record for each directory the account cannot read or search, the
    /// same tests the script makes of each root. The shell's `[ -r ]` and `[ -x ]` answer
    /// for this account, its groups included, whatever the flavour of `find`, and they
    /// are builtins, so a batch of directories costs one `sh`. It is single-quoted into
    /// the script, so it has no single quote of its own, and every NUL is printed by a
    /// `printf` of its own (docs/design/security.md).
    public static let unreadableTest =
        #"for __sd_d in "$@"; do if [ ! -r "$__sd_d" ] || [ ! -x "$__sd_d" ]; then "#
        + #"printf unreadable; printf "\000"; printf "%s" "$__sd_d"; printf "\000"; fi; done"#
}

/// Which `find` the probe found. The three differ in exactly two places that matter here:
/// `-cmin` (busybox has none) and `-printf` (only GNU has it).
public enum FindFlavour: String, Sendable {
    case gnu
    case bsd
    case busybox
}
