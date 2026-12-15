import Foundation

import Logging
import SFTP
import SSHProcess

/// The capability probe (docs/design/cli.md), run on every connection.
///
/// It consists of the SFTP `extensions` list from the SFTP init reply, whether that reply
/// arrived clean or behind rc-file output (docs/design/security.md), whether an exec
/// channel opens and delivers its sentinel, and one shell script
/// (docs/design/security.md) that reports `uname -sm`, `id -u` and `id -G` (two commands:
/// POSIX `id` accepts only one of `-u`, `-g`, `-G` per invocation), `$HOME` as the account
/// spells it (docs/design/symlinks.md), the `find` flavour and whether it takes `-cmin`,
/// the presence of `sha256sum`/`shasum`, and the helper's directory: named for every
/// location, and tested for a program the account can run only for a location that runs the
/// helper (`run`).
///
/// One exec channel and one script for all of it, because an exec channel is the scarcest
/// thing the channel budget has (docs/design/ssh.md): on a `MaxSessions 2` server there is
/// exactly one, and the sweep and the helper want it too.
///
/// Where there is no shell - a `ForceCommand internal-sftp` account, or a `MaxSessions 1`
/// server that cannot afford the channel at all - everything below `uname` stays unknown
/// and the SFTP-only rule applies (docs/design/names-and-attributes.md): full
/// capabilities, and a permission error seen only when the server refuses a write.
public enum ServerProbe {

    /// What the probe found. The identity half feeds the permissions mapping; the rest
    /// feeds the capability report.
    public struct Result: Sendable {
        public init() {}
        public var identity: ServerIdentity = .unknown
        /// What the account printed before our sentinel, which `status` shows.
        public var shellPrefix: String = ""
        /// Empty when the probe worked. Non-empty means no shell access was found on this
        /// connection; `unanswered` says whether that is a fact about the account.
        public var failure: String = ""
        /// The probe got no answer at all: the script stalled past its deadline, the
        /// channel did not open on a master that was going away or was refused a session,
        /// or the output ended before the records did. None of that says the account has no
        /// shell, so an unanswered probe is never cached as a verdict and the agent asks
        /// again on the live connection (docs/design/offline.md). False for a real answer,
        /// including "no shell access (ForceCommand)".
        public var unanswered = false
        /// The probe's exec channel was refused a session (`MaxSessions`). Unanswered, and
        /// also evidence that the channel budget on record may be wrong, so the caller
        /// marks it suspect and the next connect probes it again.
        public var sessionRefused = false
        /// `id`'s own line, for `sshdrive show`.
        public var description: String = ""

        /// `uname -s` and `uname -m`, e.g. "Linux x86_64". Empty when there is no shell.
        public var uname: String = ""
        /// `$HOME` as the account spells it (docs/design/symlinks.md).
        public var home: String = ""
        /// "gnu", "busybox", "bsd" or "" - what `find` is.
        public var findFlavour: String = ""
        public var findTakesCmin = false
        public var findTakesPrintf = false
        /// `sha256sum`, `shasum`, or empty. The helper's verification needs one (6.4).
        public var checksumTool: String = ""
        /// A writable, executable directory for the helper, or empty with `cacheNote`
        /// saying why. Tested only for a location that runs the helper; any other's probe
        /// leaves it empty (`run`).
        public var cacheDirectory: String = ""
        public var cacheNote: String = ""
        /// The directory the helper's deployment uses on this account,
        /// `${XDG_CACHE_HOME:-$HOME/.cache}/sshdrive`, whether or not it exists or was
        /// tested.
        public var helperDirectory: String = ""

        /// Where a removal looks for a helper to take off the server: `helperDirectory`, or
        /// `cacheDirectory` for a probe that names no other, as one cached by an earlier
        /// build does.
        public var knownHelperDirectory: String {
            helperDirectory.isEmpty ? cacheDirectory : helperDirectory
        }

        public var hasShellAccess: Bool { failure.isEmpty }
    }

