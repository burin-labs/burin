import XCTest
import BurinCore
@testable import BurinApp

final class ProjectContextReadinessStatusTests: XCTestCase {
    func testStaleDigestsSurfaceRefreshCTA() {
        let status = ProjectContextReadinessStatus.resolve(
            intake: intake(metadataReadyState: "scanned", skillCount: 1),
            hasEstimate: true
        )

        XCTAssertEqual(status, .refreshNeeded)
    }

    func testEnrichmentGapsSurfaceIncompleteCTA() {
        let status = ProjectContextReadinessStatus.resolve(
            intake: intake(
                metadataReadyState: "ready_with_gaps",
                enrichmentFailureCount: 1,
                skillCount: 1
            ),
            hasEstimate: true
        )

        XCTAssertEqual(status, .incomplete)
    }

    func testReadyContextHidesCTA() {
        let status = ProjectContextReadinessStatus.resolve(
            intake: intake(metadataReadyState: "enriched", skillCount: 1),
            hasEstimate: true
        )

        XCTAssertEqual(status, .hidden)
    }

    private func intake(
        metadataReadyState: String,
        enrichmentFailureCount: Int = 0,
        skillCount: Int
    ) -> ProjectIntakeStatus {
        ProjectIntakeStatus(
            hasScanResult: true,
            fileCount: 1,
            symbolCount: 0,
            metadataEntryCount: 1,
            metadataReadyState: metadataReadyState,
            hasTier2Metadata: metadataReadyState != "scanned",
            enrichmentFailureCount: enrichmentFailureCount,
            skillCount: skillCount,
            templateCount: 0,
            templateVersion: 0,
            templatesReady: false
        )
    }
}
