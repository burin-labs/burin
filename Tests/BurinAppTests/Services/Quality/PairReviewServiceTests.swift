import XCTest
@testable import BurinApp

@MainActor
final class PairReviewServiceTests: XCTestCase {

    func testCancelReview() {
        let service = PairReviewService()
        service.isReviewing = true
        service.cancelReview()
        XCTAssertFalse(service.isReviewing)
        // Cancelling when not reviewing should be safe
        service.cancelReview()
        XCTAssertFalse(service.isReviewing)
    }

    func testDoubleStartIsIgnored() {
        let service = PairReviewService()
        // Simulate isReviewing already in progress
        service.isReviewing = true
        // startReview should be a no-op when already reviewing
        let gitService = GitService()
        service.startReview(gitService: gitService)
        // Should still be reviewing (not reset)
        XCTAssertTrue(service.isReviewing)
    }
}
