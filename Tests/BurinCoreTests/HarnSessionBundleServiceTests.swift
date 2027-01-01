import XCTest
@testable import BurinCore

final class HarnSessionBundleServiceTests: XCTestCase {
    func testDefaultBundleReaderRetainsTimeoutDiagnostics() async throws {
        let fixture = try SubprocessCaptureFixture(body: """
        assert sys.argv[1:3] == ["session", "import"]
        sys.stderr.write("partial-bundle-diagnostic")
        sys.stderr.flush()
        threading.Event().wait()
        """)
        defer { fixture.remove() }
        let service = HarnSessionBundleService(binaryResolver: { _ in fixture.executable.path })
        do {
            _ = try await service.importBundle(
                bundlePath: "fixture.json", outputPath: nil, projectRoot: fixture.directory.path, timeoutSeconds: 1
            )
            XCTFail("Expected timeout")
        } catch let error as HarnSessionBundleServiceError {
            guard case let .commandFailed(arguments, exitCode, output) = error else {
                return XCTFail("Expected command failure, got \(error)")
            }
            XCTAssertEqual(Array(arguments.prefix(2)), ["session", "import"])
            XCTAssertEqual(exitCode, -1)
            XCTAssertTrue(output.contains("Timed out while running harn"))
            XCTAssertTrue(output.contains("partial-bundle-diagnostic"))
        }
    }

