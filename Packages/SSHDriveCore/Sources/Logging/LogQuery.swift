import Foundation

/// The `sshdrive logs` query (docs/design/cli.md).
///
/// `logs` reads our subsystem's unified log through `/usr/bin/log show` and `log stream`
/// with a subsystem predicate. `OSLogStore(scope: .system)` needs an entitlement a
/// standard user's process does not have, so the CLI shells out to `/usr/bin/log` and
/// lets it do the reading.
///
/// Two things make the predicate more than `subsystem == …`:
///
/// - **fileproviderd is half the story.** Everything the *system* decides about a domain
///   - the enumerations it asks for, the items it refuses, `FP -2011`, the disconnection
///   states - is logged by `fileproviderd`, under Apple's own subsystem, and never
///   reaches ours. Diagnosing anything on the File Provider path means reading the two
///   side by side, so `logs` reads them side by side too. The filter for those
///   lines is our own bundle identifier, which fileproviderd prints because it is the
///   provider's. It is **not** narrowed by location, and cannot be: fileproviderd
///   obfuscates domain identifiers in its messages (`uuid:63...0B`, `domain: 1{34}1
///   (n{1}s)`), so a predicate naming the UUID matches none of its 500-odd lines while
///   the provider identifier matches all of them (measured 2026-09-05). Naming a location
///   therefore narrows our half and leaves the system's whole.
/// - **A location is named by its UUID.** Every line of ours about a location, the
///   agent's and the extension's alike, carries it
///   (`Log.agent.notice("\(location.id, privacy: .public): …")`, `N14`), and a few that
///   are addressed to a person carry the display name beside it. The display name is not
///   a needle of its own: `CONTAINS[c]` finds it inside other words, and a one-letter
///   nickname is in nearly every line. It is matched only inside the one line that named
///   a location by its display name alone before 0.1.19, the extension's start line
///   (`legacyStartLine`), so a query still finds those for as long as the log keeps
///   them. Lines about the agent as a whole - its start and exit, the login item, sleep
///   and wake, the network path, `doctor` - name no location and are left to the unnamed
///   query.
///
/// Everything here is a pure string builder so the predicate can be tested without a Mac.
public enum LogQuery {

    /// `Log.subsystem`, which is also the app's bundle identifier
    /// (docs/design/components.md). The two being the same string is what lets one
    /// constant serve as both our subsystem filter and the needle in fileproviderd's
    /// messages.
    public static let subsystem = Log.subsystem

    /// The process whose lines carry the system's own view of our domains.
    public static let systemProcess = "fileproviderd"

    /// The predicate handed to `log show --predicate` / `log stream --predicate`.
    ///
    /// - Parameters:
    ///   - domainIdentifier: the location's UUID, which is also its File Provider domain
    ///     identifier (docs/design/locations.md). `nil` means every location.
    ///   - displayName: the location's display name, matched only inside the extension's
    ///     start line from before 0.1.19 (`legacyStartLine`).
    public static func predicate(domainIdentifier: String? = nil, displayName: String? = nil)
        -> String
    {
        let ours = "subsystem == \(quote(subsystem))"
        let system = "process == \(quote(systemProcess))"

        guard let domainIdentifier, !domainIdentifier.isEmpty else {
            // Unfiltered: all of ours, plus the fileproviderd lines that name us at all.
            return "(\(ours)) OR (\(system) AND eventMessage CONTAINS \(quote(subsystem)))"
        }

        let oursFiltered = needles(domainIdentifier: domainIdentifier, displayName: displayName)
            .map { "eventMessage CONTAINS[c] \(quote($0))" }
            .joined(separator: " OR ")
        // The system half stays unfiltered: fileproviderd never prints the domain
        // identifier in the clear, so narrowing it would drop all of it.
        return "(\(ours) AND (\(oursFiltered)))"
            + " OR (\(system) AND eventMessage CONTAINS \(quote(subsystem)))"
    }

    /// The strings a named query looks for in our own lines: the identifier and, when
    /// there is a display name that differs from it, the extension's start line from
    /// before 0.1.19 with that name in it.
    public static func needles(domainIdentifier: String, displayName: String? = nil) -> [String] {
        var needles = [domainIdentifier]
        if let displayName, !displayName.isEmpty, displayName != domainIdentifier {
            needles.append(legacyStartLine(displayName))
        }
        return needles
    }

    /// What an extension instance logged as it started before 0.1.19: the one line of ours
    /// that named a location by its display name and nothing else. Every other line from
    /// then that is about a location carries its UUID or names no location at all.
    static func legacyStartLine(_ displayName: String) -> String {
        "extension instance for \(displayName) started"
    }

    /// Whether the named query shows a line of ours: what `eventMessage CONTAINS[c]` answers
    /// for one of the needles, so a scenario can hold the lines it captured to the
    /// predicate without `log show` (`N14`). `[c]` folds case and nothing else.
    public static func shows(
        _ message: String, domainIdentifier: String, displayName: String? = nil
    ) -> Bool {
        needles(domainIdentifier: domainIdentifier, displayName: displayName).contains {
            message.range(of: $0, options: .caseInsensitive) != nil
        }
    }

    /// `/usr/bin/log`, by absolute path. `zsh` has a `log` builtin that shadows it and
    /// answers `zsh:log:1: too many arguments` (measured 2026-09-04), so
    /// nothing here ever spells the bare name.
    public static let executable = "/usr/bin/log"

    /// `log show`. `--info` is not optional: `Log.agent.info` and `Log.ssh.info` carry
    /// most of the transport's detail and `log show` hides the info level unless asked.
    public static func showArguments(
        domainIdentifier: String? = nil, displayName: String? = nil,
        last: String = "1h", debug: Bool = false
    ) -> [String] {
        var argv = [executable, "show", "--style", "compact", "--info"]
        if debug { argv.append("--debug") }
        argv += ["--last", last]
        argv += ["--predicate", predicate(domainIdentifier: domainIdentifier, displayName: displayName)]
        return argv
    }

    /// `log stream`, which is `--follow`. It has no `--last`: a stream starts now.
    public static func streamArguments(
        domainIdentifier: String? = nil, displayName: String? = nil, debug: Bool = false
    ) -> [String] {
        var argv = [executable, "stream", "--style", "compact", "--info"]
        if debug { argv.append("--debug") }
        argv += ["--predicate", predicate(domainIdentifier: domainIdentifier, displayName: displayName)]
        return argv
    }

    /// `argv` as one line a POSIX shell reads back into the same words: what
    /// `logs --print-command` prints. The predicate is full of NSPredicate's own single
    /// quotes, so each word that needs quoting is single-quoted with every `'` inside it
    /// written `'\''`.
    public static func commandLine(_ argv: [String]) -> String {
        argv.map(shellWord).joined(separator: " ")
    }

    static func shellWord(_ word: String) -> String {
        let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_./=:@%+,")
        if !word.isEmpty, word.allSatisfy(plain.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// NSPredicate string quoting: single quotes, with a backslash before a quote or a
    /// backslash. A display name is user-typed and can carry either.
    static func quote(_ value: String) -> String {
        var escaped = ""
        for character in value {
            if character == "\\" || character == "'" { escaped.append("\\") }
            escaped.append(character)
        }
        return "'\(escaped)'"
    }
}
