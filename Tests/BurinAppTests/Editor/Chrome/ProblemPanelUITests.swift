import XCTest
import SwiftUI
import ViewInspector
import LSPClient
@testable import BurinApp

@MainActor
final class ProblemPanelUITests: XCTestCase {

    private func makeSUT() -> ProblemPanelView {
        ProblemPanelView(
            diagnosticsManager: DiagnosticsManager(),
            selectedFilePath: .constant(nil)
        )
    }

    // MARK: - Structure

    func testRendersFilterButtons() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let buttons = view.findAll(ViewType.Button.self)
        // Should have at least 4 filter buttons (errors, warnings, info, hints) + collapse
        XCTAssertGreaterThanOrEqual(buttons.count, 5, "Should have filter buttons and collapse")
    }

    func testRendersSearchField() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let textFields = view.findAll(ViewType.TextField.self)
        XCTAssertGreaterThanOrEqual(textFields.count, 1, "Should have a filter text field")
    }

    func testEmptyStateWhenNoDiagnostics() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        // With empty diagnostics manager, should show empty state
        let texts = view.findAll(ViewType.Text.self)
        let textStrings = texts.compactMap { try? $0.string() }

        // At minimum we should see the filter labels
        XCTAssertTrue(!textStrings.isEmpty, "Should render text elements even with no diagnostics")
    }

    func testCollapseButtonHasAccessibilityLabel() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let buttons = view.findAll(ViewType.Button.self)
        var foundCollapseLabel = false

        for button in buttons {
            if let label = try? button.accessibilityLabel().string() {
                if label.lowercased().contains("expand") || label.lowercased().contains("collapse") {
                    foundCollapseLabel = true
                }
            }
        }

        XCTAssertTrue(foundCollapseLabel, "Collapse/expand button should have accessibility label")
    }

    // MARK: - Harn Chips

    func testHarnDiagnosticCodeChipRendersCode() throws {
        let chip = HarnDiagnosticCodeChip(code: "HARN-TYP-014")
        let view = try chip.inspect()
        let texts = view.findAll(ViewType.Text.self)
        let strings = texts.compactMap { try? $0.string() }
        XCTAssertTrue(strings.contains("HARN-TYP-014"),
                      "Code chip should render the HARN-CAT-NNN code")
    }

    func testHarnSafetyChipRendersWireLabel() throws {
        let chip = HarnSafetyChip(safety: .behaviorPreserving)
        let view = try chip.inspect()
        let texts = view.findAll(ViewType.Text.self)
        let strings = texts.compactMap { try? $0.string() }
        XCTAssertTrue(strings.contains("behavior-preserving"),
                      "Safety chip should render the wire label verbatim")
    }

    func testProblemPanelShowsHarnCodeForHarnDiagnostic() throws {
        let manager = DiagnosticsManager()
        let entry = DiagnosticEntry(
            filePath: "demo.harn",
            line: 3,
            startCharacter: 0,
            endCharacter: 5,
            message: "cannot infer type",
            severity: .error,
            source: "harn",
            code: "HARN-TYP-014",
            repairId: "type/infer-annotation",
            safety: .behaviorPreserving
        )
        manager.updateDiagnostics(forFile: "demo.harn", entries: [entry])
        let panel = ProblemPanelView(
            diagnosticsManager: manager,
            selectedFilePath: .constant(nil)
        )
        let view = try panel.inspect()
        let texts = view.findAll(ViewType.Text.self)
        let strings = texts.compactMap { try? $0.string() }
        XCTAssertTrue(strings.contains("HARN-TYP-014"),
                      "Problem panel should render the HARN code chip for Harn diagnostics")
        XCTAssertTrue(strings.contains("behavior-preserving"),
                      "Problem panel should render the safety chip for Harn diagnostics")
    }
}
