import XCTest

@testable import Config

/// `sshdrive add`'s destination sugar and `sshdrive set`'s key table
/// (docs/design/locations.md, docs/design/cli.md). Both live in the package so the whole
/// surface can be checked without an XPC connection, a keychain or a server.
final class AddArgumentsTests: XCTestCase {

    // MARK: [user@]host[:port]

    func testPlainHost() throws {
        let parsed = try LocationDestination.parse("nas")
        XCTAssertEqual(parsed, LocationDestination(user: nil, host: "nas", port: nil))
    }

    func testUserAndPort() throws {
        let parsed = try LocationDestination.parse("alec@192.168.64.1:2201")
        XCTAssertEqual(
            parsed, LocationDestination(user: "alec", host: "192.168.64.1", port: 2201))
    }

    func testAliasKeepsItsShape() throws {
        // A `~/.ssh/config` alias is passed through untouched, which is what makes the
        // host block apply (docs/design/locations.md).
        let parsed = try LocationDestination.parse("testbed-inner")
        XCTAssertEqual(parsed.host, "testbed-inner")
        XCTAssertNil(parsed.user)
        XCTAssertNil(parsed.port)
    }

    func testUserWithAtSignInIt() throws {
        // The split is from the right, so an account spelled as an email survives.
        let parsed = try LocationDestination.parse("alec@example.com@gateway:22")
        XCTAssertEqual(parsed.user, "alec@example.com")
        XCTAssertEqual(parsed.host, "gateway")
        XCTAssertEqual(parsed.port, 22)
    }

    func testBracketedIPv6() throws {
        let parsed = try LocationDestination.parse("alec@[fe80::1]:2222")
        XCTAssertEqual(parsed.host, "fe80::1")
        XCTAssertEqual(parsed.port, 2222)
    }

    func testUnbracketedIPv6KeepsEveryColon() throws {
        // Two colons cannot be a port separator, so the literal is taken whole rather than
        // silently losing its last group to `Int()`.
        let parsed = try LocationDestination.parse("fe80::1")
        XCTAssertEqual(parsed.host, "fe80::1")
        XCTAssertNil(parsed.port)
    }

    func testRejects() {
        XCTAssertThrowsError(try LocationDestination.parse(""))
        XCTAssertThrowsError(try LocationDestination.parse("@host"))
        XCTAssertThrowsError(try LocationDestination.parse("host:0"))
        XCTAssertThrowsError(try LocationDestination.parse("host:99999"))
        XCTAssertThrowsError(try LocationDestination.parse("host:ssh"))
    }

    // MARK: set

    private func location() -> Location {
        Location(nickname: "nas", host: "nas.example.org")
    }

    func testEveryKeyOfSetIsNamed() throws {
        for spelling in [
            "nickname", "cache-ttl", "remote-path", "host", "port", "user", "identity",
            "watch-mode", "helper", "permissions", "create-check",
        ] {
            XCTAssertNoThrow(try LocationSettingKey.named(spelling), spelling)
        }
        XCTAssertThrowsError(try LocationSettingKey.named("colour"))
    }

    /// The refusal names what the key takes in the words `sshdrive help set` prints, so
    /// the two cannot disagree. `host` never refuses with `badValue`:
    /// `LocationDestination.parse` throws its own `ParseError`, asserted beside it here.
    func testARefusedValueNamesWhatTheHelpPrints() throws {
        for key in LocationSettingKey.allCases {
            let refused: String?
            switch key {
            case .nickname: refused = "   "
            case .cacheTTL: refused = "2h"
            case .remotePath: refused = " "
            case .host: refused = nil
            case .port: refused = "0"
            case .user: refused = " "
            case .identity: refused = ""
            case .watchMode: refused = "inotify"
            case .helper: refused = "maybe"
            case .permissions: refused = "all"
            case .createCheck: refused = "stat"
            }
            guard let refused else {
                var unchanged = location()
                XCTAssertThrowsError(try key.apply("alec@", to: &unchanged)) { error in
                    XCTAssertTrue(error is LocationDestination.ParseError, "\(error)")
                }
                continue
            }
            var unchanged = location()
            XCTAssertThrowsError(try key.apply(refused, to: &unchanged), key.rawValue) { error in
                XCTAssertEqual(
                    error as? LocationSettingError,
                    .badValue(key: key.rawValue, value: refused, expected: key.expectedValue))
            }
        }
    }

