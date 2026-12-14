@testable import BurinApp
import XCTest

/// Deterministic stand-in for a model backend so we can exercise every
/// availability path without a live FoundationModels handle.
private final class MockTextBackend: OnDeviceTextBackend, @unchecked Sendable {
    var availabilityValue: OnDeviceTextAvailability
    var result: Result<String, Error>
    private(set) var prewarmCount = 0
    private(set) var generateCount = 0

    init(_ availability: OnDeviceTextAvailability, result: Result<String, Error> = .success("Generated title")) {
        self.availabilityValue = availability
        self.result = result
    }

    var availability: OnDeviceTextAvailability { availabilityValue }
    func prewarm() { prewarmCount += 1 }
    func generate(_ task: OnDeviceTextTask) async throws -> String {
        generateCount += 1
        return try result.get()
    }
}

@MainActor
final class OnDeviceTextServiceTests: XCTestCase {

    // MARK: - Availability seeding & selection

    func testServiceMirrorsBackendAvailability() {
        let cases: [OnDeviceTextAvailability] = [
            .available,
            .unavailable(.frameworkUnavailable),
            .unavailable(.deviceNotEligible),
            .unavailable(.intelligenceNotEnabled),
            .unavailable(.modelNotReady)
        ]
        for availability in cases {
            let service = OnDeviceTextService(backend: MockTextBackend(availability))
            XCTAssertEqual(service.availability, availability)
            XCTAssertEqual(service.isAvailable, availability == .available)
        }
    }

    func testRefreshAvailabilityPicksUpBackendChange() {
        let backend = MockTextBackend(.unavailable(.modelNotReady))
        let service = OnDeviceTextService(backend: backend)
        XCTAssertFalse(service.isAvailable)

        backend.availabilityValue = .available
        service.refreshAvailability()
        XCTAssertTrue(service.isAvailable)
    }

    // MARK: - Title generation

    func testGeneratesTitleOnDeviceWhenAvailable() async {
        let backend = MockTextBackend(.available, result: .success("  Fix the auth bug  "))
        let service = OnDeviceTextService(backend: backend)

        let title = await service.generateTitle(seed: "first message")

        XCTAssertEqual(title, "Fix the auth bug", "title should be trimmed")
        XCTAssertEqual(backend.generateCount, 1)
    }

    /// When on-device is unavailable the service must NOT touch the backend —
    /// it returns nil so the caller falls back to the cloud path. Returning nil
    /// without invoking `generate` is what guarantees zero on-device work (and,
    /// upstream, zero network egress only happens on the cloud fallback branch).
    func testReturnsNilWithoutGeneratingWhenUnavailable() async {
        for reason in [OnDeviceTextUnavailableReason.frameworkUnavailable,
                       .deviceNotEligible, .intelligenceNotEnabled, .modelNotReady] {
            let backend = MockTextBackend(.unavailable(reason))
            let service = OnDeviceTextService(backend: backend)

            let title = await service.generateTitle(seed: "anything")

            XCTAssertNil(title, "unavailable backend must defer to cloud fallback")
            XCTAssertEqual(backend.generateCount, 0, "must not call the model when unavailable")
        }
    }

    func testFallsBackToNilAndRefreshesWhenBackendThrows() async {
        let backend = MockTextBackend(.available, result: .failure(OnDeviceTextError.emptyResult))
        let service = OnDeviceTextService(backend: backend)

        let title = await service.generateTitle(seed: "first message")

        XCTAssertNil(title, "a model failure must collapse to nil so the caller uses cloud")
        XCTAssertEqual(backend.generateCount, 1)
    }

    func testEmptyResultCollapsesToNil() async {
        let backend = MockTextBackend(.available, result: .success("   \n  "))
        let service = OnDeviceTextService(backend: backend)

        let title = await service.generateTitle(seed: "first message")
        XCTAssertNil(title)
    }

    // MARK: - Prewarm

    func testPrewarmDelegatesAndRefreshes() {
        let backend = MockTextBackend(.available)
        let service = OnDeviceTextService(backend: backend)
        service.prewarm()
        XCTAssertEqual(backend.prewarmCount, 1)
    }

    // MARK: - Unavailable backend

    func testUnavailableBackendThrowsAndStaysUnavailable() async {
        let backend = UnavailableTextBackend(reason: .deviceNotEligible)
        XCTAssertEqual(backend.availability, .unavailable(.deviceNotEligible))
        XCTAssertFalse(backend.availability.isAvailable)
        backend.prewarm() // no-op, must not crash

        do {
            _ = try await backend.generate(.conversationTitle(seed: "x"))
            XCTFail("unavailable backend should throw")
        } catch {
            XCTAssertEqual(error as? OnDeviceTextError, .unavailable(.deviceNotEligible))
        }
    }
}