    /// NUL-delimited records so nothing a shell prints can be confused with a value, and
    /// `id` invoked three separate ways so a busybox `id` that does not take `-G` still
    /// yields the primary pair. POSIX `sh` only: this runs under dash and busybox ash as
    /// often as under bash.
    public static let script = """
        printf '%s\\000' "$(uname -s 2>/dev/null) $(uname -m 2>/dev/null)"
        printf '%s\\000' "$(id -u 2>/dev/null)"
        printf '%s\\000' "$(id -g 2>/dev/null)"
        printf '%s\\000' "$(id -G 2>/dev/null)"
        printf '%s\\000' "$(id -un 2>/dev/null)"
        printf '%s\\000' "$HOME"
        if find . -maxdepth 0 -cmin -60 >/dev/null 2>&1; then printf '%s\\000' yes
        else printf '%s\\000' no; fi
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then printf '%s\\000' yes
        else printf '%s\\000' no; fi
        printf '%s\\000' "$(find --version 2>/dev/null | head -1; busybox 2>/dev/null | head -1)"
        printf '%s\\000' "$(command -v sha256sum 2>/dev/null || command -v shasum 2>/dev/null)"
        probe_dir="${XDG_CACHE_HOME:-$HOME/.cache}/sshdrive"
        if [ "$1" != check ]; then
          printf '%s\\000' "unchecked $probe_dir"
        else
          probe_kept="$probe_dir"
          while [ -n "$probe_kept" ] && [ ! -d "$probe_kept" ]; do
            case "$probe_kept" in */*) probe_kept="${probe_kept%/*}" ;; *) probe_kept="" ;; esac
          done
          if mkdir -p "$probe_dir" 2>/dev/null; then
            probe_file="$probe_dir/.sshdrive-probe.$$"
            probe_rc=0
            printf '#!/bin/sh\\nexit 7\\n' > "$probe_file" 2>/dev/null || probe_rc=1
            if [ "$probe_rc" = 0 ]; then
              chmod 755 "$probe_file" 2>/dev/null || probe_rc=1
            fi
            if [ "$probe_rc" = 0 ]; then
              "$probe_file" >/dev/null 2>&1
              [ "$?" = 7 ] || probe_rc=2
            fi
            rm -f "$probe_file" 2>/dev/null
            probe_at="$probe_dir"
            while [ -n "$probe_at" ] && [ "$probe_at" != "$probe_kept" ]; do
              rmdir "$probe_at" 2>/dev/null || break
              case "$probe_at" in */*) probe_at="${probe_at%/*}" ;; *) probe_at="" ;; esac
            done
            case "$probe_rc" in
              0) printf '%s\\000' "exec $probe_dir" ;;
              2) printf '%s\\000' "noexec $probe_dir" ;;
              *) printf '%s\\000' "unwritable $probe_dir" ;;
            esac
          else
            printf '%s\\000' "nodir $probe_dir"
          fi
        fi
        """

    /// How many NUL-delimited records the script above prints.
    public static let recordCount = 11

