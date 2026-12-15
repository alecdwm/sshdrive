import Foundation
import XCTest

import AgentCore
@testable import ServerModel

/// The profile table itself: that the testbed's twelve services and the two field
/// servers are all here, that each carries the values `docs/quirks/servers.md` measured,
/// and that every quirk `ServerModel` claims to implement is a row of that file.
///
/// "A quirk with no scenario is a quirk nothing is defending" (`docs/quirks/README.md`);
/// this is the other half - a rule with no quirk row is a rule nobody measured.
final class ServerProfileScenarios: XCTestCase {

    /// `docs/quirks/servers.md`, found relative to this file.
    private var catalog: String {
        get throws {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()   // ServerModelTests
                .deletingLastPathComponent()   // Tests
                .deletingLastPathComponent()   // SSHDriveCore
                .deletingLastPathComponent()   // Packages
                .deletingLastPathComponent()   // repo root
            return try String(
                contentsOf: root.appendingPathComponent("docs/quirks/servers.md"),
                encoding: .utf8)
        }
    }

    /// Every anchor `ServerModel` keys a rule on is a row of the Markdown catalog. This
    /// is `scripts/check-quirks.sh`'s first assertion, run from the suite so it cannot
    /// rot while the script is still to be written (`docs/design/testing.md`).
    func testEveryQuirkTheModelImplementsIsARowOfTheCatalog() throws {
        let text = try catalog
        var missing: [String] = []
        for id in ServerQuirks.implemented where !text.contains("| <a id=\"\(id.rawValue)\"></a>") {
            missing.append(id.rawValue)
        }
        XCTAssertEqual(missing, [], "these anchors are keyed on in Sources/ServerModel but are not in docs/quirks/servers.md")
        XCTAssertEqual(
            Set(ServerQuirks.implemented).count, ServerQuirks.implemented.count,
            "anchors are stable and never reused, so the list holds no duplicates")
    }

    /// Every quirk a profile claims to carry is one the model implements.
    func testEveryProfileCitesOnlyImplementedQuirks() {
        let implemented = Set(ServerQuirks.implemented)
        for profile in ServerProfile.testbed + [.fieldDebian, .fieldTailscale, .openSSH9_6,
                                                .freeBSD, .synologyDSM] {
            for id in profile.quirks {
                XCTAssertTrue(implemented.contains(id),
                              "\(profile.name) cites \(id), which no rule keys on")
            }
        }
    }

    /// The testbed's twelve services are twelve constants
    /// (`docs/design/testing.md`), and the ports are `testbed/README.md`'s.
    func testTheTwelveTestbedServicesAreTwelveProfiles() {
        XCTAssertEqual(ServerProfile.testbed.count, 12)
        let published = ServerProfile.testbed.compactMap(\.port).sorted()
        XCTAssertEqual(published, [2201, 2202, 2203, 2204, 2205, 2206, 2207, 2208, 2210],
                       "the nine published ports; bastion-b, inner and ts-ssh have none")
        XCTAssertNil(ServerProfile.tailscaleSSH.port,
                     "ts-ssh is on the tailnet and has no port at all")
    }

    /// **Two real server shapes** from the field: a Debian running OpenSSH 9.2p1 (measured
    /// 2026-09-05) and a Tailscale SSH node on x86_64 Debian, whose tier 2 stream died 255
    /// fifteen seconds after `ready` (measured 2026-09-08). The testbed's `ts-ssh` exists
    /// to reproduce the second.
    func testTheTwoFieldServersAreModelledAndDifferInEveryWayThatMatters() {
        XCTAssertEqual(ServerProfile.fieldDebian.identificationString,
                       "OpenSSH_9.2p1 Debian-2+deb12u10")
        XCTAssertEqual(ServerProfile.fieldDebian.sftp, .opensshInternal)
        XCTAssertEqual(ServerProfile.fieldDebian.extensions, SFTPExtensionSets.openSSH9_2)
        XCTAssertEqual(ServerProfile.fieldDebian.sessionGrouping, .ownProcessGroup)

        XCTAssertEqual(ServerProfile.fieldTailscale.identificationString, "Tailscale")
        XCTAssertEqual(ServerProfile.fieldTailscale.sftp, .goPkgSFTP)
        XCTAssertEqual(ServerProfile.fieldTailscale.extensions, SFTPExtensionSets.goPkgSFTP)
        XCTAssertEqual(ServerProfile.fieldTailscale.sessionGrouping, .sharedWith("tailscaled"))
        XCTAssertEqual(ServerProfile.fieldTailscale.auth, AuthShape.none,
                       "the tailnet ACL is the auth")
    }

    /// The values a scenario reads off a profile.
    func testTheMeasuredValuesAreTheOnesTheCatalogRecords() {
        XCTAssertEqual(
            ServerProfile.debianMaxSessions.maxSessions, 2, "`deb-maxsess` runs `MaxSessions 2`")
        XCTAssertEqual(ServerProfile.debian.maxSessions, 10, "the OpenSSH default")
        XCTAssertEqual(ServerProfile.debian.clientAliveInterval, 15,
                       "testbed/README.md: set only on `deb`, 15 s / 3")
        for profile in ServerProfile.testbed where profile.name != "deb" {
            XCTAssertNil(profile.clientAliveInterval, "\(profile.name): unset everywhere else")
        }
        for profile in ServerProfile.testbed {
            XCTAssertFalse(profile.reapsOrphans,
                           "\(profile.name): no server measured reaps a background child")
        }
        // A container cannot be clock-skewed, so every testbed profile is at zero and the
        // model is the only place a skew will ever exist.
        for profile in ServerProfile.testbed {
            XCTAssertEqual(profile.clockOffset, 0,
                           "\(profile.name): a container shares the host's clock")
        }
        XCTAssertEqual(ServerProfile.synologyDSM.clockOffset, -300,
                       "the model is the only coverage a skewed clock will ever get")
    }

