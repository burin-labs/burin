//
//  ProcessResourceSamplerTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class ProcessResourceSamplerTests: XCTestCase {

    func testFirstSampleReportsZeroCPU() {
        let sampler = ProcessResourceSampler()
        let snap = sampler.sample()
        XCTAssertEqual(snap.cpuPercent, 0.0, "first sample has no prior tick to diff against")
    }

    func testCPUPercentIsNonNegativeAfterBurningCycles() {
        let sampler = ProcessResourceSampler()
        _ = sampler.sample()

        // Burn ~80ms of CPU on a single thread so the second sample has
        // measurable user time elapsed against wall-clock.
        let deadline = Date().addingTimeInterval(0.08)
        var counter: UInt64 = 0
        while Date() < deadline {
            counter = counter &+ 1
        }
        XCTAssertGreaterThan(counter, 0)

        let second = sampler.sample()
        XCTAssertGreaterThanOrEqual(second.cpuPercent, 0)
        XCTAssertLessThan(second.cpuPercent, 10_000, "guard against overflow / nonsense readings")
    }

    func testResidentSizeIsStableAcrossSamples() {
        let sampler = ProcessResourceSampler()
        let first = sampler.sample()
        let second = sampler.sample()
        // We don't assert equality — the runtime can grow — but the second
        // reading should be within an order of magnitude of the first
        // (catches reading totally-uninitialized memory).
        XCTAssertGreaterThan(second.residentBytes, first.residentBytes / 10)
        XCTAssertLessThan(second.residentBytes, first.residentBytes * 10)
    }
}