    /// `clock` bounds the read; the system clock unless a scenario drives one. `timeout`
    /// is measured on the clock that counts sleep, and each read is handed what is left of
    /// it, so a step of the wall clock neither ends the wait early nor stretches it.
    /// `locationID` names the location in the line the probe logs.
    ///
    /// `checksHelperDirectory` is whether the location runs the helper
    /// (`HelperCleanup.runsHelper`). Only then does the script test the helper's
    /// directory, by running a program it writes there, and it removes again whatever it
    /// had to make for the test: the directory, and any parent it made with it. So the
    /// probe leaves nothing on the server, and the deployment makes the directory it keeps
    /// (docs/design/change-detection.md#deployment). For any other location the script
    /// names the directory and writes nothing.
    public static func run(
        locationID: String, master: any RemoteMaster, checksHelperDirectory: Bool,
        timeout: TimeInterval = 25, clock: any TimeSource = SystemTimeSource()
    ) async -> Result {
        var result = Result()
        let remote = RemoteScript(
            arguments: checksHelperDirectory ? ["check"] : [], body: script)
        let channel: any RemoteExecChannel
        do {
            channel = try await master.openExecChannel(script: remote, readinessDeadline: timeout)
        } catch let error as SSHProcessError {
            // A ForceCommand account answers with a plain sentence or with SFTP framing,
            // and is reported as "no shell access", never as unusable output
            // (docs/design/security.md). Either way the identity is unknown and the
            // SFTP-only rule takes over. That is the one answer here; every other failure
            // to open the channel is the probe not being answered.
            result.failure = "\(error.localizedDescription)"
            if case .noShellAccess = error {} else { result.unanswered = true }
            if error.classification == .channelLimitReached { result.sessionRefused = true }
            return result
        } catch {
            result.failure = "\(error)"
            result.unanswered = true
            return result
        }
        defer { channel.close() }

        result.shellPrefix = String(decoding: channel.prefix, as: UTF8.self)

        var payload = Data()
        let deadline = clock.continuousTime() + timeout
        do {
            while true {
                let remaining = deadline - clock.continuousTime()
                guard remaining > 0 else { break }
                let chunk = try await channel.stream.read(
                    upTo: 16 * 1024, deadline: clock.deadline(after: remaining))
                if chunk.isEmpty { break }
                payload.append(chunk)
                if payload.filter({ $0 == 0 }).count >= recordCount { break }
            }
        } catch {
            result.failure = "the shell did not answer in time"
            result.unanswered = true
            return result
        }

        let records = payload.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        func record(_ index: Int) -> String { index < records.count ? records[index] : "" }

        result.uname = record(0)
        guard records.count >= 4, let uid = UInt32(record(1)), let gid = UInt32(record(2)) else {
            result.failure = "the shell did not answer `id`"
            // Output that stopped short is a channel that went, not an account without
            // `id`: the script prints a record for every value whether or not it is empty.
            result.unanswered = records.count <= recordCount
            return result
        }
        let groups = Set(record(3).split(separator: " ").compactMap { UInt32($0) })
        result.identity = ServerIdentity(uid: uid, gid: gid, supplementaryGroups: groups)
        let name = record(4)
        result.description =
            "uid=\(uid)\(name.isEmpty ? "" : "(\(name))") gid=\(gid) groups=\(groups.sorted().map(String.init).joined(separator: ","))"
        result.home = record(5)
        result.findTakesCmin = record(6) == "yes"
        result.findTakesPrintf = record(7) == "yes"
        result.findFlavour = flavour(fromVersionText: record(8), takesCmin: result.findTakesCmin)
        result.checksumTool = record(9)

        let cache = record(10).split(separator: " ", maxSplits: 1).map(String.init)
        result.helperDirectory = cache.count > 1 ? cache[1] : ""
        switch cache.first ?? "" {
        case "exec":
            result.cacheDirectory = result.helperDirectory
        case "noexec":
            result.cacheNote = "cache directory is noexec"
        case "unchecked":
            result.cacheNote = "not checked: this location does not run the helper"
        case "unwritable", "nodir":
            result.cacheNote = "no writable directory for helper"
        default:
            result.cacheNote = "no writable directory for helper"
        }

        Log.agent.notice(
            "\(locationID, privacy: .public): server probe: \(result.uname, privacy: .public), \(result.description, privacy: .public), find \(result.findFlavour, privacy: .public)"
        )
        return result
    }

    /// GNU `find` prints `find (GNU findutils) 4.x`; busybox prints its own banner and no
    /// `--version` at all. No busybox build has `-cmin`, so "no `--version` and no
    /// `-cmin`" is the busybox signature and everything else without a GNU banner is
    /// treated as BSD.
    public static func flavour(fromVersionText text: String, takesCmin: Bool) -> String {
        let lower = text.lowercased()
        if lower.contains("gnu findutils") { return "gnu" }
        if lower.contains("busybox") { return "busybox" }
        if !takesCmin { return "busybox" }
        return "bsd"
    }
}
