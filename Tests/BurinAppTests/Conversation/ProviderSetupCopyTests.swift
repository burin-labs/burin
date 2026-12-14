import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class ProviderSetupCopyTests: XCTestCase {
    func testRequirementVariesBySetupSurface() {
        let settings = ModelPickerAvailability.requirementText(
            provider: .gemini, availability: .unavailable, surface: .settingsAPIKeys
        )
        let elsewhere = ModelPickerAvailability.requirementText(
            provider: .gemini, availability: .unavailable, surface: .elsewhere
        )
        XCTAssertNotNil(settings)
        XCTAssertNotNil(elsewhere)
        XCTAssertNotEqual(settings, elsewhere)
        XCTAssertNil(ModelPickerAvailability.requirementText(
            provider: .gemini, availability: .configuredHosted, surface: .elsewhere
        ))
    }

    func testRuntimeMissingMessageNamesASetupStepRatherThanARepoScript() {
        let message = HarnPromptFailureNotice.runtimeMissingMessage
        XCTAssertFalse(message.contains("fetch-harn"))
        XCTAssertTrue(message.contains("make setup"))
        XCTAssertEqual(HarnPromptFailureNotice.message(for: HarnVMError.binaryNotFound), message)
        XCTAssertEqual(HarnPromptFailureNotice.message(for: HarnVMError.bundledRuntimeMissing), message)
    }
}
