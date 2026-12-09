import XCTest

@testable import Logging

/// `sshdrive logs` (docs/design/cli.md). The predicate is the whole command: everything
/// else is `execv`.
final class LogQueryTests: XCTestCase {

    func testUnfilteredPredicateTakesOursAndFileproviderdsLinesAboutUs() {
        let predicate = LogQuery.predicate()
        XCTAssertEqual(
            predicate,
            "(subsystem == 'org.shirls.sshdrive')"
                + " OR (process == 'fileproviderd' AND eventMessage CONTAINS 'org.shirls.sshdrive')")
    }

    /// The system's own view of a domain is only ever in fileproviderd's lines, so a
    /// predicate that named our subsystem alone would answer half of every File Provider
    /// question.
    func testEveryPredicateIncludesFileproviderd() {
        for predicate in [
            LogQuery.predicate(),
            LogQuery.predicate(domainIdentifier: "6F1C-…"),
            LogQuery.predicate(domainIdentifier: "6F1C-…", displayName: "nas"),
        ] {
            XCTAssertTrue(predicate.contains("process == 'fileproviderd'"), predicate)
            XCTAssertTrue(predicate.contains("subsystem == 'org.shirls.sshdrive'"), predicate)
        }
    }

    /// Every line of ours about a location carries its UUID, which is what a named query
    /// matches. The display name is matched only inside the extension's start line from
    /// before 0.1.19, the one line that named a location by its display name alone.
    func testNamedPredicateMatchesTheIdentifierAndTheOldStartLine() {
        let predicate = LogQuery.predicate(
            domainIdentifier: "1B5C5E86-FCA9-4663-9E74-4148BF86FA41", displayName: "nas")
        XCTAssertTrue(
            predicate.contains("eventMessage CONTAINS[c] '1B5C5E86-FCA9-4663-9E74-4148BF86FA41'"))
        XCTAssertTrue(
            predicate.contains("eventMessage CONTAINS[c] 'extension instance for nas started'"))
        XCTAssertFalse(predicate.contains("CONTAINS[c] 'nas'"), predicate)
        XCTAssertEqual(
            predicate.components(separatedBy: "process == 'fileproviderd'").count - 1, 1)
    }

    /// **N16** - a short display name does not match every line.
    ///
    /// `CONTAINS[c]` finds a display name inside other words, so the name of a location
    /// nicknamed `a`, as a needle of its own, is in nearly every line of every location. A
    /// named query shows the lines that carry the location's identifier and the
    /// extension's start line from before 0.1.19, and nothing else that merely contains
    /// the name.
    func testN16_AShortDisplayNameDoesNotMatchEveryLine() {
        let id = "1B5C5E86-FCA9-4663-9E74-4148BF86FA41"
        let other = "6F1C2D3E-0000-4000-8000-00000000000A"
        let lines = [
            "\(other): connected",
            "\(other): sweep: 0 hit(s) in 0.21s over 1 batch(es), 10 bytes",
            "agent ready with 2 location(s)",
            "the network path came back",
        ]
        for line in lines {
            XCTAssertFalse(
                LogQuery.shows(line, domainIdentifier: id, displayName: "a"), "N16: \(line)")
        }
        XCTAssertTrue(LogQuery.shows("\(id): connected", domainIdentifier: id, displayName: "a"))
        XCTAssertTrue(
            LogQuery.shows(
                "extension instance for a started", domainIdentifier: id, displayName: "a"),
            "N16: the start line from before 0.1.19")
        XCTAssertTrue(
            LogQuery.shows(
                "\(id): extension instance for a started", domainIdentifier: id,
                displayName: "a"))
        XCTAssertFalse(
            LogQuery.shows(
                "extension instance for nas started", domainIdentifier: id, displayName: "a"),
            "N16: another location's start line")
    }

    /// fileproviderd obfuscates domain identifiers in its own messages (`uuid:63...0B`),
    /// so a predicate that narrowed its half to the UUID matched **none** of its 511 lines
    /// on the VM while the provider identifier matched all of them (2026-09-05). Naming a
    /// location narrows our half and leaves the system's whole.
    func testTheFileproviderdHalfIsNeverNarrowedToOneDomain() {
        let named = LogQuery.predicate(
            domainIdentifier: "1B5C5E86-FCA9-4663-9E74-4148BF86FA41", displayName: "nas")
        let all = LogQuery.predicate()
        let systemClause = "(process == 'fileproviderd' AND eventMessage CONTAINS 'org.shirls.sshdrive')"
        XCTAssertTrue(named.hasSuffix(systemClause), named)
        XCTAssertTrue(all.hasSuffix(systemClause), all)
    }

