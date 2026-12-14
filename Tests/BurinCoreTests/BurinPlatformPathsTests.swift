import XCTest
@testable import BurinCore

final class BurinPlatformPathsTests: XCTestCase {
    /// A production process: no XCTest markers, and a process name that is not a
    /// test runner. Every assertion about the shipped path uses this, because
    /// the process running these assertions reads as a test on every signal.
    private let productionProcessName = "burin"

    func testUserStateDirectoryIsOwnedByBurinHome() {
        let environment = ["BURIN_HOME": "/tmp/burin-owned-home"]

        XCTAssertEqual(
            BurinPlatformPaths.userStateDirectory(environment: environment),
            "/tmp/burin-owned-home/agent-context"
        )
    }

    func testBurinDirectoryHonorsBurinHome() {
        let environment = [
            "BURIN_HOME": "/tmp/custom-burin",
            "HOME": "/Users/example"
        ]

        XCTAssertEqual(
            BurinPlatformPaths.burinDirectory(environment: environment),
            "/tmp/custom-burin"
        )
        XCTAssertEqual(
            BurinPlatformPaths.burinFile("mcp.json", environment: environment),
            "/tmp/custom-burin/mcp.json"
        )
        XCTAssertEqual(
            BurinPlatformPaths.burinFile("workspaces/project.json", environment: environment),
            "/tmp/custom-burin/workspaces/project.json"
        )
    }

    // MARK: - The shipped, non-test path

    /// The production branch, pinned exactly. This is the assertion the ambient
    /// canary below cannot make: it runs inside a test process, so it names the
    /// non-test inputs explicitly instead of inheriting them.
    func testBurinDirectoryFallsBackToHomeDotBurinOutsideATestProcess() {
        let environment = [
            "BURIN_HOME": "",
            "HOME": "/Users/example"
        ]

        XCTAssertEqual(
            BurinPlatformPaths.burinDirectory(
                environment: environment,
                processName: productionProcessName
            ),
            "/Users/example/.burin"
        )
        XCTAssertEqual(
            BurinPlatformPaths.burinHomeDecision(
                environment: environment,
                processName: productionProcessName
            ),
            .userHome
        )
    }

    /// A production process with nothing set at all still resolves the user's
    /// own home. The test-process term is a targeted redirect, not a blanket
    /// one, so it must not fire here.
    func testProductionProcessWithNoEnvironmentResolvesTheUserHome() {
        XCTAssertEqual(
            BurinPlatformPaths.burinHomeDecision(
                environment: [:],
                processName: productionProcessName
            ),
            .userHome
        )
    }

    /// `BURIN_HOME` keeps its precedence on every surface, test or not. There is
    /// no second rule for naming a root.
    func testExplicitBurinHomeWinsInBothProcessKinds() {
        for processName in [productionProcessName, "xctest"] {
            XCTAssertEqual(
                BurinPlatformPaths.burinHomeDecision(
                    environment: ["BURIN_HOME": "/tmp/named-root"],
                    processName: processName
                ),
                .explicitOverride("/tmp/named-root"),
                "BURIN_HOME must win for processName \(processName)"
            )
        }
    }

    // MARK: - The test-process term

    /// Each XCTest signal, on its own, redirects a process that named no root.
    func testEachTestProcessSignalRedirectsAwayFromTheUserHome() {
        struct Signal {
            let label: String
            let environment: [String: String]
            let processName: String
        }

        let cases = [
            Signal(label: "process name", environment: [:], processName: "xctest-runner"),
            Signal(
                label: "XCTestConfigurationFilePath",
                environment: ["XCTestConfigurationFilePath": "/tmp/a.plist"],
                processName: "burin"
            ),
            Signal(
                label: "XCTestBundlePath",
                environment: ["XCTestBundlePath": "/tmp/a.xctest"],
                processName: "burin"
            )
        ]

        for signal in cases {
            XCTAssertEqual(
                BurinPlatformPaths.burinHomeDecision(
                    environment: signal.environment,
                    processName: signal.processName
                ),
                .testProcessSandbox,
                "\(signal.label) must read as a test process"
            )
        }
    }

    /// A test that genuinely wants the developer's real state opts back in.
    func testOptInReturnsATestProcessToTheUserHome() {
        XCTAssertEqual(
            BurinPlatformPaths.burinHomeDecision(
                environment: [BurinPlatformPaths.realBurinHomeTestOptInEnvironmentKey: "1"],
                processName: "xctest"
            ),
            .userHome
        )
        XCTAssertEqual(
            BurinPlatformPaths.burinHomeDecision(
                environment: [BurinPlatformPaths.realBurinHomeTestOptInEnvironmentKey: "0"],
                processName: "xctest"
            ),
            .testProcessSandbox
        )
    }

    func testSandboxDirectoryIsKeyedByProcess() {
        XCTAssertEqual(
            BurinPlatformPaths.testProcessSandboxDirectory(
                temporaryDirectory: "/var/folders/tmp",
                processIdentifier: 4321
            ),
            "/var/folders/tmp/burin-test-home/4321"
        )
        XCTAssertNotEqual(
            BurinPlatformPaths.testProcessSandboxDirectory(
                temporaryDirectory: "/var/folders/tmp",
                processIdentifier: 4321
            ),
            BurinPlatformPaths.testProcessSandboxDirectory(
                temporaryDirectory: "/var/folders/tmp",
                processIdentifier: 8765
            )
        )
    }

    // MARK: - The ambient canary

    /// The falsifier for the general defect behind #6328: this process, using
    /// its own real signals, must not resolve the developer's real `~/.burin`.
    ///
    /// `BURIN_HOME` and the opt-in are stripped from the inherited environment
    /// so a variable that happened to be set in the developer's shell cannot
    /// satisfy this vacuously.
    func testThisTestProcessDoesNotResolveTheRealBurinHome() {
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "BURIN_HOME")
        environment.removeValue(forKey: BurinPlatformPaths.realBurinHomeTestOptInEnvironmentKey)

        XCTAssertEqual(
            BurinPlatformPaths.burinHomeDecision(environment: environment),
            .testProcessSandbox,
            "a test process that named no root must be redirected"
        )

        let resolved = BurinPlatformPaths.burinDirectory(environment: environment)
        let realBurinHome = (BurinPlatformPaths.homeDirectory(environment: environment) as NSString)
            .appendingPathComponent(".burin")
        XCTAssertNotEqual(
            resolved,
            realBurinHome,
            "test state must not land in the developer's real ~/.burin"
        )
        XCTAssertFalse(
            resolved.hasPrefix(realBurinHome + "/"),
            "test state must not land under the developer's real ~/.burin"
        )
    }

    /// The redirect provisions the root it hands back, because callers that
    /// reached the real `~/.burin` found an existing directory.
    func testTheAmbientSandboxRootExists() throws {
        try XCTSkipUnless(
            BurinPlatformPaths.burinHomeDecision() == .testProcessSandbox,
            "this process named its own root"
        )

        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: BurinPlatformPaths.burinDirectory,
                isDirectory: &isDirectory
            )
        )
        XCTAssertTrue(isDirectory.boolValue)
    }
}
