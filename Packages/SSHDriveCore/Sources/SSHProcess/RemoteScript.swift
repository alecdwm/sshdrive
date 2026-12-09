import Foundation

/// A script for an exec channel (docs/design/security.md).
///
/// The command line is constant: every exec channel runs exactly `sh -s`, so nothing from
/// the user, the config or the server ever reaches the account's login shell, which may be
/// bash, zsh, fish or csh, each with its own quoting rules. The script arrives on stdin
/// and is parsed by POSIX `sh`, whose quoting we control: values are embedded
/// single-quoted and passed through `set --` so the commands see them as `"$@"`.
public struct RemoteScript: Sendable, Equatable {
    /// Printed first, so the agent can discard the rc output in front of it.
    public let sentinel: Sentinel
    /// Values the body reads as `"$@"`. A directory named `$(rm -rf ~)` is one of these.
    public let arguments: [String]
    /// POSIX `sh`, and only what a `dash` or busybox `sh` also parses.
    public let body: String
    /// When set, the body is started in the background with `</dev/null` under the
    /// heartbeat wrapper (docs/design/change-detection.md), so nothing we start outlives
    /// the connection.
    public let heartbeat: HeartbeatSettings?
    /// An absolute FIFO path, for the one child that has to be *fed* as well as watched.
    ///
    /// Background children never share the script's stdin (docs/design/security.md):
    /// `find` and the helper are started `</dev/null` so they cannot swallow the
    /// heartbeat lines. The helper is also fed its root set on stdin and exits after 60 s
    /// without a ping (docs/design/change-detection.md). Both cannot be the channel's
    /// stdin, and only one process may read a pipe. So the wrapper stays the only reader
    /// and relays every line it reads into this FIFO, which the child is given as its
    /// stdin. Nothing else uses it, and a server where `mkfifo` fails runs the child
    /// `</dev/null` instead.
    public let stdinRelay: String?

    public struct HeartbeatSettings: Sendable, Equatable {
        /// The agent writes a line this often. Keep it comfortably above one second:
        /// the dash branch's watchdog compares stamp mtimes with `test -nt`, which reads
        /// whole seconds, so a heartbeat landing in the same second as the previous tick
        /// reads as a miss.
        public var intervalSeconds: Int
        /// Silence for this long, or EOF, kills the child.
        public var timeoutSeconds: Int
        public init(intervalSeconds: Int = 15, timeoutSeconds: Int = 60) {
            self.intervalSeconds = intervalSeconds
            self.timeoutSeconds = timeoutSeconds
        }
        public static let standard = HeartbeatSettings()
    }

    public init(sentinel: Sentinel = Sentinel(), arguments: [String] = [],
                body: String, heartbeat: HeartbeatSettings? = nil, stdinRelay: String? = nil) {
        self.sentinel = sentinel
        self.arguments = arguments
        self.body = body
        self.heartbeat = heartbeat
        self.stdinRelay = stdinRelay
    }

    /// The shell variable the wrapper sets to 1 when the relay FIFO exists. A body that
    /// asks for a relay reads it to decide whether to offer the child a stdin at all.
    public static let relayFlagVariable = "__sd_haverelay"

    /// One heartbeat line. The content is ignored; only its arrival matters.
    public static let heartbeatLine = Data(".\n".utf8)

    /// The bytes written to the channel's stdin.
    ///
    /// The whole script is one brace group ending in an `exit`. That is not decoration:
    /// `sh -s` reads its script from the same stdin the heartbeat lines arrive on, and
    /// dash reads that stdin in blocks. Left as a flat sequence of commands, a
    /// script longer than dash's read block has its tail still sitting in the pipe when
    /// the wrapper's reader starts consuming stdin - the reader eats the rest of the
    /// script, and dash then reads a heartbeat line as a command. `.` is a POSIX *special*
    /// builtin, so `.` with no argument ends a non-interactive shell on the spot, and the
    /// channel dies about ten seconds in. A compound command must be parsed in full before
    /// any of it runs, so the group forces dash to read the script to its end first, and
    /// the `exit` inside it stops the shell ever reading stdin as script again. Measured
    /// against `deb`, 2026-09-04.
    public var text: String {
        var lines: [String] = []
        // The sentinel first, in its own printf so the NUL cannot swallow a leading hex
        // digit through printf's `\0ddd` octal escape.
        lines.append("printf '%s' \(ShellQuoting.singleQuoted(sentinel.hex)); printf '\\000'")
        if !arguments.isEmpty {
            lines.append("set -- " + arguments.map(ShellQuoting.singleQuoted).joined(separator: " "))
        }
        if let heartbeat {
            lines.append(contentsOf: wrapper(heartbeat))
        } else {
            lines.append(body)
            lines.append("exit $?")
        }
        return "{\n" + lines.joined(separator: "\n") + "\n}\n"
    }