    /// The name `logs` could not resolve stands for both, and the identifier needle
    /// already matches everything the start line would.
    func testDisplayNameEqualToTheIdentifierIsNotRepeated() {
        let predicate = LogQuery.predicate(domainIdentifier: "abc", displayName: "abc")
        XCTAssertEqual(predicate.components(separatedBy: "CONTAINS[c] ").count - 1, 1)
        XCTAssertEqual(
            LogQuery.predicate(domainIdentifier: "abc", displayName: "nas")
                .components(separatedBy: "CONTAINS[c] ").count - 1, 2)
    }

    /// `shows` is the named predicate's narrowing of our half as a scenario applies it to
    /// the lines it captured: one of the needles anywhere in the message, case folded
    /// (`N14`).
    func testShowsAnswersWhatTheNamedPredicateMatches() {
        let id = "1B5C5E86-FCA9-4663-9E74-4148BF86FA41"
        XCTAssertTrue(
            LogQuery.shows("\(id): modifyItem docs changedFields=0x80", domainIdentifier: id))
        XCTAssertTrue(LogQuery.shows("\(id.lowercased()): connected", domainIdentifier: id))
        XCTAssertFalse(LogQuery.shows("modifyItem docs changedFields=0x80", domainIdentifier: id))
        XCTAssertTrue(
            LogQuery.shows(
                "\(id): remove left the helper on the server for NAS: in use",
                domainIdentifier: id, displayName: "nas"))
        XCTAssertFalse(
            LogQuery.shows(
                "remove left the helper on the server for NAS: in use", domainIdentifier: id,
                displayName: "nas"))
        XCTAssertTrue(
            LogQuery.shows(
                "Extension instance for NAS started", domainIdentifier: id, displayName: "nas"))
        XCTAssertFalse(
            LogQuery.shows("server probe: Linux aarch64", domainIdentifier: id, displayName: "nas"))
        XCTAssertEqual(
            LogQuery.needles(domainIdentifier: id, displayName: "nas"),
            [id, "extension instance for nas started"])
        XCTAssertEqual(LogQuery.needles(domainIdentifier: id, displayName: id), [id])
        XCTAssertEqual(LogQuery.needles(domainIdentifier: id, displayName: ""), [id])
    }

    func testEmptyIdentifierIsTheUnfilteredQuery() {
        XCTAssertEqual(LogQuery.predicate(domainIdentifier: ""), LogQuery.predicate())
    }

    /// A nickname is user-typed. `sshdrive add "alec's nas"` must not be able to end the
    /// predicate's quoted string early.
    func testQuotingEscapesQuotesAndBackslashes() {
        XCTAssertEqual(LogQuery.quote("nas"), "'nas'")
        XCTAssertEqual(LogQuery.quote("alec's nas"), "'alec\\'s nas'")
        XCTAssertEqual(LogQuery.quote(#"back\slash"#), #"'back\\slash'"#)
    }

    /// `log show` hides the info level unless asked, and most of the transport's detail is
    /// `Log.ssh.info`.
    func testShowArgumentsAskForInfoAndAWindow() {
        let argv = LogQuery.showArguments(last: "30m")
        XCTAssertEqual(argv.first, "/usr/bin/log")
        XCTAssertEqual(argv[1], "show")
        XCTAssertTrue(argv.contains("--info"))
        XCTAssertFalse(argv.contains("--debug"))
        XCTAssertEqual(argv[argv.firstIndex(of: "--last")! + 1], "30m")
        XCTAssertEqual(argv.last, LogQuery.predicate())
    }

    func testStreamArgumentsHaveNoWindowAndCanCarryDebug() {
        let argv = LogQuery.streamArguments(debug: true)
        XCTAssertEqual(argv[1], "stream")
        XCTAssertFalse(argv.contains("--last"))
        XCTAssertTrue(argv.contains("--debug"))
    }

    /// zsh has a `log` builtin that shadows /usr/bin/log (gotcha 96), so the executable
    /// is always the absolute path.
    func testTheExecutableIsAlwaysAbsolute() {
        XCTAssertEqual(LogQuery.executable, "/usr/bin/log")
        XCTAssertEqual(LogQuery.showArguments().first, "/usr/bin/log")
        XCTAssertEqual(LogQuery.streamArguments().first, "/usr/bin/log")
    }

    /// `logs --print-command` is pasted into a shell, and the predicate carries single
    /// quotes of its own.
    func testTheCommandLineQuotesTheWayAShellReadsIt() {
        XCTAssertEqual(
            LogQuery.commandLine(["/usr/bin/log", "show", "--predicate", "a == 'b c'", ""]),
            #"/usr/bin/log show --predicate 'a == '\''b c'\''' ''"#)
        XCTAssertEqual(LogQuery.shellWord("it's"), #"'it'\''s'"#)
        XCTAssertEqual(LogQuery.shellWord("1h"), "1h")
    }
}
