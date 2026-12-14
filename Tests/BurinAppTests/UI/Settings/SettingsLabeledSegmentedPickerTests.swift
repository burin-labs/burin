import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class SettingsLabeledSegmentedPickerTests: XCTestCase {
    func testHidesPickerLabelSlotAndKeepsAccessibleName() throws {
        let sut = SettingsLabeledSegmentedPicker(
            title: SettingsL10n.Agent.defaultMountMode,
            selection: .constant(MountMode.readOnly)
        ) {
            ForEach(MountMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        } footer: {
            Text(MountMode.readOnly.permissionSummary)
        }

        let view = try sut.inspect()
        let texts = view.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(SettingsL10n.Agent.defaultMountMode))
        XCTAssertTrue(texts.contains(MountMode.readOnly.permissionSummary))

        let picker = try view.find(ViewType.Picker.self)
        XCTAssertTrue(picker.labelsHidden(), "Empty label slots indent the segmented control")
        XCTAssertEqual(
            try picker.accessibilityLabel().string(),
            SettingsL10n.Agent.defaultMountMode
        )
        XCTAssertEqual(
            try picker.labelView().text().string(),
            SettingsL10n.Agent.defaultMountMode
        )
    }

    func testAllMountModesRemainSelectable() throws {
        for mode in MountMode.allCases {
            var selected = mode
            let binding = Binding(
                get: { selected },
                set: { selected = $0 }
            )
            let sut = SettingsLabeledSegmentedPicker(
                title: SettingsL10n.Agent.defaultMountMode,
                selection: binding
            ) {
                ForEach(MountMode.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }

            let picker = try sut.inspect().find(ViewType.Picker.self)
            XCTAssertEqual(try picker.selectedValue(MountMode.self), mode)
            try picker.select(value: MountMode.sandboxed)
            XCTAssertEqual(selected, .sandboxed)
        }
    }

}