    /// The `find` flavour table as measured on `alp` and `deb`: busybox has neither
    /// `-cmin` nor `-printf`, and its `--version` exits 0.
    func testTheFindFlavourTableMatchesWhatWasMeasured() {
        XCTAssertFalse(ServerFindFlavour.busybox.takesCmin, "no busybox `find` has -cmin")
        XCTAssertFalse(ServerFindFlavour.busybox.takesPrintf, "nor -printf")
        XCTAssertEqual(
            ServerFindFlavour.busybox.versionBanner.exitStatus, 0,
            "busybox `find --version` prints an error and exits 0")
        XCTAssertTrue(ServerFindFlavour.busybox.versionBanner.line.isEmpty,
                      "it prints on stderr, so stdout is empty")
        XCTAssertTrue(ServerFindFlavour.gnu.takesCmin)
        XCTAssertTrue(ServerFindFlavour.gnu.takesPrintf)
        XCTAssertTrue(ServerFindFlavour.bsd.takesCmin)
        XCTAssertFalse(ServerFindFlavour.bsd.takesPrintf,
                       "only GNU has -printf; BSD is modelled and never measured")
        XCTAssertFalse(
            ServerFindFlavour.busyboxNoCmin.takesCmin, "no busybox `find` has -cmin")
    }

    /// The shell shapes, and which of them break what.
    func testTheShellShapesCarryTheirMeasuredConsequences() {
        XCTAssertTrue(
            ServerProfile.debianBackgroundHolder.loginShell.holdsStdoutOpen,
            "its rc file leaves a background child holding stdout")
        XCTAssertFalse(ServerProfile.debianShells.loginShell.holdsStdoutOpen)
        XCTAssertFalse(
            ServerProfile.debianForceCommand.hasShellAccess,
            "a `ForceCommand internal-sftp` account runs no shell")
        XCTAssertTrue(ServerProfile.debian.hasShellAccess)
        XCTAssertTrue(ServerProfile.debianExternalSFTP.sftpStreamCarriesRCNoise,
                      "an external sftp-server behind a noisy rc corrupts VERSION")
        XCTAssertFalse(ServerProfile.debianExternalSFTPQuiet.sftpStreamCarriesRCNoise)
        XCTAssertFalse(ServerProfile.alpine.sftpStreamCarriesRCNoise,
                       "internal-sftp is served in-process, so no rc can reach it")
        for shell in LoginShell.allCases where shell != .bashQuiet && shell != .none {
            XCTAssertFalse(shell.rcNoise.isEmpty,
                           "\(shell.rawValue) prints on non-interactive startup")
        }
    }

    /// The captured OpenSSH 10.2 prompt strings, exact, **trailing spaces included**. A
    /// character wrong here is a scenario that proves nothing.
    func testThePromptStringsAreTheCapturedOnes() {
        XCTAssertEqual(OpenSSHPrompts.password(user: "alec", host: "nas"),
                       "alec@nas's password: ")
        XCTAssertEqual(OpenSSHPrompts.keyboardInteractive(user: "kbd", host: "nas"),
                       "(kbd@nas) Password: ")
        XCTAssertTrue(OpenSSHPrompts.hostKey(host: "nas")
            .hasSuffix("Are you sure you want to continue connecting (yes/no/[fingerprint])? "))
        // `%.100s` truncates, so the prompt text alone can never be the key.
        let longPath = "/Users/alec/" + String(repeating: "d/", count: 60) + "id_ed25519"
        let prompt = OpenSSHPrompts.passphrase(keyPath: longPath)
        XCTAssertEqual(prompt.count, "Enter passphrase for key '': ".count + 100)
        XCTAssertFalse(prompt.contains(longPath), "it is a prefix, not the path")
    }

    /// The three measured extension sets - Go `pkg/sftp`, OpenSSH's `sftp-server` and
    /// Alpine's `internal-sftp` - which is what `status` reads and what the server
    /// fingerprint is built from.
    func testTheThreeExtensionSetsAreTheMeasuredOnes() {
        XCTAssertEqual(SFTPExtensionSets.goPkgSFTP.count, 3, "exactly three")
        XCTAssertFalse(SFTPExtensionSets.goPkgSFTP.contains("fsync@openssh.com"))
        XCTAssertFalse(SFTPExtensionSets.goPkgSFTP.contains("limits@openssh.com"))
        for name in ["fsync@openssh.com", "lsetstat@openssh.com", "limits@openssh.com",
                     "expand-path@openssh.com"] {
            XCTAssertTrue(SFTPExtensionSets.openSSH9_2.contains(name),
                          "\(name) is what says OpenSSH")
        }
        XCTAssertEqual(SFTPExtensionSets.alpineInternalSFTP, SFTPExtensionSets.openSSH9_2,
                       "internal-sftp offers the same set as the external server")
        XCTAssertEqual(
            ServerSoftware(banner: "Tailscale", advertisedExtensions: SFTPExtensionSets.goPkgSFTP)
                .isOpenSSH, false)
        XCTAssertEqual(
            ServerSoftware(banner: "OpenSSH_9.2p1", advertisedExtensions: SFTPExtensionSets.openSSH9_2)
                .isOpenSSH, true)
    }
}