    func testExportBuildsSanitizedHarnCommandAndParsesRedactionManifest() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let outputPath = tmp.appendingPathComponent("session.bundle.json").path
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { binaryPath, arguments, projectRoot, environment, _ in
                XCTAssertEqual(binaryPath, "/fake/harn")
                XCTAssertEqual(arguments, [
                    "session", "export", "/tmp/run.json", "--out", outputPath
                ])
                XCTAssertEqual(projectRoot, tmp.path)
                XCTAssertEqual(environment["HARN_PROJECT_ROOT"], tmp.path)
                do {
                    try Self.bundleJSON(mode: "sanitized")
                        .write(toFile: outputPath, atomically: true, encoding: .utf8)
                } catch {
                    XCTFail("failed to write fixture bundle: \(error)")
                    return HarnSessionBundleProcessResult(stdout: "", stderr: "\(error)", exitCode: 1)
                }
                return HarnSessionBundleProcessResult(stdout: outputPath, stderr: "", exitCode: 0)
            }
        )

        let result = try await service.exportBundle(
            runRecordPath: "/tmp/run.json",
            outputPath: outputPath,
            projectRoot: tmp.path
        )

        XCTAssertEqual(result.outputPath, outputPath)
        XCTAssertEqual(result.summary?.bundleID, "bundle_test")
        XCTAssertEqual(result.summary?.runRecordID, "run_test")
        XCTAssertEqual(result.summary?.mode, "sanitized")
        XCTAssertEqual(result.summary?.redactionEntryCount, 1)
        XCTAssertEqual(result.summary?.redactionEntries.first?.path, "$.source.persisted_path")
        XCTAssertEqual(result.summary?.redactionEntries.first?.redactionClass, "sensitive_field")
        XCTAssertEqual(result.summary?.replayHasRunRecord, true)
    }

    func testRedactionPreviewOfSanitizedBundleDoesNotReexport() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bundlePath = tmp.appendingPathComponent("sess.bundle.json").path
        try Self.bundleJSON(mode: "sanitized").write(toFile: bundlePath, atomically: true, encoding: .utf8)
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, _, _, _, _ in
                XCTFail("preview of a sanitized bundle must not call harn session export")
                return HarnSessionBundleProcessResult(stdout: "", stderr: "should not run", exitCode: 1)
            }
        )

        let result = try await service.redactionPreview(runRecordPath: bundlePath, projectRoot: tmp.path)

        XCTAssertNil(result.outputPath)
        XCTAssertEqual(result.summary?.mode, "sanitized")
        XCTAssertEqual(result.summary?.runRecordID, "run_test")
        XCTAssertEqual(result.summary?.sourceStatus, "completed")
        XCTAssertEqual(result.summary?.redactionEntryCount, 1)
        XCTAssertEqual(result.summary?.redactionEntries.first?.redactionClass, "sensitive_field")
        XCTAssertEqual(result.summary?.redactionEntries.first?.action, "replaced")
    }

    func testRedactionPreviewOfLocalBundleExportsEmbeddedRunRecord() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bundlePath = tmp.appendingPathComponent("local.bundle.json").path
        try Self.bundleJSON(mode: "local").write(toFile: bundlePath, atomically: true, encoding: .utf8)
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, arguments, _, _, _ in
                XCTAssertEqual(arguments.first, "session")
                XCTAssertEqual(arguments.dropFirst().first, "export")
                let staged = arguments.dropFirst(2).first ?? ""
                XCTAssertNotEqual(staged, bundlePath)
                XCTAssertTrue(staged.contains("burin-preview-run-"))
                return HarnSessionBundleProcessResult(
                    stdout: Self.bundleJSON(mode: "sanitized"),
                    stderr: "",
                    exitCode: 0
                )
            }
        )

        let result = try await service.redactionPreview(runRecordPath: bundlePath, projectRoot: tmp.path)
        XCTAssertEqual(result.summary?.mode, "sanitized")
    }

    func testExportOfSessionBundleIsDenied() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bundlePath = tmp.appendingPathComponent("sess.bundle.json").path
        try Self.bundleJSON(mode: "sanitized").write(toFile: bundlePath, atomically: true, encoding: .utf8)
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, _, _, _, _ in
                XCTFail("export of a session bundle must not call harn session export")
                return HarnSessionBundleProcessResult(stdout: "", stderr: "should not run", exitCode: 1)
            }
        )

        do {
            _ = try await service.exportBundle(
                runRecordPath: bundlePath,
                outputPath: tmp.appendingPathComponent("out.bundle.json").path,
                projectRoot: tmp.path
            )
            XCTFail("export of a session bundle should throw")
        } catch let error as HarnSessionBundleServiceError {
            guard case .invalidBundle(let reason) = error else {
                return XCTFail("expected invalidBundle, got \(error)")
            }
            XCTAssertTrue(reason.contains("not a session bundle"))
        }
    }

    func testRedactionPreviewUsesStdoutWithoutWritingBundle() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, arguments, _, _, _ in
                XCTAssertEqual(arguments, ["session", "export", "/tmp/run.json"])
                return HarnSessionBundleProcessResult(
                    stdout: Self.bundleJSON(mode: "sanitized"),
                    stderr: "",
                    exitCode: 0
                )
            }
        )

        let result = try await service.redactionPreview(runRecordPath: "/tmp/run.json", projectRoot: tmp.path)

        XCTAssertNil(result.outputPath)
        XCTAssertEqual(result.summary?.redactionEntryCount, 1)
    }

    func testExportNormalizesRelativeOutputPathAgainstProjectRoot() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent("bundles"),
            withIntermediateDirectories: true
        )
        let relativeOutputPath = "bundles/session.bundle.json"
        let absoluteOutputPath = tmp.appendingPathComponent(relativeOutputPath).path
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, arguments, _, _, _ in
                XCTAssertEqual(arguments, [
                    "session", "export", "/tmp/run.json", "--out", relativeOutputPath
                ])
                do {
                    try Self.bundleJSON(mode: "sanitized")
                        .write(toFile: absoluteOutputPath, atomically: true, encoding: .utf8)
                } catch {
                    XCTFail("failed to write fixture bundle: \(error)")
                    return HarnSessionBundleProcessResult(stdout: "", stderr: "\(error)", exitCode: 1)
                }
                return HarnSessionBundleProcessResult(stdout: relativeOutputPath, stderr: "", exitCode: 0)
            }
        )

        let result = try await service.exportBundle(
            runRecordPath: "/tmp/run.json",
            outputPath: relativeOutputPath,
            projectRoot: tmp.path
        )

        XCTAssertEqual(result.outputPath, absoluteOutputPath)
        XCTAssertEqual(result.summary?.bundleID, "bundle_test")
    }

    func testImportReturnsPrintedRunRecordPath() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let importedPath = tmp.appendingPathComponent("imported-run.json").path
        let bundlePath = tmp.appendingPathComponent("input.bundle.json").path
        try Self.bundleJSON(mode: "sanitized").write(toFile: bundlePath, atomically: true, encoding: .utf8)
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, arguments, _, _, _ in
                XCTAssertEqual(arguments, [
                    "session", "import", bundlePath, "--out", importedPath
                ])
                return HarnSessionBundleProcessResult(stdout: "\(importedPath)\n", stderr: "", exitCode: 0)
            }
        )

        let result = try await service.importBundle(
            bundlePath: bundlePath,
            outputPath: importedPath,
            projectRoot: tmp.path
        )

        XCTAssertEqual(result.outputPath, importedPath)
        XCTAssertEqual(result.summary?.runRecordID, "run_test")
    }

    func testImportNormalizesRelativePrintedRunRecordPath() async throws {
        let tmp = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bundlePath = tmp.appendingPathComponent("input.bundle.json").path
        try Self.bundleJSON(mode: "sanitized").write(toFile: bundlePath, atomically: true, encoding: .utf8)
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, _, _, _, _ in
                HarnSessionBundleProcessResult(
                    stdout: ".harn-runs/imported-run.json\n",
                    stderr: "",
                    exitCode: 0
                )
            }
        )

        let result = try await service.importBundle(
            bundlePath: bundlePath,
            outputPath: nil,
            projectRoot: tmp.path
        )

        XCTAssertEqual(result.outputPath, tmp.appendingPathComponent(".harn-runs/imported-run.json").path)
    }

    func testCommandFailureIncludesStderr() async {
        let service = HarnSessionBundleService(
            binaryResolver: { _ in "/fake/harn" },
            commandRunner: { _, _, _, _, _ in
                HarnSessionBundleProcessResult(stdout: "", stderr: "invalid session bundle", exitCode: 1)
            }
        )

        do {
            _ = try await service.importBundle(
                bundlePath: "/tmp/bad.bundle.json", outputPath: nil, projectRoot: "/tmp"
            )
            XCTFail("importBundle should throw")
        } catch let error as HarnSessionBundleServiceError {
            XCTAssertEqual(
                error,
                .commandFailed(
                    arguments: ["session", "import", "/tmp/bad.bundle.json"],
                    exitCode: 1,
                    output: "invalid session bundle"
                )
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    private static func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-session-bundle-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func bundleJSON(mode: String) -> String {
        """
        {
          "_type": "harn_session_bundle",
          "schema_version": 1,
          "bundle_id": "bundle_test",
          "created_at": "2026-05-13T00:00:00Z",
          "producer": {
            "name": "harn",
            "version": "0.8.14",
            "schema_id": "https://harnlang.com/schemas/session-bundle.v1.json"
          },
          "source": {
            "kind": "run_record",
            "run_record_id": "run_test",
            "workflow_id": "workflow_test",
            "task": "Test",
            "status": "completed"
          },
          "runtime": {
            "harn_version": "0.8.14",
            "provider_models": [],
            "metadata": {}
          },
          "transcript": {
            "sections": []
          },
          "tools": {
            "schemas": [],
            "calls": []
          },
          "permissions": [],
          "replay": {
            "run_record": {
              "_type": "run_record",
              "id": "run_test"
            }
          },
          "redaction": {
            "mode": "\(mode)",
            "policy": "test",
            "placeholder": "[redacted]",
            "unsafe_secret_markers_rejected": true,
            "entries": [
              {
                "path": "$.source.persisted_path",
                "class": "sensitive_field",
                "action": "replaced",
                "replacement": "[redacted]"
              }
            ]
          },
          "attachments": [],
          "metadata": {}
        }
        """
    }
}
