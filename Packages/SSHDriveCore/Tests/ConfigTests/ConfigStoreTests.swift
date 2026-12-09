import XCTest
@testable import Config

final class ConfigStoreTests: XCTestCase {

    private func temporaryStore() throws -> (ConfigStore, URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (ConfigStore(url: directory.appendingPathComponent("config.json")), directory)
    }

    func testCreatesAFreshConfigOnFirstLoad() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try store.load()
        XCTAssertEqual(file.schemaVersion, ConfigFile.currentSchemaVersion)
        XCTAssertEqual(file.macID.count, 8)
        XCTAssertTrue(file.locations.isEmpty)
    }

    func testRoundTripsALocation() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = Location(nickname: "homelab", host: "nas", remotePath: "/srv/media")
        try store.mutate { $0.locations.append(location) }
        store.invalidate()
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.locations, [location])
    }

    func testResolvesNameByNicknameHostThenIDPrefix() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = Location(id: "AAAA1111-0000", nickname: "homelab", host: "nas")
        let second = Location(id: "BBBB2222-0000", host: "backup")
        try store.mutate { $0.locations = [first, second] }
        XCTAssertEqual(try store.location(named: "homelab").id, first.id)
        XCTAssertEqual(try store.location(named: "backup").id, second.id)
        XCTAssertEqual(try store.location(named: "bbbb").id, second.id)
        XCTAssertThrowsError(try store.location(named: "nope"))
    }

    func testDisplayNameWinsOverAnotherLocationsHost() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let nicknamed = Location(
            id: "AAAA1111-0000", nickname: "media", host: "nas", remotePath: "/srv/media")
        let bare = Location(id: "BBBB2222-0000", host: "nas")
        try store.mutate { $0.locations = [nicknamed, bare] }
        XCTAssertEqual(try store.location(named: "nas").id, bare.id)
        XCTAssertEqual(try store.location(named: "media").id, nicknamed.id)
    }

    func testHostSharedByTwoNicknamedLocationsIsAmbiguous() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let media = Location(id: "AAAA1111-0000", nickname: "media", host: "nas")
        let backup = Location(id: "BBBB2222-0000", nickname: "backup", host: "nas")
        try store.mutate { $0.locations = [media, backup] }
        XCTAssertThrowsError(try store.location(named: "nas")) { error in
            guard case ConfigStoreError.ambiguousLocation(_, let names) = error else {
                return XCTFail("expected ambiguousLocation, got \(error)")
            }
            XCTAssertEqual(names, ["media", "backup"])
        }
    }

    /// The CLI prints this message as it is, so it has to name the file; a bare
    /// `DecodingError` reads "The data couldn't be read because it isn't in the correct
    /// format." and says nothing about which data.
    func testAFileCutShortIsUnreadableAndNamed() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.mutate { $0.locations = [Location(nickname: "media", host: "nas")] }
        let url = directory.appendingPathComponent("config.json")
        let whole = try Data(contentsOf: url)
        try whole.prefix(whole.count / 2).write(to: url)
        store.invalidate()
        XCTAssertThrowsError(try store.load()) { error in
            guard case ConfigStoreError.unreadable(let path, _) = error else {
                return XCTFail("expected unreadable, got \(error)")
            }
            XCTAssertEqual(path, url.path)
            XCTAssertTrue(error.localizedDescription.contains("config.json"))
        }
        XCTAssertEqual(try Data(contentsOf: url), whole.prefix(whole.count / 2), "and it is left alone")
    }

    func testDecodesAConfigMissingLaterFields() throws {
        let json = """
            {"schemaVersion": 1, "macID": "abcd1234",
             "locations": [{"id": "1", "host": "nas"}]}
            """
        let file = try JSONDecoder().decode(ConfigFile.self, from: Data(json.utf8))
        let location = try XCTUnwrap(file.locations.first)
        XCTAssertEqual(location.cacheTTL, .oneHour)
        XCTAssertEqual(location.permissions, .mode)
        XCTAssertEqual(location.watchMode, .auto)
        XCTAssertEqual(location.backend, .sftp)
        XCTAssertTrue(location.helper)
        XCTAssertFalse(location.helperRemovalOwed)
        XCTAssertFalse(location.mounted)
        XCTAssertEqual(location.secretsInQuestion, [])
    }

    func testRoundTripsTheItemsALocationHasInQuestion() throws {
        let (store, directory) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = Location(
            host: "far", secrets: ["password:alec@far:22"],
            secretsInQuestion: ["password:alec@nas:22", "passphrase:/Users/alec/.ssh/id_nas"])
        try store.mutate { $0.locations.append(location) }
        store.invalidate()
        XCTAssertEqual(try store.load().locations, [location])
    }

    /// A save writes `config.json` and nothing else: a directory that is not there stays
    /// missing, and the save fails.
    func testASaveCreatesNoDirectory() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(url: directory.appendingPathComponent("config.json"))

        XCTAssertThrowsError(try store.save(ConfigFile(macID: "abcd1234")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// A store made on a container asks it for the file on every save. Once the container
    /// has gone, the save fails and the container stays gone.
    func testAStoreThatOutlivesItsContainerCreatesNothing() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ConfigStore(container: GroupContainer(directory: directory))
        try store.mutate { $0.locations.append(Location(host: "nas")) }

        try FileManager.default.removeItem(at: directory)
        XCTAssertThrowsError(try store.mutate { $0.locations.removeAll() }) {
            XCTAssertTrue($0 is GroupContainer.ContainerError, "\($0)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// A load asks the container too, before the cache answers. Once the container has
    /// gone, a load fails as a save does, rather than answer what the store read before.
    func testAStoreThatOutlivesItsContainerAnswersNothing() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ConfigStore(container: GroupContainer(directory: directory))
        try store.mutate { $0.locations.append(Location(host: "nas")) }
        XCTAssertEqual(try store.load().locations.map(\.host), ["nas"])

        try FileManager.default.removeItem(at: directory)
        XCTAssertThrowsError(try store.load()) {
            XCTAssertTrue($0 is GroupContainer.ContainerError, "\($0)")
        }
        XCTAssertThrowsError(try store.location(named: "nas")) {
            XCTAssertTrue($0 is GroupContainer.ContainerError, "\($0)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testDisplayNameFallsBackToHost() {
        XCTAssertEqual(Location(host: "nas").displayName, "nas")
        XCTAssertEqual(Location(nickname: "homelab", host: "nas").displayName, "homelab")
    }
}
