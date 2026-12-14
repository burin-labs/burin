//
//  TestFilterDetectorTests.swift
//  BurinCoreTests
//

@testable import BurinCore
import XCTest

final class TestFilterDetectorTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "burin-test-filter-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testDetectsPytestFileFilter() {
        let files = [file("pyproject.toml"), file("tests/test_calc.py")]

        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["python -m pytest": "Python tests"],
            detectedTestCommand: nil,
            files: files
        )

        XCTAssertEqual(template, "{file}")
    }

    func testDetectsSwiftPMFilter() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["swift": "swift test"],
            detectedTestCommand: nil,
            files: [file("Package.swift"), file("Tests/AppTests/AppTests.swift")]
        )

        XCTAssertEqual(template, "--filter {testClass}")
    }

    func testDetectsGradleFilter() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["gradle": "gradle test"],
            detectedTestCommand: nil,
            files: [file("build.gradle.kts"), file("src/test/kotlin/FooTest.kt")]
        )

        XCTAssertEqual(template, "--tests *{testClass}")
    }

    func testDetectsGradleWrapperFilterFromConfigAlias() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["wrapper": "./gradlew test"],
            detectedTestCommand: nil,
            files: [file("src/test/kotlin/FooTest.kt")]
        )

        XCTAssertEqual(template, "--tests *{testClass}")
    }

    func testDetectsCTestFilter() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["ctest": "cmake --build build && cd build && ctest --output-on-failure"],
            detectedTestCommand: nil,
            files: [file("CMakeLists.txt"), file("tests/foo_test.cpp")]
        )

        XCTAssertEqual(template, "-R {testName}")
    }

    func testDetectsVitestFilterFromPackageScript() throws {
        try """
        {"scripts":{"test":"vitest run"}}
        """.write(toFile: path("package.json"), atomically: true, encoding: .utf8)

        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["test": "pnpm test"],
            detectedTestCommand: nil,
            files: [file("package.json"), file("src/app.test.ts")]
        )

        XCTAssertEqual(template, "-- {file}")
    }

    func testDetectsGoPackageFilter() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["go": "go test ./..."],
            detectedTestCommand: nil,
            files: [file("go.mod"), file("pkg/calc/calc_test.go")]
        )

        XCTAssertEqual(template, "./{dir}/")
    }

    func testShortAliasesDoNotMatchInsideUnrelatedRunnerNames() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["cargo": "cargo test"],
            detectedTestCommand: nil,
            files: []
        )

        XCTAssertNil(template, "the go alias must not match the substring inside cargo")
    }

    func testUnknownRunnerHasExplicitFullSuiteFallback() {
        let template = TestFilterDetector.detect(
            projectRoot: tempDir,
            testCommands: ["custom": "custom-test-runner"],
            detectedTestCommand: nil,
            files: [file("src/Widget.custom")]
        )

        XCTAssertNil(template, "unknown runners should surface no filter template so callers run the full suite")
    }

    func testApplyStoresDetectedFilterInScanResult() {
        var scanResult = ScanResult(
            project: ProjectMetadata(
                rootPath: tempDir,
                testCommands: ["ctest": "ctest --output-on-failure"]
            ),
            folders: [],
            files: [file("CMakeLists.txt"), file("tests/foo_test.cpp")],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )

        TestFilterDetector.apply(to: &scanResult, projectRoot: tempDir)

        XCTAssertEqual(scanResult.project.detectedTestFilterTemplate, "-R {testName}")
    }

    private func path(_ relativePath: String) -> String {
        (tempDir as NSString).appendingPathComponent(relativePath)
    }

    private func file(_ relativePath: String) -> FileRecord {
        FileRecord(
            id: relativePath,
            relativePath: relativePath,
            fileName: (relativePath as NSString).lastPathComponent,
            language: (relativePath as NSString).pathExtension
        )
    }
}
