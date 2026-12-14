import XCTest
@testable import BurinApp

@MainActor
final class TestRunnerServiceTests: XCTestCase {
    func testSaveConfigAndDetectLoadsSavedConfig() throws {
        let service = TestRunnerService.shared
        let originalConfig = service.config
        defer { service.config = originalConfig }

        let projectRoot = "/tmp/burin-test-runner-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        FileManager.default.createFile(atPath: projectRoot + "/Package.swift", contents: Data())

        let customConfig = TestRunnerConfig(
            testAllCommand: "just test",
            testFileCommand: "just test-file {file}",
            testSingleCommand: "just test-one {test}",
            isAutoDetected: false
        )
        service.config = customConfig
        service.saveConfig(projectRoot: projectRoot)

        service.config = nil
        service.detectTestRunner(projectRoot: projectRoot)

        XCTAssertEqual(service.config, customConfig)
    }

    func testDetectSwiftRunnerWithoutSavedConfig() throws {
        let service = TestRunnerService.shared
        let originalConfig = service.config
        defer { service.config = originalConfig }

        let projectRoot = "/tmp/burin-test-runner-swift-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        FileManager.default.createFile(atPath: projectRoot + "/Package.swift", contents: Data())
        service.config = nil

        service.detectTestRunner(projectRoot: projectRoot)

        XCTAssertEqual(service.config?.testAllCommand, "swift test")
        XCTAssertEqual(service.config?.testSingleCommand, "swift test --filter {test}")
    }

    func testInvalidPackageJSONDoesNotPreventFallbackDetection() throws {
        let service = TestRunnerService.shared
        let originalConfig = service.config
        defer { service.config = originalConfig }

        let projectRoot = "/tmp/burin-test-runner-node-invalid-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let invalidJSON = "{ not-json"
        try invalidJSON.write(toFile: projectRoot + "/package.json", atomically: true, encoding: .utf8)
        service.config = nil

        service.detectTestRunner(projectRoot: projectRoot)

        XCTAssertNil(service.config)
    }
}