    func testTheHelpListHasOneLinePerKey() {
        let lines = LocationSettingKey.valueList.split(
            separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, LocationSettingKey.allCases.count)
        let column = LocationSettingKey.allCases.map(\.rawValue.count).max()! + 2
        for (line, key) in zip(lines, LocationSettingKey.allCases) {
            XCTAssertTrue(line.hasPrefix(key.rawValue + " "), String(line))
            XCTAssertEqual(String(line.dropFirst(column)), key.expectedValue, String(line))
        }
    }

    func testAlternativeSpellings() throws {
        XCTAssertEqual(try LocationSettingKey.named("cacheTTL"), .cacheTTL)
        XCTAssertEqual(try LocationSettingKey.named("path"), .remotePath)
        XCTAssertEqual(try LocationSettingKey.named("watch_mode"), .watchMode)
        XCTAssertEqual(try LocationSettingKey.named("identityFile"), .identity)
    }

    /// `add(domain)` with an identifier the system already holds and a new `displayName`
    /// renames the domain in place: the mount directory is renamed, nothing is
    /// re-fetched, and an upload the system was holding stays pending and still flushes.
    /// Only remote-path re-creates the domain - a new root invalidates every path in the
    /// index, so there is nothing there to keep.
    func testNicknameRenamesInPlaceAndOnlyRemotePathRecreatesTheDomain() {
        XCTAssertTrue(LocationSettingKey.nickname.renamesDomainInPlace)
        XCTAssertFalse(LocationSettingKey.nickname.recreatesDomain)
        XCTAssertFalse(LocationSettingKey.nickname.dropsIndex)

        XCTAssertTrue(LocationSettingKey.remotePath.recreatesDomain)
        XCTAssertTrue(LocationSettingKey.remotePath.dropsIndex)
        XCTAssertFalse(LocationSettingKey.remotePath.renamesDomainInPlace)

        XCTAssertFalse(LocationSettingKey.cacheTTL.recreatesDomain)
        // Exactly one key renames, and it is not one that also re-creates: the two paths
        // are mutually exclusive, because removing the domain first is the thing that
        // would throw the cache away.
        let renaming = LocationSettingKey.allCases.filter(\.renamesDomainInPlace)
        XCTAssertEqual(renaming, [.nickname])
        XCTAssertTrue(LocationSettingKey.allCases.allSatisfy {
            !($0.renamesDomainInPlace && $0.recreatesDomain)
        })
    }

    /// The domain's `displayName` is the bare nickname (docs/design/locations.md), so what
    /// `set nickname`
    /// hands `add(domain)` is exactly what `displayName` computes - there is no second
    /// place that decides the sidebar name.
    func testTheNicknameIsTheDisplayNameTheRenameWillUse() throws {
        var location = Location(id: UUID().uuidString, host: "nas.example")
        XCTAssertEqual(location.displayName, "nas.example")
        try LocationSettingKey.nickname.apply("homelab", to: &location)
        XCTAssertEqual(location.nickname, "homelab")
        XCTAssertEqual(location.displayName, "homelab")
        // And it is trimmed, not taken raw, because it becomes a directory name.
        try LocationSettingKey.nickname.apply("  media  ", to: &location)
        XCTAssertEqual(location.displayName, "media")
        XCTAssertThrowsError(try LocationSettingKey.nickname.apply("   ", to: &location))
    }

    func testTheFourKeysThatRekeySecretsReRunTheCollectConnection() {
        for key in [LocationSettingKey.host, .user, .port, .identity] {
            XCTAssertTrue(key.requiresCollectConnection, key.rawValue)
        }
        for key in [LocationSettingKey.nickname, .cacheTTL, .permissions, .helper] {
            XCTAssertFalse(key.requiresCollectConnection, key.rawValue)
        }
    }

