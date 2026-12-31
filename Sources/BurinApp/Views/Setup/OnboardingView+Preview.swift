//
//  OnboardingView+Preview.swift
//  burin
//
//  Live syntax-highlighted code preview for the onboarding appearance step.
//

import SwiftUI

extension OnboardingView {

    var codePreview: some View {
        let colors = ThemeColors.builtIn(
            pack: previewThemePack,
            scheme: themeManager.resolve(previewColorScheme)
        )
        let font = previewFontFamily == "System Monospaced"
            ? NSFont.monospacedSystemFont(ofSize: CGFloat(previewFontSize), weight: .regular)
            : (NSFont(name: previewFontFamily, size: CGFloat(previewFontSize))
                ?? NSFont.monospacedSystemFont(ofSize: CGFloat(previewFontSize), weight: .regular))

        return VStack(alignment: .leading, spacing: 0) {
            miniTabBar(colors: colors)

            VStack(alignment: .leading, spacing: 2) {
                previewLine("1", "import ", String(localized: "Foundation"), font: font, colors: colors)
                previewLine("2", "", "", font: font, colors: colors)
                previewLine("3", "func ", String(localized: "greet"), rest: "(name: String) -> String {", font: font, colors: colors)
                previewLine("4", "    ", String(localized: "// Welcome message"), font: font, colors: colors, isComment: true)
                previewLine("5", "    return ", String(localized: "\"Hello, \\(name)!\""), font: font, colors: colors, isString: true)
                previewLine("6", "}", "", font: font, colors: colors)
                previewLine("7", "", "", font: font, colors: colors)
                previewLine("8", "let ", String(localized: "result"), rest: " = greet(name: \"World\")", font: font, colors: colors)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.editorBackground)
        }
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(colors.panelBorder, lineWidth: 1)
        )
    }

    private func miniTabBar(colors: ThemeColors) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: "swift")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.orange)
                Text(L10n.Onboarding.previewPrimaryFile)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(colors.panelForeground)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(colors.editorBackground)

            HStack(spacing: 4) {
                Text(L10n.Onboarding.previewSecondaryFile)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(colors.panelForeground.opacity(0.5))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Spacer()
        }
        .background(colors.panelBackground)
    }

    private func previewLine(
        _ lineNum: String, _ keyword: String, _ text: String,
        rest: String = "",
        font: NSFont, colors: ThemeColors,
        isComment: Bool = false, isString: Bool = false
    ) -> some View {
        HStack(spacing: 0) {
            Text(lineNum)
                .font(Font(font))
                .foregroundColor(colors.editorLineNumber)
                .frame(width: 28, alignment: .trailing)
                .padding(.trailing, 8)

            Group {
                if isComment {
                    Text(text).foregroundColor(colors.syntaxComment)
                } else if isString {
                    Text(keyword).foregroundColor(colors.syntaxKeyword)
                    + Text(text).foregroundColor(colors.syntaxString)
                } else {
                    Text(keyword).foregroundColor(colors.syntaxKeyword)
                    + Text(text).foregroundColor(colors.syntaxFunction)
                    + Text(rest).foregroundColor(colors.editorForeground)
                }
            }
            .font(Font(font))
            .lineLimit(1)

            Spacer()
        }
    }
}
