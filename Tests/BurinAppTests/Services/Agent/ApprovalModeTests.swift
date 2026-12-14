import XCTest
import BurinCore
@testable import BurinApp

final class ApprovalModeTests: XCTestCase {
    /// A fresh install starts in the Auto-Review tier: the shared `autoEdit`
    /// rule set with a reviewer model answering its asks first (bc#11259).
    /// Edits go ahead; commands and network access go to the reviewer, and
    /// whatever it declines still comes to the person.
    ///
    /// Falsifier: set `ApprovalMode.defaultMode` back to `.autoEdit` and the
    /// tier and resolver assertions fail.
    func testAFreshInstallStartsInTheAutoReviewTier() {
        let mode = ApprovalMode.persisted(nil)

        XCTAssertEqual(mode, .autoReview)
        XCTAssertEqual(mode.permissionApprovalMode, .autoEdit)
        XCTAssertEqual(mode.approvalResolver, .autoReview)
        // Only this tier hands the asks to a reviewer.
        for other in ApprovalMode.allCases where other != .autoReview {
            XCTAssertEqual(other.approvalResolver, .host, other.rawValue)
        }
    }

    /// The IDE tier and the TUI rung must be the same answer. The shared owner
    /// is `PermissionApprovalMode.interactiveDefault`; this is the projection
    /// check that keeps the IDE's literal honest.
    func testDefaultModeIsTheSharedInteractiveDefault() {
        XCTAssertEqual(
            ApprovalMode.defaultMode.permissionApprovalMode,
            PermissionApprovalMode.interactiveDefault
        )
        XCTAssertEqual(
            ApprovalMode.defaultMode.approvalResolver,
            PermissionApprovalResolver.interactiveDefault
        )
    }

    func testUnknownStoredModeFallsBackToTheDefault() {
        XCTAssertEqual(ApprovalMode.persisted("future-mode"), ApprovalMode.defaultMode)
    }

    func testExplicitStoredModeIsPreserved() {
        XCTAssertEqual(ApprovalMode.persisted("suggest"), .suggest)
        XCTAssertEqual(ApprovalMode.persisted("auto_edit"), .autoEdit)
        XCTAssertEqual(ApprovalMode.persisted("full_auto"), .fullAuto)
    }
}
