import AppKit
import BurinCore
import XCTest
@testable import BurinApp
import AcceptanceSupport

/// Product chrome must resolve its color through the generated theme authority
/// (`spec/theme-packs.json` -> `ThemePacks.generated.swift`) rather than a
/// hard-coded hue. These tests assert the wiring — that the lookup reaches the
/// generated table, that both packs answer differently, and that the roles the
/// cutover leans on stay mutually distinguishable in every pack and scheme.
final class ChromeColorRoleTests: XCTestCase {
    private let packs = BurinThemePack.allCases
    private let schemes = BurinResolvedColorScheme.allCases
    private let original = ActiveThemeStore.shared.theme

    override func tearDown() {
        ActiveThemeStore.shared.theme = original
        super.tearDown()
    }

    // MARK: - Role lookup reaches the generated authority

    func testColorsFollowTheActiveTheme() {
        for pack in packs {
            for scheme in schemes {
                use(pack, scheme)
                let expected = pack.colors(for: scheme)
                let label = "\(pack.rawValue)/\(scheme.rawValue)"
                XCTAssertEqual(BurinColors.AppKit.accent, expected.roles.accent.nsColor, label)
                XCTAssertEqual(BurinColors.AppKit.background, expected.roles.background.nsColor, label)
                XCTAssertEqual(BurinColors.AppKit.diffAddedStrong, expected.roles.success.nsColor, label)
                XCTAssertEqual(BurinColors.surfaceChrome, expected.roles.surface.swiftUIColor, label)
                XCTAssertEqual(BurinColors.modeAccents, expected.modeAccents, label)
            }
        }
    }

    /// The falsifier for "chrome is themed": if a role were hard-coded, the two
    /// packs would answer with the same value.
    func testPacksDisagreeOnEveryChromeRoleTheCutoverUses() throws {
        for scheme in schemes {
            let cornflower = BurinThemePack.cornflowerGarden.colors(for: scheme).roles
            let heritage = BurinThemePack.heritageViolet.colors(for: scheme).roles

            XCTAssertNotEqual(cornflower.accent, heritage.accent, "accent (\(scheme.rawValue))")
            XCTAssertNotEqual(cornflower.info, heritage.info, "info (\(scheme.rawValue))")
            XCTAssertNotEqual(
                cornflower.reasoning,
                heritage.reasoning,
                "reasoning (\(scheme.rawValue))"
            )
            XCTAssertNotEqual(
                cornflower.background,
                heritage.background,
                "background (\(scheme.rawValue))"
            )
        }
    }

    /// Transcript, trace, and event chrome place tool activity beside model
    /// reasoning in one view. If these collapsed, those views would lose the
    /// distinction the cutover preserved.
    func testAccentInfoAndReasoningStayDistinctInEveryPackAndScheme() {
        for pack in packs {
            for scheme in schemes {
                let roles = pack.colors(for: scheme).roles
                let label = "\(pack.rawValue)/\(scheme.rawValue)"
                XCTAssertNotEqual(roles.accent, roles.info, "accent vs info in \(label)")
                XCTAssertNotEqual(roles.accent, roles.reasoning, "accent vs reasoning in \(label)")
                XCTAssertNotEqual(roles.info, roles.reasoning, "info vs reasoning in \(label)")
            }
        }
    }

    // MARK: - Mode accents

    func testEveryChatModeAccentComesFromTheGeneratedTable() {
        for pack in packs {
            for scheme in schemes {
                let accents = pack.colors(for: scheme).modeAccents
                for mode in ChatMode.allCases {
                    XCTAssertEqual(
                        mode.themeAccent(accents),
                        expectedAccent(for: mode, in: accents).swiftUIColor,
                        "\(mode) in \(pack.rawValue)/\(scheme.rawValue)"
                    )
                }
            }
        }
    }

    /// The five product modes were previously five hand-maintained literals,
    /// two of which were both amber. The generated table must keep them apart.
    func testModeAccentsAreDistinctWithinEachPackAndScheme() {
        for pack in packs {
            for scheme in schemes {
                let accents = pack.colors(for: scheme).modeAccents
                let values = ChatMode.allCases.map { expectedAccent(for: $0, in: accents) }
                for outer in values.indices {
                    for inner in values.indices where inner > outer {
                        XCTAssertNotEqual(
                            values[outer],
                            values[inner],
                            "\(ChatMode.allCases[outer]) vs \(ChatMode.allCases[inner]) "
                                + "in \(pack.rawValue)/\(scheme.rawValue)"
                        )
                    }
                }
            }
        }
    }

    func testChatModeAccentFollowsTheSelectedPack() {
        for mode in ChatMode.allCases {
            use(.cornflowerGarden, .dark)
            let cornflower = mode.themeAccent(BurinColors.modeAccents)
            use(.heritageViolet, .dark)
            XCTAssertNotEqual(cornflower, mode.themeAccent(BurinColors.modeAccents), "\(mode) must differ between packs")
        }
    }

    // MARK: - Scheme-pinned AppKit chrome

    /// The terminal pins its own light/dark appearance independently of the
    /// app-wide scheme preference, so its projection must take the scheme.
    func testAppKitSchemePinnedRolesIgnoreTheAppWideSchemePreference() {
        use(.cornflowerGarden, .light)
        XCTAssertEqual(
            BurinColors.AppKit.background(.dark),
            BurinThemePack.cornflowerGarden.colors(for: .dark).roles.background.nsColor
        )
        XCTAssertNotEqual(
            BurinColors.AppKit.background(.dark),
            BurinColors.AppKit.background,
            "a dark-pinned terminal must not inherit the light app background"
        )
    }

