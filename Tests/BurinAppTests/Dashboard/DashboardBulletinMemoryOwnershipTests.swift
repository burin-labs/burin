import Foundation
import XCTest
@testable import BurinApp
@testable import BurinCore

/// A bulletin that matches a rule the user already saved borrows that memory.
/// Every path that would forget the card's memory (reject, delete, and the
/// repair after a failed card write) must keep a borrowed one.
@MainActor
final class DashboardBulletinMemoryOwnershipTests: XCTestCase {
    func testBulletinNeverForgetsAMemoryItBorrowed() async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-bulletin-ownership-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        func writeBulletin(_ id: String) {
            _ = DashboardHostService(
                projectRoot: workspace.path,
                clock: { Date(timeIntervalSince1970: 1_800_000_000) },
                idGenerator: { id }
            ).invoke(operation: "write_bulletin", params: .object(["bullet": .string("Run make check first.")]))
        }
        writeBulletin("bulletin-card")
        let memories = FakeProjectMemoryStore()
        await memories.seed(id: "saved-by-hand", text: "Run make check first.", status: .pending)
        let viewModel = makeViewModel(memories)
        viewModel.configure(projectRoot: workspace.path)
        let section = DashboardHomeDefaults.bulletinsSectionID
        struct NotABulletin: Error {}
        func current() throws -> BulletinCard {
            guard case .bulletin(let bulletin) = bulletinCards(viewModel).first?.content else {
                throw NotABulletin()
            }
            return bulletin
        }
        let cardID = try XCTUnwrap(bulletinCards(viewModel).first).id

        // Accepting links the existing memory and accepts it, since the card
        // now says the rule steers the agent.
        let accepted = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .accepted)
        XCTAssertTrue(accepted)
        XCTAssertEqual(try current().memoryRecordID, "saved-by-hand")
        XCTAssertFalse(try current().ownsMemory)
        let acceptedStatus = await memories.status(of: "saved-by-hand")
        XCTAssertEqual(acceptedStatus, .accepted)

        // Rejecting unlinks it without forgetting it.
        let rejected = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .rejected)
        XCTAssertTrue(rejected)
        XCTAssertNil(try current().memoryRecordID)

        // The card is removed while the accept's memory write is in flight,
        // so the card write fails and the accept is repaired.
        await memories.duringNextAdd { @Sendable in
            await MainActor.run { _ = viewModel.deleteCard(sectionID: section, cardID: cardID) }
        }
        let interrupted = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .accepted)
        XCTAssertFalse(interrupted)

        // Deleting a card that borrowed the memory keeps it too.
        writeBulletin("second-card")
        let reopened = makeViewModel(memories)
        reopened.configure(projectRoot: workspace.path)
        let secondID = try XCTUnwrap(bulletinCards(reopened).first { $0.id != cardID }).id
        let reaccepted = await reopened.reviewBulletin(sectionID: section, cardID: secondID, state: .accepted)
        XCTAssertTrue(reaccepted)
        let deleted = await reopened.deleteBulletin(sectionID: section, cardID: secondID)
        XCTAssertTrue(deleted)

        let forgotten = await memories.forgotten
        XCTAssertEqual(forgotten, [], "a memory the user saved is never forgotten by a card")
        let keptStatus = await memories.status(of: "saved-by-hand")
        XCTAssertEqual(keptStatus, .accepted)
    }

    private func makeViewModel(_ memories: FakeProjectMemoryStore) -> DashboardViewModel {
        DashboardViewModel(
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            idGenerator: { UUID().uuidString },
            memoryStoreFactory: { _ in memories }
        )
    }

    private func bulletinCards(_ viewModel: DashboardViewModel) -> [DashboardCard] {
        viewModel.document?.sections.first { $0.id == DashboardHomeDefaults.bulletinsSectionID }?.cards ?? []
    }
}
