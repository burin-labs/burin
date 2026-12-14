//
//  EnvironmentSettingsPaneTests.swift
//  BurinAppTests
//
//  bc#9043: the pane must say the detector could not run rather than render
//  an empty list, which reads as a machine with nothing installed (bc#8991).
//

import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class EnvironmentSettingsPaneTests: XCTestCase {
    func testUnavailableDetectorShowsTheWarningInsteadOfAnEmptyList() async throws {
        let scanner = EnvironmentScanner(detect: { nil })
        await scanner.scanAll()

        let texts = try paneTexts(scanner)
        XCTAssertTrue(texts.contains(SettingsL10n.Environment.scanUnavailable), "\(texts)")
    }

    // The control: an empty answer is a real answer, so the warning must not
    // appear for it. Without this, a pane that always showed the warning would
    // pass the test above.
    func testEmptyAnswerIsNotReportedAsUnavailable() async throws {
        let scanner = EnvironmentScanner(detect: { [] })
        await scanner.scanAll()

        let texts = try paneTexts(scanner)
        XCTAssertFalse(texts.contains(SettingsL10n.Environment.scanUnavailable), "\(texts)")
    }

    func testWarningClearsOnceTheDetectorAnswers() async throws {
        let answers = DetectorAnswers([nil, []])
        let scanner = EnvironmentScanner(detect: { await answers.next() })

        await scanner.scanAll()
        XCTAssertTrue(try paneTexts(scanner).contains(SettingsL10n.Environment.scanUnavailable))

        await scanner.scanAll()
        XCTAssertFalse(try paneTexts(scanner).contains(SettingsL10n.Environment.scanUnavailable))
    }

    private func paneTexts(_ scanner: EnvironmentScanner) throws -> [String] {
        try EnvironmentSettingsPane(scanner: scanner)
            .inspect()
            .findAll(ViewType.Text.self)
            .compactMap { try? $0.string() }
    }
}

private actor DetectorAnswers {
    private var remaining: [[DetectedTool]?]

    init(_ answers: [[DetectedTool]?]) {
        remaining = answers
    }

    func next() -> [DetectedTool]? {
        remaining.removeFirst()
    }
}
