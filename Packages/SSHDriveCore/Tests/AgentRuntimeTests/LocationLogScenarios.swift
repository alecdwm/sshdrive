import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import Logging
import ProviderCore
import SSHProcess
import Secrets
import XCTest

/// Every line the agent logs about a location names it, which is what `sshdrive logs
/// <name>` finds it by (docs/design/cli.md, `LogQuery`).
///
/// The named form narrows our half of the unified log to the lines that hold the
/// location's identifier or its display name. A line logged while serving one location
/// that holds neither is a line the named form drops. The display name is no substitute
/// for the identifier: `set nickname` changes it, and the lines logged before the change
/// keep the old one. So every line about a location carries its identifier, and this holds
/// the agent to it: a location brought up the way `add` brings one up, to the helper's
/// tier, then taken through a fetch, a save that meets a remote change and leaves a
/// conflict copy, a create offered back after a reimport, a new modification date, a
/// rename, a deletion, a pin and a change the helper finds on the server, with every line
/// logged meanwhile checked with `LogQuery.shows` on the identifier alone.
///
/// XCTest rather than Swift Testing: a `LogCapture` holds every line the process writes,
/// and the Swift Testing suites run in parallel in theirs. On Darwin `Log.*` is
/// `os.Logger`, whose lines never reach a capture, so the check is the Linux build's.
final class LocationLogScenarios: XCTestCase {

    func testEveryLineAboutALocationNamesIt() async throws {
        #if canImport(os)
            throw XCTSkip("Log.* is os.Logger on Darwin, and its lines never reach a LogCapture")
        #else
            let harness = try ResilienceHarness()
            // An XCTest is outside the Swift Testing trait that removes each harness's
            // group container when an agent scenario ends (AgentScenarios.swift).
            defer { AgentHarness.removeContainers() }
            do {
                try await Self.workload(harness)
            } catch {
                XCTFail("\(error)")
            }
            let identifier = harness.location.id
            // Read before the teardown, whose lines are the agent's exit.
            let lines = harness.log.messages()
            await harness.tearDown()

            let unnamed = lines.filter { !LogQuery.shows($0, domainIdentifier: identifier) }
            XCTAssertEqual(
                unnamed, [],
                "\(unnamed.count) of \(lines.count) line(s) about the location do not name it")

            // The lines a save, a conflict copy, a connection and a change on the server
            // write are the ones this is about; a workload that stopped writing them would
            // pass without checking anything.
            for kind in [
                "SFTP v3 ready", "server probe:", "modifyItem README.txt", "conflict on README.txt",
                "changed on the server; the local content is in", "after a conflict copy",
                "modifyItem new.txt", "createItem new.txt mayAlreadyExist", "helper event(s)",
                "signalled", "keep docs -> pinned",
            ] {
                XCTAssertTrue(
                    lines.contains { $0.contains(kind) }, "no line says \"\(kind)\"")
            }
        #endif
    }

    /// The lines a master's start can write from outside the location's runtime: `ssh -G`
    /// that would not start or ran past its deadline, which the askpass broker runs to key
    /// a prompt, and a key-agent socket that refuses, which an `agentDependent` location's
    /// spawn checks first. The workload above writes none of them: the harness resolves
    /// from a table and depends on no key agent.
    func testTheSSHLinesNameTheLocation() throws {
        #if canImport(os)
            throw XCTSkip("Log.* is os.Logger on Darwin, and its lines never reach a LogCapture")
        #else
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("log-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            // An `ssh -G` that never answers, run with `exec` so that the deadline's SIGTERM
            // reaches the process holding the pipe.
            let silent = directory.appendingPathComponent("ssh")
            try Data("#!/bin/sh\nexec sleep 30\n".utf8).write(to: silent)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: silent.path)
            let notASocket = directory.appendingPathComponent("agent.sock")
            try Data().write(to: notASocket)

            let lines = LogCapture.capturing { capture -> [String] in
                let missing = SSHGResolver(sshPath: directory.appendingPathComponent("none").path)
                XCTAssertNil(missing.resolve(argv: ["ssh", "nas"], locationID: identifier))
                let slow = SSHGResolver(sshPath: silent.path, timeout: 0.2)
                XCTAssertNil(slow.resolve(argv: ["ssh", "nas"], locationID: identifier))
                let probe = IdentityAgentCheck.probe(notASocket.path, locationID: identifier)
                XCTAssertTrue(probe.isTransientFailure, "a regular file is no key agent")
                return capture.messages(category: Log.Category.ssh)
            }

            let unnamed = lines.filter { !LogQuery.shows($0, domainIdentifier: identifier) }
            XCTAssertEqual(
                unnamed, [],
                "\(unnamed.count) of \(lines.count) ssh line(s) do not name the location")
            for kind in [
                "ssh -G could not be started", "ssh -G did not finish within the deadline",
                "identity agent socket",
            ] {
                XCTAssertTrue(
                    lines.contains { $0.contains(kind) }, "no line says \"\(kind)\"")
            }
        #endif
    }

