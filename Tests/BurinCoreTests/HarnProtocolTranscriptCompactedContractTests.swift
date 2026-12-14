import Foundation
import XCTest
@testable import BurinCore

/// `snapshotAssetId` on `transcript_compacted` is required-nullable in Harn's
/// schema (`required` names it; its type is `["string", "null"]`), and Harn's
/// ACP emitter always writes the key, as `null` when no snapshot asset exists.
/// The generated Swift decoder therefore uses `decode(String?.self)`, not
/// `decodeIfPresent`: a present `null` decodes, an omitted key is a contract
/// violation and is refused. Both directions are pinned here so the generated
/// projection cannot be "fixed" into accepting a frame Harn's schema refuses.
final class HarnProtocolTranscriptCompactedContractTests: XCTestCase {
    private func decode(_ json: String) throws -> HarnACPTranscriptCompactedUpdateMetaHarn {
        try JSONDecoder().decode(
            HarnACPTranscriptCompactedUpdateMetaHarn.self,
            from: Data(json.utf8)
        )
    }

    /// The canonical receipt, varied per case.
    ///
    /// These frames used to name three keys, which is a receipt Harn does not
    /// emit and the candidate runtime refuses outright. Building from the
    /// shared fixture keeps every case about the one key it is varying.
    private func receipt(
        overriding overrides: [String: ACPValue] = [:],
        removing removed: [String] = []
    ) throws -> String {
        try TranscriptCompactedReceiptFixture.bodyJSON(overriding: overrides, removing: removed)
    }

    func testCompactionWithoutASnapshotAssetArrivesAsNullAndDecodes() throws {
        let decoded = try decode(
            receipt(overriding: [
                "mode": .string("post_compact"),
                "strategy": .string("summarize"),
                "snapshotAssetId": .null
            ])
        )
        XCTAssertEqual(decoded.mode, "post_compact")
        XCTAssertNil(decoded.snapshotAssetId)
    }

    func testCompactionWithASnapshotAssetCarriesIt() throws {
        let decoded = try decode(
            receipt(overriding: ["snapshotAssetId": .string("asset-1")])
        )
        XCTAssertEqual(decoded.snapshotAssetId, "asset-1")
    }

    func testAnOmittedSnapshotAssetKeyIsRefusedAsSchemaDrift() {
        // Negative control: Harn never omits the key, so a frame without it is
        // not a compaction Harn emitted. Accepting it would hide the drift.
        XCTAssertThrowsError(
            try decode(receipt(removing: ["snapshotAssetId"]))
        ) { error in
            guard case DecodingError.keyNotFound(let key, _) = error else {
                return XCTFail("expected keyNotFound, got \(error)")
            }
            XCTAssertEqual(key.stringValue, "snapshotAssetId")
        }
    }
}