    func testApplyingValues() throws {
        var location = self.location()
        try LocationSettingKey.cacheTTL.apply("1d", to: &location)
        XCTAssertEqual(location.cacheTTL, .oneDay)

        try LocationSettingKey.permissions.apply("none", to: &location)
        XCTAssertEqual(location.permissions, .none)

        try LocationSettingKey.helper.apply("off", to: &location)
        XCTAssertFalse(location.helper)

        try LocationSettingKey.watchMode.apply("sweep", to: &location)
        XCTAssertEqual(location.watchMode, .sweep)

        try LocationSettingKey.createCheck.apply("lstat", to: &location)
        XCTAssertEqual(location.createCheck, .lstat)

        try LocationSettingKey.nickname.apply("  homelab  ", to: &location)
        XCTAssertEqual(location.nickname, "homelab")
        XCTAssertEqual(location.displayName, "homelab")
    }

    /// Turning the helper off owes its removal from the server, which the agent makes
    /// over a connection and then clears (docs/design/cli.md); turning it on again owes
    /// nothing. A location already off, or on the fake backend, owes nothing new.
    func testHelperOffOwesTheRemovalAndHelperOnClearsIt() throws {
        var location = self.location()
        try LocationSettingKey.helper.apply("off", to: &location)
        XCTAssertTrue(location.helperRemovalOwed)

        location.helperRemovalOwed = false
        try LocationSettingKey.helper.apply("off", to: &location)
        XCTAssertFalse(location.helperRemovalOwed, "already off: nothing new is owed")

        location.helperRemovalOwed = true
        try LocationSettingKey.helper.apply("on", to: &location)
        XCTAssertTrue(location.helper)
        XCTAssertFalse(location.helperRemovalOwed, "the binary is wanted again")

        var fake = Location(host: "fake", backend: .fake)
        try LocationSettingKey.helper.apply("off", to: &fake)
        XCTAssertFalse(fake.helperRemovalOwed, "a fake location has no server")
    }

    func testIdentityAlsoWritesIdentitiesOnly() throws {
        // `--identity` means the override *plus* `IdentitiesOnly=yes`
        // (docs/design/locations.md), so a touch-required FIDO key sitting in `~/.ssh`
        // never gets its turn first (docs/design/secrets.md).
        var location = self.location()
        try LocationSettingKey.identity.apply("~/.ssh/id_nas", to: &location)
        XCTAssertEqual(location.identityFile, (("~/.ssh/id_nas") as NSString).expandingTildeInPath)
        XCTAssertTrue(location.sshOptions.contains("IdentitiesOnly=yes"))
        // Applied twice, it is still written once.
        try LocationSettingKey.identity.apply("~/.ssh/id_other", to: &location)
        XCTAssertEqual(location.sshOptions.filter { $0 == "IdentitiesOnly=yes" }.count, 1)
    }

    func testHostTakesTheWholeDestination() throws {
        var location = self.location()
        try LocationSettingKey.host.apply("pw@192.168.64.1:2201", to: &location)
        XCTAssertEqual(location.host, "192.168.64.1")
        XCTAssertEqual(location.user, "pw")
        XCTAssertEqual(location.port, 2201)
    }

    func testBadValuesAreRefusedAndChangeNothing() {
        var location = self.location()
        let before = location
        XCTAssertThrowsError(try LocationSettingKey.cacheTTL.apply("2h", to: &location))
        XCTAssertThrowsError(try LocationSettingKey.permissions.apply("maybe", to: &location))
        XCTAssertThrowsError(try LocationSettingKey.port.apply("70000", to: &location))
        XCTAssertThrowsError(try LocationSettingKey.helper.apply("sometimes", to: &location))
        XCTAssertThrowsError(try LocationSettingKey.nickname.apply("   ", to: &location))
        XCTAssertEqual(location, before)
    }
}
