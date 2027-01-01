//
//  EnvironmentScannerTests.swift
//  EnvironmentScannerTests
//
//  Coverage:
//    - Catalog completeness — every LSP called out in issue #38 is present,
//      plus the existing runtime/package-manager entries stay wired up.
//    - OS dispatch — PlatformInstallCommands.command(for:) picks the right
//      entry for macOS / apt / pacman / winget / unknown hosts.
//    - HostOS detection — uses the injected fileExists closure.
//    - Scanner core — uses a fake shell to verify probe/parse/install flow
//      end-to-end without touching the real system.
//

import XCTest
@testable import BurinCore

final class EnvironmentScannerTests: XCTestCase {

    // MARK: Catalog completeness

    func testCatalogIncludesEveryIssue38LanguageServer() {
        let expected: Set<String> = [
            "pylsp",
            "typescript-language-server",
            "gopls",
            "rust-analyzer",
            "sourcekit-lsp",
            "clangd",
            "zls",
            "harn-lsp",
            "bash-language-server"
        ]
        let ids = Set(EnvironmentCatalog.tools.map(\.id))
        XCTAssertTrue(expected.isSubset(of: ids),
                      "Missing LSP entries: \(expected.subtracting(ids))")

        let lsps = EnvironmentCatalog.definitions(in: .languageServer)
        XCTAssertEqual(lsps.count, 9, "Expected 9 language servers, found \(lsps.count)")
    }

    func testCatalogIncludesRuffAndShellcheck() {
        let linters = EnvironmentCatalog.definitions(in: .linter).map(\.id)
        XCTAssertTrue(linters.contains("ruff"))
        XCTAssertTrue(linters.contains("shellcheck"))
    }

    func testEveryCatalogEntryHasAtLeastOneInstallPathExceptXcodeAndMacports() {
        // MacPorts has no install script; xcode-cli is macOS-only via
        // xcode-select. Every other tool should resolve on at least one host.
        let ignored: Set<String> = ["macports"]
        for def in EnvironmentCatalog.tools where !ignored.contains(def.id) {
            let hosts: [HostOS] = [.macOS, .linuxApt, .linuxPacman, .linuxOther, .windows]
            XCTAssertTrue(hosts.contains { def.installCommands.command(for: $0) != nil },
                          "\(def.id) has no install command for any platform")
        }
    }

    // MARK: OS dispatch

    func testPlatformInstallCommandPicksPerOS() {
        let cmds = PlatformInstallCommands(
            macOS: "brew install foo",
            linuxApt: "sudo apt install -y foo",
            linuxPacman: "sudo pacman -S --noconfirm foo",
            windowsWinget: "winget install foo",
            generic: "foo-install.sh"
        )
        XCTAssertEqual(cmds.command(for: .macOS), "brew install foo")
        XCTAssertEqual(cmds.command(for: .linuxApt), "sudo apt install -y foo")
        XCTAssertEqual(cmds.command(for: .linuxPacman), "sudo pacman -S --noconfirm foo")
        XCTAssertEqual(cmds.command(for: .windows), "winget install foo")
        XCTAssertEqual(cmds.command(for: .linuxOther), "foo-install.sh")
        XCTAssertEqual(cmds.command(for: .unknown), "foo-install.sh")
    }

    func testPacmanFallsBackToAptThenGeneric() {
        let cmds = PlatformInstallCommands(linuxApt: "apt-cmd")
        XCTAssertEqual(cmds.command(for: .linuxPacman), "apt-cmd")
        XCTAssertNil(cmds.command(for: .macOS))

        let bare = PlatformInstallCommands()
        XCTAssertNil(bare.command(for: .macOS))
        XCTAssertNil(bare.command(for: .linuxApt))
    }

    func testRuffPicksPipxOnLinuxAndBrewOnMac() {
        guard let ruff = EnvironmentCatalog.definition(id: "ruff") else {
            return XCTFail("ruff missing from catalog")
        }
        XCTAssertEqual(ruff.installCommands.command(for: .macOS), "brew install ruff")
        XCTAssertEqual(ruff.installCommands.command(for: .linuxApt), "pipx install ruff")
    }

    func testClangdPicksAptPackageOnLinux() {
        guard let clangd = EnvironmentCatalog.definition(id: "clangd") else {
            return XCTFail("clangd missing from catalog")
        }
        XCTAssertEqual(clangd.installCommands.command(for: .linuxApt), "sudo apt install -y clangd")
        XCTAssertEqual(clangd.installCommands.command(for: .macOS), "brew install llvm")
    }

