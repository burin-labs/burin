import Foundation
import XCTest
@testable import BurinApp

@MainActor
final class EditorLargeFilePerfTests: XCTestCase {
    private let firstRenderP95Threshold: TimeInterval = 0.50
    private let scrollP95Threshold: TimeInterval = 0.10
    private let editP95Threshold: TimeInterval = 0.45

    override func setUpWithError() throws {
        try super.setUpWithError()
        let environment = ProcessInfo.processInfo.environment
        let runPerfTests = environment["BURIN_RUN_PERF_TESTS"] == "1"
            || environment["BURIN_STRICT_PERF"] == "1"
        try XCTSkipUnless(
            runPerfTests,
            "Large-file editor performance tests are wall-clock profiling tests. Set BURIN_RUN_PERF_TESTS=1 to run them."
        )
    }

    func testLargeHarnFirstScreenRenderPerformance() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let samples = collectSamples(label: "first-render") {
            let harness = EditorLargeFileHarness(content: content)
            return measureElapsed {
                harness.renderFirstScreen()
            }
        }

        assertThresholds(
            samples,
            label: "first render",
            p95Threshold: firstRenderP95Threshold
        )
    }

    func testLargeHarnScrollPerformance() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let samples = collectSamples(label: "scroll-1000-lines") {
            let harness = EditorLargeFileHarness(content: content)
            harness.renderFirstScreen()
            return measureElapsed {
                harness.scrollDown(lines: 1000)
            }
        }

        assertThresholds(
            samples,
            label: "scroll 1000 lines",
            p95Threshold: scrollP95Threshold
        )
    }

    func testLargeHarnEditPerformance() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let samples = collectSamples(label: "edit-at-end") {
            let harness = EditorLargeFileHarness(content: content)
            harness.renderFirstScreen()
            return measureElapsed {
                harness.insertAtEnd("\n// perf edit\n")
            }
        }

        assertThresholds(
            samples,
            label: "edit at end",
            p95Threshold: editP95Threshold
        )
    }

    /// One typed character in the middle of the file, then the highlight pass
    /// the editor schedules for it. `insertAtEnd` alone never reaches syntax
    /// coloring, which runs on the next main-queue turn.
    func testLargeFileKeystrokeHighlightPerformance() throws {
        let fixtures = [
            ("harn", try loadFixture(minimumLineCount: 3_500)),
            ("swift", try loadFixture(
                path: "Sources/BurinApp/Views/Editor/Core/NativeCodeEditorView.swift",
                minimumLineCount: 3_500
            ))
        ]
        for (language, content) in fixtures {
            let samples = collectSamples(label: "keystroke-highlight-\(language)") {
                let harness = EditorLargeFileHarness(content: content, language: language)
                harness.renderFirstScreen()
                return measureElapsed {
                    harness.typeInMiddle("x")
                }
            }
            assertThresholds(samples, label: "keystroke highlight \(language)", p95Threshold: editP95Threshold)
        }
    }

    private func loadFixture(
        path: String = "Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn",
        minimumLineCount: Int
    ) throws -> String {
        let url = try repositoryRoot()
            .appendingPathComponent(path)
        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        guard !lines.isEmpty else { return content }

        var expanded: [Substring] = []
        while expanded.count < minimumLineCount {
            expanded.append(contentsOf: lines)
        }

        return expanded.prefix(minimumLineCount).joined(separator: "\n")
    }

    private func collectSamples(
        label: String,
        warmupIterations: Int = 1,
        measuredIterations: Int = 5,
        operation: () -> TimeInterval
    ) -> [TimeInterval] {
        var samples: [TimeInterval] = []

        for iteration in 0..<(warmupIterations + measuredIterations) {
            let duration = operation()
            if iteration >= warmupIterations {
                samples.append(duration)
            }
        }

        let sorted = samples.sorted()
        let p50 = percentile(sorted, 0.50)
        let p95 = percentile(sorted, 0.95)
        let summary = """
        [EditorLargeFilePerf] \(label)
        samples=\(sorted.map { String(format: "%.3f", $0) }.joined(separator: ", "))
        p50=\(String(format: "%.3f", p50))
        p95=\(String(format: "%.3f", p95))
        """
        FileHandle.standardError.write(Data("\(summary)\n".utf8))
        XCTContext.runActivity(named: "Perf samples: \(label)") { activity in
            activity.add(XCTAttachment(string: summary))
        }
        return sorted
    }

    private func measureElapsed(_ operation: () -> Void) -> TimeInterval {
        let clock = ContinuousClock()
        let start = clock.now
        operation()
        return start.duration(to: clock.now).timeInterval
    }

    private func assertThresholds(
        _ samples: [TimeInterval],
        label: String,
        p95Threshold: TimeInterval
    ) {
        let p95 = percentile(samples, 0.95)
        // Wall-clock UI perf tests are sensitive to scheduler noise, especially
        // when `npm test` runs Swift, site, server, and burin-portal tests in
        // parallel. Keep a stricter opt-in mode for workstation profiling while
        // making the default gate stable enough to catch broad regressions.
        let multiplier = perfBudgetMultiplier()
        let effectiveThreshold = p95Threshold * multiplier
        XCTAssertLessThanOrEqual(
            p95,
            effectiveThreshold,
            "\(label) p95 \(String(format: "%.3f", p95))s exceeded threshold \(String(format: "%.3f", effectiveThreshold))s (base=\(String(format: "%.3f", p95Threshold))s, multiplier=\(String(format: "%.1fx", multiplier)))"
        )
    }

    /// Returns `1.0` for strict local profiling (`BURIN_STRICT_PERF=1`), a
    /// modest local multiplier for normal parallel test runs, and a wider CI
    /// budget for noisier GitHub Actions macOS runners.
    private func perfBudgetMultiplier() -> Double {
        let environment = ProcessInfo.processInfo.environment
        if environment["BURIN_STRICT_PERF"] == "1" {
            return 1.0
        }
        return environment["CI"] == "true" ? 3.0 : 1.5
    }

    private func percentile(_ samples: [TimeInterval], _ percentile: Double) -> TimeInterval {
        guard !samples.isEmpty else { return 0 }
        let index = Int((Double(samples.count - 1) * percentile).rounded())
        return samples[max(0, min(index, samples.count - 1))]
    }

    private func repositoryRoot() throws -> URL {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

        while !fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            let parent = dir.deletingLastPathComponent()
            guard parent.path != dir.path else {
                throw NSError(domain: "EditorLargeFilePerfTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not locate repository root from \(#filePath)"
                ])
            }
            dir = parent
        }

        return dir
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
    }
}
