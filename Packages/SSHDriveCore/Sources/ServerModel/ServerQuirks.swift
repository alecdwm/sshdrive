import Foundation

/// A row of `docs/quirks/servers.md`, by its anchor.
///
/// The catalog is the source of the rules; this type is how a rule in `ServerModel` and an
/// assertion in `Tests/ServerModelTests` cite the row they defend. Anchors are **stable
/// for ever** (`docs/quirks/README.md`): never reused for another behaviour, and a
/// behaviour that stops being true keeps its row and gains a measurement saying so.
public struct ServerQuirkID: Sendable, Hashable, CustomStringConvertible,
    ExpressibleByStringLiteral
{
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

/// The rows of `docs/quirks/servers.md` that `ServerModel` implements, each constant's
/// value the row's anchor, with the behaviour in a line beside each so a reader of the
/// model never has to leave it.
///
/// This is not a second source of truth: the Markdown catalog records the measurement and
/// this enum only names the row. `ServerQuirks.implemented` is what
/// `ServerProfileScenarios` checks against the Markdown file, so a row that loses its
/// rule here is a test failure rather than a silent gap.
public enum ServerQuirks {

    // MARK: find and the sweep

    /// No busybox has `find -cmin`.
    public static let noBusyboxCmin: ServerQuirkID = "no-busybox-cmin"
    /// busybox `find --version` prints an error and **exits 0**.
    public static let busyboxFindVersionExitsZero: ServerQuirkID = "busybox-find-version-exits-zero"
    /// busybox `find` has no `-printf` (`find: unrecognized: -printf`, rc 1).
    public static let noBusyboxPrintf: ServerQuirkID = "no-busybox-printf"
    /// A busybox `-cmin` fails the whole sweep rather than losing a field.
    public static let busyboxCminFailsTheSweep: ServerQuirkID = "busybox-cmin-fails-the-sweep"
    /// `-mmin`, the fallback where `-cmin` is missing, misses a ctime-only change.
    public static let mminMissesCtimeOnly: ServerQuirkID = "mmin-misses-ctime-only"
    /// The time test and `-printf` each cost a `stat` per entry.
    public static let findTimeTestCostsAStat: ServerQuirkID = "find-time-test-costs-a-stat"
    /// `find` has no portable `--`; every root is spelled `./name`.
    public static let findHasNoPortableDashDash: ServerQuirkID = "find-has-no-portable-dash-dash"
    /// A container cannot have its clock skewed, so `clockOffset` is model-only coverage.
    public static let containersShareTheHostClock: ServerQuirkID = "containers-share-the-host-clock"
    /// A root whose bytes are not valid UTF-8 cannot travel through `set --` at all, so it
    /// is left out of the `find` argv and listed at tier 0 in the same cycle.
    /// `FakeSFTPServer.putRawName` is what lets such a name exist in the model at all.
    public static let nonUTF8RootCannotReachFind: ServerQuirkID = "non-utf8-root-cannot-reach-find"

    // MARK: process lifetime and teardown

    /// A bare background process survives an abrupt client kill.
    public static let backgroundChildSurvivesAKill: ServerQuirkID = "background-child-survives-a-kill"
    /// `ClientAliveInterval` does not reap such a background process either.
    public static let clientAliveDoesNotReap: ServerQuirkID = "client-alive-does-not-reap"
    /// Tailscale SSH puts every session in `tailscaled`'s process group.
    public static let tailscaleSharesTheProcessGroup: ServerQuirkID = "tailscale-shares-the-process-group"
    /// A remote command killed by a signal makes `ssh` exit 255 with nothing on stderr.
    public static let signalKillIs255WithNoStderr: ServerQuirkID = "signal-kill-is-255-with-no-stderr"
    /// OpenSSH gives each session a process group of its own.
    public static let opensshGivesASessionItsOwnGroup: ServerQuirkID = "openssh-gives-a-session-its-own-group"
    /// A heartbeat wrapper that leads its process group takes itself down with its last
    /// `kill -KILL -$$`, and the client sees 255 with nothing on stderr; one that leads no
    /// group reaches its `exit 0`.
    public static let wrapperKillsItselfWhereItLeadsItsGroup: ServerQuirkID = "wrapper-kills-itself-where-it-leads-its-group"
    /// Writing over a running executable fails `ETXTBSY` on Linux; macOS allows it, and the
    /// truncation kills the process running from the file.
    public static let etxtbsyOverARunningBinary: ServerQuirkID = "write-over-a-running-executable"
    /// `mkdir`'s attributes go through the server's umask.
    public static let mkdirGoesThroughTheUmask: ServerQuirkID = "mkdir-goes-through-the-umask"
    /// The wrapper's `EXIT` trap does not run when it is `SIGKILL`ed; the FIFO is left.
    public static let killedWrapperLeavesItsFIFO: ServerQuirkID = "killed-wrapper-leaves-its-fifo"
    /// A `kill -9` of the client leaves no helper on the server within 10 s.
    public static let helperDiesWithTheRelay: ServerQuirkID = "helper-dies-with-the-relay"
    /// One static binary runs on both glibc and musl and self-reports the same digest.
    public static let oneStaticBinaryOnGlibcAndMusl: ServerQuirkID = "one-static-binary-on-glibc-and-musl"
    /// A server may have neither `sha256sum` nor `shasum`, and a hash the build embeds in
    /// a binary cannot be the hash of that binary: `--version` digests its own executable.
    public static let versionDigestsItsOwnExecutable: ServerQuirkID = "version-digests-its-own-executable"
    /// kqueue says only that a watched directory changed, and one the account cannot read
    /// in full cannot be listed or searched; inotify names each entry. `sftp-server` will
    /// not open a directory without read permission, and lists one without search
    /// permission as empty.
    public static let aDirectoryTheAccountCannotRead: ServerQuirkID = "a-directory-the-account-cannot-read"

    // MARK: shells and remote scripts

    /// A `ForceCommand internal-sftp` account may answer with a plain sentence.
    public static let forceCommandAnswersPlainText: ServerQuirkID = "force-command-answers-plain-text"
    /// An external `sftp-server` behind a noisy rc file corrupts the `VERSION` reply.
    public static let noisyRCBreaksTheExternalSFTPServer: ServerQuirkID = "noisy-rc-breaks-the-external-sftp-server"
    /// rc files print on non-interactive startup, in every shell shape.
    public static let rcFilesPrintNonInteractively: ServerQuirkID = "rc-files-print-non-interactively"
    /// An rc file can leave a background child holding stdout, so EOF never arrives.
    public static let backgroundChildHoldsStdout: ServerQuirkID = "background-child-holds-stdout"
    /// Debian's `/bin/sh` is dash, which has no `read -t`.
    public static let debianShIsDash: ServerQuirkID = "debian-sh-is-dash"
    /// dash answers `;;` with a syntax error and the channel dies.
    public static let dashRejectsDoubleSemicolon: ServerQuirkID = "dash-rejects-double-semicolon"
    /// `.` with no argument is a special builtin whose failure ends the shell.
    public static let dotIsASpecialBuiltin: ServerQuirkID = "dot-is-a-special-builtin"
    /// `printf "\\0<sentinel>"` eats the octal digits after the NUL.
    public static let printfEatsTheSentinelsFirstBytes: ServerQuirkID = "printf-eats-the-sentinels-first-bytes"
    /// Weird directory names work as sweep roots under the `set --` quoting rule.
    public static let weirdNamesSurviveTheQuotingRule: ServerQuirkID = "weird-names-survive-the-quoting-rule"

    // MARK: SFTP

    /// Go `pkg/sftp` advertises exactly three extensions; that fingerprint identifies it.
    public static let goPkgSFTPAdvertisesThree: ServerQuirkID = "go-pkg-sftp-advertises-three"
    /// OpenSSH's own `sftp-server` advertises the eleven-name set.
    public static let opensshAdvertisesTheFullSet: ServerQuirkID = "openssh-advertises-the-full-set"
    /// Alpine's `internal-sftp` offers the same set as the external server.
    public static let internalSFTPMatchesTheExternal: ServerQuirkID = "internal-sftp-matches-the-external"
    /// `limits@openssh.com` sizes the request, not the window.
    public static let limitsSizesTheRequest: ServerQuirkID = "limits-sizes-the-request"
    /// SFTP v3 carries nine status codes and no errno.
    public static let nineStatusCodesAndNoErrno: ServerQuirkID = "nine-status-codes-and-no-errno"
    /// OpenSSH's `SSH2_FXP_SYMLINK` takes its two paths in the opposite order.
    public static let symlinkArgumentsAreReversed: ServerQuirkID = "symlink-arguments-are-reversed"
    /// SFTP `opendir` follows a symlink.
    public static let opendirFollowsASymlink: ServerQuirkID = "opendir-follows-a-symlink"
    /// `readdir` carries attributes but no link target.
    public static let readdirCarriesNoLinkTarget: ServerQuirkID = "readdir-carries-no-link-target"
    /// A plain `rename` may refuse an existing name or may overwrite it.
    public static let renameSemanticsVary: ServerQuirkID = "rename-semantics-vary"

    // MARK: the OpenSSH client

    /// `ssh` ends every stderr log line with CRLF.
    public static let stderrLinesEndCRLF: ServerQuirkID = "stderr-lines-end-crlf"
    /// `remote software version` is printed only at DEBUG1 and above.
    public static let remoteVersionOnlyAtDebug1: ServerQuirkID = "remote-version-only-at-debug-1"
    /// A mux client never speaks to the server.
    public static let muxClientNeverSeesTheServer: ServerQuirkID = "mux-client-never-sees-the-server"
    /// `ProxyJump=none` written before `ProxyCommand` discards the ProxyCommand (10.2p1).
    public static let proxyJumpNoneBeforeProxyCommandWins: ServerQuirkID = "proxy-jump-none-before-proxy-command-wins"
    /// `ssh` percent-expands a `ProxyCommand` before `/bin/sh` sees it.
    public static let proxyCommandIsPercentExpanded: ServerQuirkID = "proxy-command-is-percent-expanded"
    /// `ControlMaster=no` alone still attaches to the config's socket.
    public static let hopNeedsControlPathNone: ServerQuirkID = "hop-needs-control-path-none"
    /// With `ControlPersist` set, `ssh` forks away.
    public static let controlPersistForksAway: ServerQuirkID = "control-persist-forks-away"
    /// A mux client with no socket opens a second unsupervised connection.
    public static let muxClientNeedsBatchModeAndAFalseProxy: ServerQuirkID = "mux-client-needs-batch-mode-and-a-false-proxy"
    /// A restarted location can hold two masters, the second with no socket at all.
    public static let secondMasterRunsWithoutASocket: ServerQuirkID = "second-master-runs-without-a-socket"
    /// An unlinked socket cannot be reached by `-O exit` at all.
    public static let unlinkedSocketNeedsThePID: ServerQuirkID = "unlinked-socket-needs-the-pid"
    /// `$TMPDIR` is shared: a `sshdrive-*` name there is not necessarily ours, so every
    /// candidate for the orphan sweep is `lstat`ed for `S_IFSOCK`.
    public static let sweepCandidatesMustBeSockets: ServerQuirkID = "sweep-candidates-must-be-sockets"
    /// `pgrep` counts zombies, so liveness is read from the process **state**.
    public static let zombiesAreCountedByPgrep: ServerQuirkID = "zombies-are-counted-by-pgrep"
    /// The host-key question reaches askpass with `SSH_ASKPASS_PROMPT` unset.
    public static let hostKeyQuestionHasNoHint: ServerQuirkID = "host-key-question-has-no-hint"
    /// `Enter passphrase for key '%.100s': ` truncates.
    public static let passphrasePromptTruncates: ServerQuirkID = "passphrase-prompt-truncates"
    /// stderr distinguishes no key-agent state.
    public static let stderrHidesTheKeyAgentState: ServerQuirkID = "stderr-hides-the-key-agent-state"
    /// `MaxSessions 2` leaves exactly one spare channel.
    public static let maxSessionsTwoLeavesOneSpare: ServerQuirkID = "max-sessions-two-leaves-one-spare"
    /// A channel is proved open only by completing the SFTP handshake on it.
    public static let aChannelIsProvedByItsHandshake: ServerQuirkID = "a-channel-is-proved-by-its-handshake"
    /// A channel open that failed because the master died is not a refusal.
    public static let aDeadMasterIsNotARefusal: ServerQuirkID = "a-dead-master-is-not-a-refusal"

    // MARK: auth shapes

    /// The prompt strings are exact, trailing spaces included.
    public static let promptStringsAreExact: ServerQuirkID = "prompt-strings-are-exact"
    /// Tailscale SSH authenticates with the `none` method.
    public static let tailscaleAuthenticatesWithNone: ServerQuirkID = "tailscale-authenticates-with-none"
    /// A keyboard-interactive password reaches askpass as `(<user>@<host>) Password: `.
    public static let keyboardInteractivePromptShape: ServerQuirkID = "keyboard-interactive-prompt-shape"
    /// Two hops are told apart by the argv of the asking `ssh`, never by the prompt.
    public static let hopsAreToldApartByArgv: ServerQuirkID = "hops-are-told-apart-by-argv"
    /// A server can accept both a key and a password for the same account.
    public static let keyAndPasswordTogether: ServerQuirkID = "key-and-password-together"

    // MARK: the box the tests run on

    /// APFS refuses a filename whose bytes are not valid UTF-8 (`mkdir` answers `EILSEQ`).
    public static let apfsRefusesNonUTF8Names: ServerQuirkID = "apfs-refuses-non-utf8-names"
    /// macOS's `/usr/bin/find` is BSD, not GNU findutils: `-cmin` yes, `-printf` no.
    public static let macOSFindIsBSD: ServerQuirkID = "macos-find-is-bsd"
    /// XNU takes `p_comm` from the interpreter binary, and a copy of a system shell is
    /// killed by a launch constraint, so a script stub can never be named `ssh` there.
    public static let processNameComesFromTheInterpreter: ServerQuirkID = "process-name-comes-from-the-interpreter"
    /// macOS's `/etc/zprofile` runs `path_helper`, which rewrites `PATH` after zsh has
    /// read `$ZDOTDIR/.zshenv`.
    public static let pathHelperRewritesTheZshPATH: ServerQuirkID = "path-helper-rewrites-the-zsh-path"
    /// A shell prints a job-status report when a foreground child dies by a signal, and
    /// dash writes it to the command's redirected stderr rather than to its own.
    public static let shellsReportASignalledChild: ServerQuirkID = "shells-report-a-signalled-child"
    /// `PATH_MAX` is 1024 on macOS and `sun_path` holds 104 bytes.
    public static let hostPathLimits: ServerQuirkID = "host-path-limits"
    /// A test child inherits an ignored `SIGINT` on Darwin and an ignored `SIGPIPE`
    /// everywhere, so neither of the two silent signals can kill a shell from a scenario.
    public static let inheritedIgnoredSignals: ServerQuirkID = "inherited-ignored-signals"

    /// Every id above, in the order a reader of `docs/quirks/servers.md` meets it.
    public static let implemented: [ServerQuirkID] = [
        noBusyboxCmin, busyboxFindVersionExitsZero, noBusyboxPrintf, busyboxCminFailsTheSweep,
        mminMissesCtimeOnly, findTimeTestCostsAStat, findHasNoPortableDashDash,
        containersShareTheHostClock, nonUTF8RootCannotReachFind,
        backgroundChildSurvivesAKill, clientAliveDoesNotReap, tailscaleSharesTheProcessGroup,
        signalKillIs255WithNoStderr, opensshGivesASessionItsOwnGroup,
        wrapperKillsItselfWhereItLeadsItsGroup, etxtbsyOverARunningBinary,
        mkdirGoesThroughTheUmask, killedWrapperLeavesItsFIFO, helperDiesWithTheRelay,
        oneStaticBinaryOnGlibcAndMusl, versionDigestsItsOwnExecutable,
        aDirectoryTheAccountCannotRead,
        forceCommandAnswersPlainText, noisyRCBreaksTheExternalSFTPServer,
        rcFilesPrintNonInteractively, backgroundChildHoldsStdout, debianShIsDash,
        dashRejectsDoubleSemicolon, dotIsASpecialBuiltin, printfEatsTheSentinelsFirstBytes,
        weirdNamesSurviveTheQuotingRule,
        goPkgSFTPAdvertisesThree, opensshAdvertisesTheFullSet, internalSFTPMatchesTheExternal,
        limitsSizesTheRequest, nineStatusCodesAndNoErrno, symlinkArgumentsAreReversed,
        opendirFollowsASymlink, readdirCarriesNoLinkTarget, renameSemanticsVary,
        stderrLinesEndCRLF, remoteVersionOnlyAtDebug1, muxClientNeverSeesTheServer,
        proxyJumpNoneBeforeProxyCommandWins, proxyCommandIsPercentExpanded,
        hopNeedsControlPathNone, controlPersistForksAway,
        muxClientNeedsBatchModeAndAFalseProxy, secondMasterRunsWithoutASocket,
        unlinkedSocketNeedsThePID, sweepCandidatesMustBeSockets, zombiesAreCountedByPgrep,
        hostKeyQuestionHasNoHint, passphrasePromptTruncates,
        stderrHidesTheKeyAgentState, maxSessionsTwoLeavesOneSpare,
        aChannelIsProvedByItsHandshake, aDeadMasterIsNotARefusal,
        promptStringsAreExact, tailscaleAuthenticatesWithNone, keyboardInteractivePromptShape,
        hopsAreToldApartByArgv, keyAndPasswordTogether,
        apfsRefusesNonUTF8Names, macOSFindIsBSD, processNameComesFromTheInterpreter,
        pathHelperRewritesTheZshPATH, shellsReportASignalledChild, hostPathLimits,
        inheritedIgnoredSignals,
    ]
}
