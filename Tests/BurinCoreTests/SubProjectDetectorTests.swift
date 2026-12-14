//
//  SubProjectDetectorTests.swift
//  BurinCoreTests
//
//  Tests for SubProjectDetector: marker detection, depth limiting, name extraction.
//

import XCTest
@testable import BurinCore

final class SubProjectDetectorTests: XCTestCase {

    private var tempDir: String!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-subproject-test-\(UUID().uuidString)"
        try fm.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? fm.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - Basic detection

    func testDetectsPackageJson() throws {
        let pkg = """
        {"name": "my-app", "version": "1.0.0"}
        """
        try pkg.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "my-app")
        XCTAssertEqual(results[0].language, "typescript")
        XCTAssertEqual(results[0].projectMarker, "package.json")
    }

    func testDetectsCargoToml() throws {
        let cargo = """
        [package]
        name = "my-crate"
        version = "0.1.0"
        """
        try cargo.write(
            toFile: (tempDir as NSString).appendingPathComponent("Cargo.toml"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "my-crate")
        XCTAssertEqual(results[0].language, "rust")
    }

    func testDetectsGoMod() throws {
        let gomod = "module github.com/user/myapp\n\ngo 1.21\n"
        try gomod.write(
            toFile: (tempDir as NSString).appendingPathComponent("go.mod"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "github.com/user/myapp")
        XCTAssertEqual(results[0].language, "go")
    }

    func testDetectsPackageSwift() throws {
        try "// swift-tools-version:5.9\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("Package.swift"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "swift")
        XCTAssertEqual(results[0].projectMarker, "Package.swift")
    }

    func testDetectsPyprojectToml() throws {
        try "[project]\nname = \"mylib\"\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("pyproject.toml"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "python")
    }

    func testDetectsSetupPy() throws {
        try "from setuptools import setup\nsetup()\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("setup.py"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "python")
    }

    func testDetectsBuildGradleKts() throws {
        try "plugins { id(\"java\") }\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("build.gradle.kts"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "java")
    }

    func testDetectsPomXml() throws {
        try "<project></project>\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("pom.xml"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "java")
    }

    func testDetectsCMakeLists() throws {
        try "cmake_minimum_required(VERSION 3.20)\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("CMakeLists.txt"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "c")
    }

    func testDetectsGemfile() throws {
        try "source 'https://rubygems.org'\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("Gemfile"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "ruby")
    }

    func testDetectsComposerJson() throws {
        let composer = """
        {"name": "vendor/my-php-lib"}
        """
        try composer.write(
            toFile: (tempDir as NSString).appendingPathComponent("composer.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].language, "php")
        XCTAssertEqual(results[0].name, "vendor/my-php-lib")
    }

    // MARK: - Nested sub-projects (monorepo)

    func testDetectsNestedSubProjects() throws {
        // Root has package.json
        try "{\"name\": \"root\"}".write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )
        // packages/server has package.json
        let serverDir = (tempDir as NSString).appendingPathComponent("packages/server")
        try fm.createDirectory(atPath: serverDir, withIntermediateDirectories: true)
        try "{\"name\": \"@myapp/server\"}".write(
            toFile: (serverDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )
        // packages/client has package.json
        let clientDir = (tempDir as NSString).appendingPathComponent("packages/client")
        try fm.createDirectory(atPath: clientDir, withIntermediateDirectories: true)
        try "{\"name\": \"@myapp/client\"}".write(
            toFile: (clientDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 3)
        let names = results.map(\.name)
        XCTAssertTrue(names.contains("root"))
        XCTAssertTrue(names.contains("@myapp/server"))
        XCTAssertTrue(names.contains("@myapp/client"))
    }

    // MARK: - Depth limiting

    func testRespectsMaxDepth() throws {
        // Create a sub-project at depth 3 (should not be found with default maxDepth=2)
        let deepDir = (tempDir as NSString).appendingPathComponent("a/b/c")
        try fm.createDirectory(atPath: deepDir, withIntermediateDirectories: true)
        try "{\"name\": \"deep\"}".write(
            toFile: (deepDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir, maxDepth: 2)
        XCTAssertTrue(results.isEmpty, "Should not find sub-project at depth 3")
    }

    func testCustomMaxDepthAllowsDeeperScan() throws {
        let deepDir = (tempDir as NSString).appendingPathComponent("a/b/c")
        try fm.createDirectory(atPath: deepDir, withIntermediateDirectories: true)
        try "{\"name\": \"deep\"}".write(
            toFile: (deepDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir, maxDepth: 4)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "deep")
    }

    // MARK: - Excluded directories

    func testSkipsNodeModules() throws {
        let nmDir = (tempDir as NSString).appendingPathComponent("node_modules/some-dep")
        try fm.createDirectory(atPath: nmDir, withIntermediateDirectories: true)
        try "{\"name\": \"some-dep\"}".write(
            toFile: (nmDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)
        XCTAssertTrue(results.isEmpty)
    }

    func testSkipsVendorDirectory() throws {
        let vendorDir = (tempDir as NSString).appendingPathComponent("vendor/lib")
        try fm.createDirectory(atPath: vendorDir, withIntermediateDirectories: true)
        try "source 'https://rubygems.org'\n".write(
            toFile: (vendorDir as NSString).appendingPathComponent("Gemfile"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)
        XCTAssertTrue(results.isEmpty)
    }

    func testSkipsHiddenDirectories() throws {
        let hiddenDir = (tempDir as NSString).appendingPathComponent(".hidden")
        try fm.createDirectory(atPath: hiddenDir, withIntermediateDirectories: true)
        try "{\"name\": \"hidden\"}".write(
            toFile: (hiddenDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Deduplication

    func testDeduplicatesSameDirectory() throws {
        // A directory with both pyproject.toml and setup.py should only appear once
        try "[project]\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("pyproject.toml"),
            atomically: true, encoding: .utf8
        )
        try "from setuptools import setup\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("setup.py"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)
        XCTAssertEqual(results.count, 1, "Same directory should not appear twice")
    }

    // MARK: - Empty directory

    func testEmptyDirectoryReturnsNoResults() {
        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Results are sorted

    func testResultsSortedByPath() throws {
        let dirs = ["zeta", "alpha", "beta"]
        for name in dirs {
            let dir = (tempDir as NSString).appendingPathComponent(name)
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try "module example.com/\(name)\n".write(
                toFile: (dir as NSString).appendingPathComponent("go.mod"),
                atomically: true, encoding: .utf8
            )
        }

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results[0].path < results[1].path)
        XCTAssertTrue(results[1].path < results[2].path)
    }

    // MARK: - Name fallback

    func testFallsBackToDirectoryNameWhenNoNameInManifest() throws {
        // package.json without a "name" field
        try "{}".write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)
        XCTAssertEqual(results.count, 1)
        // Name should be the directory name (last component of tempDir)
        XCTAssertEqual(results[0].name, (tempDir as NSString).lastPathComponent)
    }

    // MARK: - SubProject struct

    func testSubProjectEquatable() {
        let a = SubProject(path: "/a", name: "a", language: "go", projectMarker: "go.mod")
        let b = SubProject(path: "/a", name: "a", language: "go", projectMarker: "go.mod")
        let c = SubProject(path: "/b", name: "b", language: "rust", projectMarker: "Cargo.toml")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    func testTomlKeyMatchDoesNotMatchPrefix() throws {
        // "name_override" should NOT match when looking for "name"
        let cargo = """
        [package]
        name_override = "wrong"
        name = "correct"
        version = "0.1.0"
        """
        try cargo.write(
            toFile: (tempDir as NSString).appendingPathComponent("Cargo.toml"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "correct")
    }

    func testTomlKeyMatchWithNoSpaceBeforeEquals() throws {
        let cargo = """
        [package]
        name="no-spaces"
        version = "0.1.0"
        """
        try cargo.write(
            toFile: (tempDir as NSString).appendingPathComponent("Cargo.toml"),
            atomically: true, encoding: .utf8
        )

        let detector = SubProjectDetector()
        let results = detector.detect(root: tempDir)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "no-spaces")
    }
}
