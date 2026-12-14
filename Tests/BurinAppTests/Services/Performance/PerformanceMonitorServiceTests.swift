//
//  PerformanceMonitorServiceTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp

@MainActor
final class PerformanceMonitorServiceTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        // Each test gets a clean recorder so prior cases don't leak samples.
        ParseTimeRecorder.shared.reset()
        ParseTimeRecorder.shared.setEnabled(false)
        CanvasFramePacingRecorder.shared.reset()
        CanvasFramePacingRecorder.shared.setEnabled(false)
        DashboardWidgetRuntime.shared.resetForTests()
        // Stop any prior service state.
        PerformanceMonitorService.shared.stop()
    }

    override func tearDown() async throws {
        PerformanceMonitorService.shared.stop()
        ParseTimeRecorder.shared.reset()
        ParseTimeRecorder.shared.setEnabled(false)
        CanvasFramePacingRecorder.shared.reset()
        CanvasFramePacingRecorder.shared.setEnabled(false)
        DashboardWidgetRuntime.shared.resetForTests()
        try await super.tearDown()
    }

    func testStartActivatesParseRecorder() {
        XCTAssertFalse(ParseTimeRecorder.shared.isEnabled)
        PerformanceMonitorService.shared.start()
        XCTAssertTrue(PerformanceMonitorService.shared.isActive)
        XCTAssertTrue(ParseTimeRecorder.shared.isEnabled)
        XCTAssertTrue(CanvasFramePacingRecorder.shared.isEnabled)
    }

    func testStopDeactivatesAndClearsBuffer() {
        PerformanceMonitorService.shared.start()
        ParseTimeRecorder.shared.record(language: "ts", durationSeconds: 0.005, byteCount: 100)
        XCTAssertEqual(ParseTimeRecorder.shared.samples().count, 1)

        PerformanceMonitorService.shared.stop()
        XCTAssertFalse(PerformanceMonitorService.shared.isActive)
        XCTAssertFalse(ParseTimeRecorder.shared.isEnabled)
        XCTAssertFalse(CanvasFramePacingRecorder.shared.isEnabled)
        XCTAssertEqual(ParseTimeRecorder.shared.samples().count, 0)
        XCTAssertEqual(CanvasFramePacingRecorder.shared.samples().count, 0)
    }

    func testStartIsIdempotent() {
        PerformanceMonitorService.shared.start()
        PerformanceMonitorService.shared.start()
        PerformanceMonitorService.shared.start()
        XCTAssertTrue(PerformanceMonitorService.shared.isActive)
        XCTAssertTrue(ParseTimeRecorder.shared.isEnabled)
    }

    func testCollectSnapshotIncludesProcessResources() {
        PerformanceMonitorService.shared.start()
        let snap = PerformanceMonitorService.shared.collectSnapshot()
        XCTAssertGreaterThan(snap.resource.residentBytes, 0, "running test process must have RSS > 0")
    }

    func testCollectSnapshotIncludesParseAggregates() {
        PerformanceMonitorService.shared.start()
        let source = "function add(a: number, b: number) { return a + b }"
        _ = EditorASTHelper.extractScopes(from: source, extension: "ts")

        let snap = PerformanceMonitorService.shared.collectSnapshot()
        XCTAssertFalse(snap.parseStats.isEmpty)
        XCTAssertEqual(snap.parseStats.first?.language, "ts")
    }

    func testCollectSnapshotIncludesWidgetRuntimeDiagnostics() {
        DashboardWidgetRuntime.shared.setHomeVisible(true)
        PerformanceMonitorService.shared.start()

        let snap = PerformanceMonitorService.shared.collectSnapshot()

        XCTAssertTrue(snap.widgetRuntime.isHomeVisible)
        XCTAssertEqual(snap.widgetRuntime.maxActiveWidgetInstances, 1)
    }

    func testCollectSnapshotIncludesCanvasFramePacing() {
        PerformanceMonitorService.shared.start()
        CanvasFramePacingRecorder.shared.record(durationSeconds: 0.010)
        CanvasFramePacingRecorder.shared.record(durationSeconds: 0.050)

        let snap = PerformanceMonitorService.shared.collectSnapshot()

        XCTAssertEqual(snap.canvasFrames.sampleCount, 2)
        XCTAssertEqual(snap.canvasFrames.slowFrameCount, 1)
        XCTAssertEqual(snap.canvasFrames.p95Seconds, 0.050)
    }

    func testResetParseStatsClearsBuffer() {
        PerformanceMonitorService.shared.start()
        ParseTimeRecorder.shared.record(language: "ts", durationSeconds: 0.005, byteCount: 100)
        XCTAssertEqual(ParseTimeRecorder.shared.samples().count, 1)
        PerformanceMonitorService.shared.resetParseStats()
        XCTAssertEqual(ParseTimeRecorder.shared.samples().count, 0)
        XCTAssertEqual(CanvasFramePacingRecorder.shared.samples().count, 0)
    }
}