    func testPanelBoundaryRemainsStrongerThanInternalSeparatorInEveryPack() throws {
        for pack in packs {
            for scheme in schemes {
                use(pack, scheme)
                let label = "\(pack.rawValue)/\(scheme.rawValue)"
                let base = pack.colors(for: scheme).roles.border.nsColor
                let panel = BurinColors.boundaryNSColor(.panel)
                let separator = BurinColors.boundaryNSColor(.separator)
                let highContrastPanel = BurinColors.boundaryNSColor(
                    .panel, increasedContrast: true
                )
                let highContrastSeparator = BurinColors.boundaryNSColor(
                    .separator, increasedContrast: true
                )

                XCTAssertEqual(panel.withAlphaComponent(1), base, "panel theme in \(label)")
                XCTAssertEqual(separator.withAlphaComponent(1), base, "separator theme in \(label)")
                XCTAssertEqual(panel.alphaComponent, 0.9, accuracy: 0.001, label)
                XCTAssertEqual(separator.alphaComponent, 0.45, accuracy: 0.001, label)
                XCTAssertGreaterThan(panel.alphaComponent, separator.alphaComponent, label)
                XCTAssertEqual(highContrastPanel.alphaComponent, 1, accuracy: 0.001, label)
                XCTAssertEqual(highContrastSeparator.alphaComponent, 0.7, accuracy: 0.001, label)
                XCTAssertGreaterThan(highContrastPanel.alphaComponent, highContrastSeparator.alphaComponent, label)
            }
        }
    }

    /// A small rendered fixture catches opacity regressions that token equality
    /// alone misses. Draw both seams over the actual pack surface, then sample
    /// their pixels rather than merely comparing source color declarations.
    func testRenderedBoundaryFixtureSeparatesMajorAndInternalSeams() throws {
        for pack in packs {
            for scheme in schemes {
                use(pack, scheme)
                let roles = pack.colors(for: scheme).roles
                let surfaces = [
                    ("shell", roles.background.nsColor),
                    ("normal", roles.surface.nsColor),
                    ("muted", roles.surfaceMuted.nsColor),
                    ("selected", roles.selectedBackground.nsColor)
                ]
                for (state, surface) in surfaces {
                    for increasedContrast in [false, true] {
                        let bitmap = try XCTUnwrap(NSBitmapImageRep(
                            bitmapDataPlanes: nil,
                            pixelsWide: 24,
                            pixelsHigh: 8,
                            bitsPerSample: 8,
                            samplesPerPixel: 4,
                            hasAlpha: true,
                            isPlanar: false,
                            colorSpaceName: .deviceRGB,
                            bytesPerRow: 0,
                            bitsPerPixel: 0
                        ))
                        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = context
                        surface.setFill()
                        NSRect(x: 0, y: 0, width: 24, height: 8).fill()
                        BurinColors.boundaryNSColor(
                            .panel, increasedContrast: increasedContrast
                        ).setFill()
                        NSRect(x: 8, y: 0, width: 4, height: 8).fill()
                        BurinColors.boundaryNSColor(
                            .separator, increasedContrast: increasedContrast
                        ).setFill()
                        NSRect(x: 16, y: 0, width: 4, height: 8).fill()
                        context.flushGraphics()
                        NSGraphicsContext.restoreGraphicsState()

                        let background = try XCTUnwrap(bitmap.colorAt(x: 2, y: 4)?.usingColorSpace(.deviceRGB))
                        let panel = try XCTUnwrap(bitmap.colorAt(x: 9, y: 4)?.usingColorSpace(.deviceRGB))
                        let separator = try XCTUnwrap(bitmap.colorAt(x: 17, y: 4)?.usingColorSpace(.deviceRGB))
                        let panelDistance = colorDistance(panel, background)
                        let separatorDistance = colorDistance(separator, background)
                        let label = "\(pack.rawValue)/\(scheme.rawValue)/\(state)/contrast=\(increasedContrast)"
                        let visibilityFloor: CGFloat = state == "selected" ? 0.5 : 0.65
                        XCTAssertGreaterThan(
                            panelDistance, visibilityFloor, "visible panel seam in \(label)"
                        )
                        XCTAssertGreaterThan(
                            panelDistance, separatorDistance * (increasedContrast ? 1.2 : 1.5),
                            "rendered seam hierarchy in \(label)"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func expectedAccent(
        for mode: ChatMode,
        in accents: BurinThemeModeAccents
    ) -> BurinThemeColor {
        switch mode {
        case .agent: accents.agent
        case .research: accents.research
        case .plan: accents.plan
        case .architect: accents.architect
        case .ask: accents.ask
        }
    }

    private func colorDistance(_ left: NSColor, _ right: NSColor) -> CGFloat {
        abs(left.redComponent - right.redComponent)
            + abs(left.greenComponent - right.greenComponent)
            + abs(left.blueComponent - right.blueComponent)
    }

    private func use(_ pack: BurinThemePack, _ scheme: BurinResolvedColorScheme) {
        ActiveThemeStore.shared.theme = ActiveTheme(pack: pack, scheme: scheme)
    }
}