    public var data: Data { Data(text.utf8) }

    /// The heartbeat wrapper (docs/design/change-detection.md): start the child in the
    /// background with its stdin from `/dev/null`, so it cannot swallow the heartbeat
    /// lines, then read stdin; when no line has arrived for the timeout, stdin hits EOF,
    /// or the child has exited, kill what is left and exit.
    ///
    /// The child is checked with `kill -0` once per heartbeat: after every line in the
    /// `read -t` branch, after every tick in the watchdog. Without it the wrapper outlives
    /// a child that exited early - a sweep that could not `cd` to its root, a helper that
    /// crashed - and holds the channel open for as long as the agent keeps writing
    /// heartbeats, so the agent waits out its whole deadline for output that is never
    /// coming. A zombie still answers `kill -0`, so the check relies on the shell having
    /// reaped the child: bash, zsh and busybox ash have by the time the next line is read,
    /// dash by the time the watchdog's `sleep` returns (SQ-087: dash 0.5.12, bash 5.2.21
    /// and 3.2.57, zsh 5.9, busybox 1.36.1). That holds for a shell started with SIGCHLD
    /// unblocked, as sshd starts a session; where one keeps the zombie the wrapper ends
    /// on EOF or silence, as it would without the check.
    ///
    /// SIGPIPE is ignored once the child has started. A line relayed into the child's
    /// FIFO can find no reader - the child exited after its check, or has exited and is
    /// not yet reaped - and the signal's default action ends the wrapper on that write,
    /// before its kill, and in busybox ash and zsh before its cleanup trap as well.
    /// Ignored, the write fails and the next heartbeat's check ends the wrapper the
    /// ordinary way (SQ-088).
    ///
    /// Two branches because `read -t` exists in bash, zsh, ksh and busybox and not in
    /// dash. Which one is taken is decided by the script itself rather than by the probe,
    /// with a subshell so a `read: Illegal option -t` cannot take the shell down; the
    /// probe still records the answer for `status`.
    ///
    /// The kill is a TERM to the process group this shell leads, with TERM ignored first
    /// so the wrapper survives to send the KILL. OpenSSH's sshd puts the session in a
    /// session and process group of its own, led by the login shell, and a login shell
    /// that replaces itself with `sh -s` leaves this shell leading it. There the kill
    /// reaches the child and everything it started - a `( sleep 300 & )` included - and
    /// nothing outside the session. Signalling only `$!` would leave the child's own
    /// background children alive, which is the case this wrapper exists for.
    ///
    /// **The group is named `-$$`, never `0`.** `kill … 0` means "whatever process group
    /// I happen to be in", and not every SSH server gives a session one of its own:
    /// Tailscale SSH runs every session in `tailscaled`'s process group, shared with
    /// every other session of every other client. There `kill -TERM 0` kills the
    /// account's other sessions and the connection carrying them, and the helper's exec
    /// channel exits 255 fifteen seconds after `ready` (measured on `ts-ssh`,
    /// 2026-09-08). `-$$` names *the group this shell leads*: identical to `0` where it
    /// leads the session's group, and `ESRCH` where it leads none - under Tailscale SSH,
    /// and behind a login shell that forks `sh -s`, as dash, tcsh and fish do (SQ-089) -
    /// because a process group's id is the pid of its leader. The child and its direct
    /// children are signalled by pid either way, so the tier 2 guarantee - the helper
    /// never outlives the connection - holds on every kind of server.
    ///
    /// Where this shell leads the group, the last `kill -KILL -$$` ends the wrapper too,
    /// before its `exit 0`, and `ssh` reports a remote command killed by a signal as 255
    /// with nothing on stderr (SQ-011, SQ-089). The stamp, the mark and the relay are
    /// removed just before it, since a `SIGKILL` runs no `EXIT` trap. The agent reads
    /// nothing into the status (docs/design/change-detection.md).
    private func wrapper(_ settings: HeartbeatSettings) -> [String] {
        let ticks = max(1, settings.timeoutSeconds / max(1, settings.intervalSeconds))
        // Deliberately unquoted: `${TMPDIR:-/tmp}` and `$$` are meant to expand, and the
        // only other part is our own hex. Quoting it turned the path into a literal
        // `${TMPDIR:-/tmp}/…`, and a redirection failure on `:` - a POSIX *special*
        // builtin - makes a non-interactive `dash` exit on the spot, which took the
        // whole wrapper down and leaves the child running (measured 2026-09-04).
        let stamp = "${TMPDIR:-/tmp}/sshdrive-hb-\(sentinel.short).$$"
        let fallback = "/tmp/sshdrive-hb-\(sentinel.short).$$"
        var lines: [String] = [
            "__sd_stamp=\(stamp)",
            // `touch`, never `: >`, for the same reason: a plain utility's failure is a
            // status, a special builtin's is the end of the shell.
            "touch \"$__sd_stamp\" 2>/dev/null || __sd_stamp=\(fallback)",
            "touch \"$__sd_stamp\" 2>/dev/null || true",
            "__sd_mark=\"$__sd_stamp.m\"",
            "trap 'rm -f \"$__sd_stamp\" \"$__sd_mark\" \"$__sd_relay\" 2>/dev/null' EXIT",
        ]
        lines += relaySetup()
        lines += [
            "{",
            // Every subshell inherits that EXIT trap and runs it when *it* exits. Without
            // clearing it here and below, the one-second `read -t` probe deletes the stamp
            // the moment it finishes, the watchdog sees it gone on its first tick and
            // kills the child about five seconds in - the wrapper killing its own healthy
            // child, which looks exactly like the failure it exists to prevent. Measured
            // against `deb`, 2026-09-04.
            "trap - EXIT",
            body,
            stdinRelay == nil
                ? "} </dev/null &"
                : "} <\"$__sd_stdin\" &",
            "__sd_child=$!",
            // SIGPIPE is ignored from here on and not before: the child is already forked
            // and keeps the default, and what the wrapper forks from now on inherits the
            // ignore in dash, bash and busybox ash - dash's heartbeat reader, which does
            // the relaying in that branch, among them (SQ-088).
            "trap '' PIPE",
        ]
        lines += relayOpen()
        lines += [
            "__sd_reader=",
            "__sd_readt=0",
            "if ( trap - EXIT; exec 2>/dev/null; read -t 1 __sd_probe </dev/null; [ $? -le 1 ] ); then __sd_readt=1; fi",
            "if [ \"$__sd_readt\" = 1 ]; then",
            // `relayWrite` already ends in its own `;`, so there is none after it here:
            // `…>&8 2>/dev/null;; done` is a syntax error and the channel dies on the
            // spot with `Syntax error: ";;" unexpected` (measured on `deb`, 2026-09-05).
            // The child is checked before the relay write, so a child known to be gone is
            // never written to; one that goes after the check makes the write fail
            // (SIGPIPE is ignored above), and the next line's check ends the loop.
            "  while :; do IFS= read -r -t \(settings.timeoutSeconds) __sd_line || break; kill -0 \"$__sd_child\" 2>/dev/null || break; \(relayWrite) done",
            "else",
            // The heartbeat reader has to be handed the channel's stdin on a descriptor
            // of its own. With job control off - which it always is for a script on stdin
            // - a background child's fd 0 is replaced by /dev/null, and `<&0` on the
            // child cannot recover it: the shell replaces fd 0 in the forked child and
            // only then applies the command's redirections, so `<&0` duplicates
            // /dev/null. The reader then sees EOF at once, deletes the stamp, and the
            // watchdog kills a perfectly healthy child on its first tick - the wrapper
            // killing the thing it exists to protect. Duplicating stdin in the *parent*
            // is what survives the fork. Measured against `deb`, 2026-09-04.
            "  exec 7<&0",
            "  ( trap - EXIT; while IFS= read -r __sd_line; do touch \"$__sd_stamp\" 2>/dev/null; \(relayWrite) done <&7; rm -f \"$__sd_stamp\" ) &",
            "  __sd_reader=$!",
            "  __sd_misses=0",
            "  while :; do",
            "    sleep \(settings.intervalSeconds)",
            "    [ -e \"$__sd_stamp\" ] || break",
            "    kill -0 \"$__sd_child\" 2>/dev/null || break",
            "    if [ ! -e \"$__sd_mark\" ] || [ \"$__sd_stamp\" -nt \"$__sd_mark\" ]; then",
            "      __sd_misses=0",
            "    else",
            "      __sd_misses=$((__sd_misses + 1))",
            "      [ \"$__sd_misses\" -ge \(ticks) ] && break",
            "    fi",
            "    touch \"$__sd_mark\" 2>/dev/null",
            "  done",
            "fi",
            "trap '' TERM",
            stdinRelay == nil ? "" : "exec 8>&- 2>/dev/null",
            "kill -TERM \"$__sd_child\" 2>/dev/null",
            // The child's own children, for a wrapper that leads no process group, where
            // the group kill below is an `ESRCH` (SQ-010, SQ-089). Best effort by design:
            // `pkill` is absent on some servers, and the one child that must never be
            // left behind - the helper - is `exec`ed, so it *is* `$__sd_child`.
            "pkill -TERM -P \"$__sd_child\" 2>/dev/null || true",
            // The watchdog's heartbeat reader, by pid for the same reason. It holds the
            // channel's stdout, and while it lives the channel does not close.
            "[ -n \"$__sd_reader\" ] && kill -TERM \"$__sd_reader\" 2>/dev/null",
            "kill -TERM -$$ 2>/dev/null",
            "sleep 2",
            "rm -f \"$__sd_stamp\" \"$__sd_mark\" \"$__sd_relay\" 2>/dev/null",
            "kill -KILL \"$__sd_child\" 2>/dev/null",
            "pkill -KILL -P \"$__sd_child\" 2>/dev/null || true",
            "kill -KILL -$$ 2>/dev/null",
            "exit 0",
        ]
        return lines.filter { !$0.isEmpty }
    }