    /// The location up to the helper's tier, and then what a user and the server do to it.
    private static func workload(_ harness: ResilienceHarness) async throws {
        let settled = try await harness.start()
        XCTAssertTrue(settled, "the location reached the helper's tier")
        let location = harness.location
        let runtime = try await harness.currentRuntime()
        let container = harness.base.container

        // A file opened in Finder.
        let notes = try await runtime.identifier(forPath: "notes.txt").identifier
        try await harness.perform("opening notes.txt") {
            let url = container.appendingPathComponent("fetched")
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            _ = try await runtime.fetchContents(identifier: notes, into: handle, transferID: "fetch")
        }

        // A save based on a version the server has moved past.
        let (readme, row) = try await runtime.identifier(forPath: "README.txt")
        let baseVersion = row.contentVersion
        harness.host.writeFile("README.txt", text: "changed on the server meanwhile\n")
        let conflicted = try await harness.perform("saving README.txt") {
            try await runtime.modifyItem(
                identifier: readme, changedFields: [.contents], baseVersion: baseVersion,
                newParentIdentifier: nil, newFilename: nil, newExtendedAttributes: nil,
                contents: try Self.contents("the local edit\n", in: container)
            ).evictAfterReply
        }
        XCTAssertTrue(conflicted, "the save left a conflict copy")
        let replica = harness.replica
        let clock = harness.clock
        try await harness.perform("the conflict copy's signal and eviction") {
            await replica.signalWorkingSet(locationID: location.id)
            await replica.evictAfterConflict(
                locationID: location.id, identifier: readme, sleeper: clock)
        }

        // A new file, offered as the system offers one back after a reimport: the create
        // the agent writes a line for. Then a new modification date, a rename and a
        // deletion.
        let created = try await harness.perform("creating new.txt") {
            let result = try await runtime.createItem(
                parentIdentifier: IndexWriter.rootIdentifier, filename: "new.txt",
                isDirectory: false, symlinkTarget: nil, mayAlreadyExist: true,
                contents: try Self.contents("new\n", in: container), transferID: "create")
            return try XCTUnwrap(result.snapshot, "new.txt was created").identifier
        }
        try await harness.perform("touching new.txt") {
            _ = try await runtime.modifyItem(
                identifier: created, changedFields: [.contentModificationDate],
                newParentIdentifier: nil, newFilename: nil, newModificationDate: 1_800_000_000,
                newExtendedAttributes: nil, contents: nil)
        }
        try await harness.perform("renaming new.txt") {
            _ = try await runtime.modifyItem(
                identifier: created, changedFields: [.filename], newParentIdentifier: nil,
                newFilename: "renamed.txt", newExtendedAttributes: nil, contents: nil)
        }
        let old = try await runtime.identifier(forPath: "old.txt").identifier
        try await harness.perform("deleting old.txt") {
            try await runtime.deleteItem(identifier: old, recursive: false)
        }

        // A pin, and changes on the server that the helper reports.
        let base = harness.base
        try await harness.perform("sshdrive pin nas docs") {
            _ = try await base.control("pin", ["name": "nas", "path": "docs"])
        }
        harness.host.writeFile("docs/c.txt", text: "charlie\n")
        harness.host.writeFile("notes.txt", text: "final draft\n")
        try await harness.run(for: 60)
    }

    /// A file holding `text`, opened for reading, as the extension hands contents over.
    private static func contents(_ text: String, in container: URL) throws -> FileHandle {
        let url = container.appendingPathComponent("contents-\(UUID().uuidString)")
        try Data(text.utf8).write(to: url)
        return try FileHandle(forReadingFrom: url)
    }
}