    // MARK: HostOS detection

    func testHostOSDetectsAptWhenAptExists() {
        #if os(Linux)
        let host = HostOS.detect { $0 == "/usr/bin/apt" }
        XCTAssertEqual(host, .linuxApt)
        #endif
    }

    func testHostOSDetectsPacmanWhenOnlyPacmanExists() {
        #if os(Linux)
        let host = HostOS.detect { $0 == "/usr/bin/pacman" }
        XCTAssertEqual(host, .linuxPacman)
        #endif
    }

    func testHostOSFallsBackToLinuxOther() {
        #if os(Linux)
        let host = HostOS.detect { _ in false }
        XCTAssertEqual(host, .linuxOther)
        #endif
    }

    // MARK: Scanner core with fake shell

    /// The IDE pane's own detector, measured against this machine.
    ///
    /// bc#8991: the pane used to run a second probe loop written in Swift
    /// while the TUI ran a different one, and the TUI's answered with nothing.
    /// Detection now happens once, in `lib/host/env-detect.harn`, reached
    /// through `workspace/env-readonly.harn`. This asserts the pane's path
    /// reports a NAMED tool as found on this machine, rather than only that a
    /// list came back: an empty list is a legitimate answer for a machine with
    /// no tools, so a case that just counted rows would pass over nothing.
    ///
    /// `git` is the control. Every machine this suite runs on has it.
    func testThePaneDetectorFindsGitThroughTheHarnAnswer() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        let core = EnvironmentScannerCore(projectRoot: root)
        // Not a skip. A detector that cannot run is the failure this case is
        // for, so letting a nil pass quietly would rebuild the defect inside
        // the test that exists to catch it.
        let detected = await core.scan(toolId: "git")
        let git = try XCTUnwrap(
            detected,
            "the shared detector could not be run, so nothing here was measured"
        )
        guard case .found(let version, let path) = git.status else {
            return XCTFail("git was not detected through the pane's path: \(git.status)")
        }
        XCTAssertFalse(version.isEmpty, "git was found with no version")
        XCTAssertFalse(path.isEmpty, "git was found with no path")
        XCTAssertEqual(git.displayName, "Git", "the row carries the registry's words")
    }

    // MARK: Environment profile doctor
    //
    // Profile derivation and validation policy live in the shared Harn
    // pipeline and are pinned by its pipeline tests. These tests pin the Swift
    // host boundary with contract envelopes, avoiding a nested Harn process in
    // every unit test (which was both load-sensitive and several minutes slow).

    func testDoctorInspectionDecodesDetectedProfileEnvelope() throws {
        let profile = detectedNPMProfile()
        let report = RepoEnvironmentProfileDoctorReport(
            profilePath: "/repo/.burin/environment-profile.json",
            profileExists: false,
            source: RepoEnvironmentProfileDoctor.detectedProfileSource,
            schemaVersion: 1,
            setupCommands: .init(total: 1, runnable: 1),
            testCommands: .init(total: 1, runnable: 1)
        )
        let data = try doctorEnvelopeData(report: report, profile: encodedJSONObject(profile))

        let inspection = try XCTUnwrap(
            EnvironmentPipeline.decodeDoctorInspection(data, fallbackProfile: .init())
        )

        XCTAssertFalse(inspection.report.profileExists)
        XCTAssertEqual(inspection.report.source, RepoEnvironmentProfileDoctor.detectedProfileSource)
        XCTAssertTrue(inspection.report.valid)
        XCTAssertFalse(inspection.usingDetectedFallback)
        XCTAssertEqual(inspection.profile.packageManagers, ["npm"])
        XCTAssertEqual(inspection.report.setupCommands.runnable, 1)
        XCTAssertEqual(inspection.report.testCommands.runnable, 1)
    }

    func testDoctorInspectionDecodesValidSavedProfileEnvelope() throws {
        let profile = RepoEnvironmentProfile(
            setupCommands: [
                RepoEnvironmentCommand(
                    id: "setup",
                    label: "Setup",
                    command: "npm ci",
                    reason: "Install dependencies."
                )
            ],
            testCommands: [
                RepoEnvironmentCommand(
                    id: "test",
                    label: "Test",
                    command: "npm test",
                    reason: "Run tests."
                )
            ],
            artifactPolicies: [
                RepoArtifactPolicy(
                    path: "node_modules",
                    strategy: .linkOrInstallFromLockfile,
                    reason: "Recreated from the lockfile."
                )
            ]
        )
        let report = RepoEnvironmentProfileDoctorReport(
            profilePath: "/repo/.burin/environment-profile.json",
            profileExists: true,
            source: RepoEnvironmentProfileDoctor.savedProfileSource,
            schemaVersion: 1,
            setupCommands: .init(total: 1, runnable: 1),
            testCommands: .init(total: 1, runnable: 1),
            artifactPolicies: 1
        )
        let data = try doctorEnvelopeData(report: report, profile: encodedJSONObject(profile))

        let inspection = try XCTUnwrap(
            EnvironmentPipeline.decodeDoctorInspection(data, fallbackProfile: .init())
        )

        XCTAssertTrue(inspection.report.profileExists)
        XCTAssertEqual(inspection.report.source, RepoEnvironmentProfileDoctor.savedProfileSource)
        XCTAssertTrue(inspection.report.valid)
        XCTAssertFalse(inspection.usingDetectedFallback)
        XCTAssertEqual(inspection.report.setupCommands, RepoEnvironmentProfileCommandSummary(total: 1, runnable: 1))
        XCTAssertEqual(inspection.report.testCommands, RepoEnvironmentProfileCommandSummary(total: 1, runnable: 1))
        XCTAssertEqual(inspection.report.artifactPolicies, 1)
    }

    func testDoctorInspectionFallsBackForEveryUndecodableProfileShape() throws {
        let fallback = detectedNPMProfile()
        let report = RepoEnvironmentProfileDoctorReport(
            profilePath: "/repo/.burin/environment-profile.json",
            profileExists: true,
            source: RepoEnvironmentProfileDoctor.savedProfileSource,
            schemaVersion: 1,
            issues: ["saved profile is invalid"]
        )
        let invalidProfiles: [Any] = [
            NSNull(),
            ["schemaVersion": 1, "serviceCommands": [["command": "make stack"]]]
        ]

        for invalidProfile in invalidProfiles {
            let data = try doctorEnvelopeData(
                report: report,
                profile: invalidProfile,
                // The Swift boundary must infer fallback from typed decode even
                // if an older pipeline omits the truthful flag.
                usingDetectedFallback: false
            )
            let inspection = try XCTUnwrap(
                EnvironmentPipeline.decodeDoctorInspection(data, fallbackProfile: fallback)
            )

            XCTAssertFalse(inspection.report.valid)
            XCTAssertTrue(inspection.usingDetectedFallback)
            XCTAssertEqual(inspection.profile, fallback)
        }
    }

    func testDoctorReportPreservesSharedValidatorSemantics() throws {
        let report = RepoEnvironmentProfileDoctorReport(
            profilePath: "/repo/.burin/environment-profile.json",
            profileExists: false,
            source: RepoEnvironmentProfileDoctor.detectedProfileSource,
            schemaVersion: 99,
            setupCommands: .init(total: 1, runnable: 0),
            artifactPolicies: 1,
            concurrencyGuards: 1,
            issues: [
                "schemaVersion must be 1, got 99.",
                "setupCommands[0].id must be a non-empty string.",
                "artifactPolicies[0].path must be a non-empty string.",
                "concurrencyGuards[0].system must be a non-empty string."
            ]
        )
        let data = try doctorEnvelopeData(report: report, profile: encodedJSONObject(RepoEnvironmentProfile()))

        let decoded = try XCTUnwrap(EnvironmentPipeline.decodeDoctorReport(data))

        XCTAssertEqual(decoded, report)
    }

    private func detectedNPMProfile() -> RepoEnvironmentProfile {
        RepoEnvironmentProfile(
            packageManagers: ["npm"],
            setupCommands: [
                RepoEnvironmentCommand(id: "setup", label: "Setup", command: "npm ci", reason: "Install")
            ],
            testCommands: [
                RepoEnvironmentCommand(id: "test", label: "Test", command: "npm test", reason: "Test")
            ]
        )
    }

    private func encodedJSONObject<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func doctorEnvelopeData(
        report: RepoEnvironmentProfileDoctorReport,
        profile: Any,
        usingDetectedFallback: Bool = false
    ) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "report": encodedJSONObject(report),
            "profile": profile,
            "usingDetectedFallback": usingDetectedFallback
        ])
    }
}

// MARK: - Fakes

private func makeFixtureRoot() throws -> String {
    let root = NSTemporaryDirectory() + "burin-env-profile-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    return root
}

private func write(_ contents: String, to path: String) throws {
    let parent = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    try contents.write(toFile: path, atomically: true, encoding: .utf8)
}