    /// Makes the relay FIFO, or records that it could not be made. `$__sd_relay` is always
    /// defined so the cleanup trap can name it unconditionally.
    private func relaySetup() -> [String] {
        guard let stdinRelay else { return ["__sd_relay=", "\(RemoteScript.relayFlagVariable)=0"] }
        return [
            "__sd_relay=\(ShellQuoting.singleQuoted(stdinRelay))",
            "rm -f \"$__sd_relay\" 2>/dev/null",
            "\(RemoteScript.relayFlagVariable)=0",
            "__sd_stdin=/dev/null",
            // A server whose helper directory cannot hold a FIFO - some NAS filesystems,
            // and any of them mounted oddly - is not a failure: the child then runs with
            // no stdin at all and the wrapper is its only kill switch, which is what
            // every other remote command gets (docs/design/security.md).
            "if mkfifo \"$__sd_relay\" 2>/dev/null; then",
            "  \(RemoteScript.relayFlagVariable)=1",
            "  __sd_stdin=\"$__sd_relay\"",
            "fi",
        ]
    }

    /// Opens the write end *after* the child has been started with the read end. Both
    /// opens block until the other side appears, which is the rendezvous; doing it in the
    /// other order would deadlock the wrapper against a child that never starts.
    private func relayOpen() -> [String] {
        guard stdinRelay != nil else { return [] }
        return [
            "if [ \"$\(RemoteScript.relayFlagVariable)\" = 1 ]; then exec 8>\"$__sd_relay\" 2>/dev/null; fi"
        ]
    }

    /// One relayed line, written only when there is somewhere to write it.
    private var relayWrite: String {
        guard stdinRelay != nil else { return "" }
        return "[ \"$\(RemoteScript.relayFlagVariable)\" = 1 ] && printf '%s\\n' \"$__sd_line\" >&8 2>/dev/null;"
    }
}
