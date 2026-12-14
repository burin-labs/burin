import BurinCore
import XCTest

final class TurnStopNoticesBudgetCeilingTests: XCTestCase {
    /// The Rust test reads the same examples, so both surfaces say the same sentence.
    func testEveryCeilingSaysTheSharedSentence() throws {
        let spec = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("spec/turn-stop-notices.json")
        let registry = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: spec)) as? [String: Any]
        )
        let ceilings = try XCTUnwrap(registry["budgetCeilings"] as? [String: Any])
        let examples = try XCTUnwrap(ceilings["examples"] as? [[String: Any]])
        XCTAssertFalse(examples.isEmpty)
        for example in examples {
            XCTAssertEqual(
                TurnStopNotices.budgetCeilingSentence(
                    kind: example["kind"] as? String,
                    maxIterations: example["maxIterations"] as? Int,
                    limitValue: example["limitValue"] as? Double,
                    spentUsd: example["spentUsd"] as? Double,
                    wallClockMs: example["wallClockMs"] as? Int
                ),
                example["sentence"] as? String,
                "\(example)"
            )
        }
    }
}
