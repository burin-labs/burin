//
//  HoverTooltipNSView+Sections.swift
//  burin
//

import AppKit
import BurinCore

// MARK: - HoverTooltipNSView Section Building Helpers

extension HoverTooltipNSView {

    func addSectionView(_ section: HoverTooltipContent.HoverSection, to stack: NSStackView, contentWidth: CGFloat) {
        switch section {
        case .codeSignature(let code):
            addCodeField(CodeFieldParams(code: code, language: content.sourceLanguage ?? "text", contentWidth: contentWidth, fontSize: 11, hasBg: true), to: stack)
        case .documentation(let text):
            addDocField(text, to: stack, contentWidth: contentWidth)
        case .codeBlock(let language, let code):
            addCodeField(CodeFieldParams(code: code, language: language, contentWidth: contentWidth, fontSize: 10.5, hasBg: true), to: stack)
        case .separator:
            addSeparator(to: stack, contentWidth: contentWidth)
        default:
            addStructuredSection(section, to: stack, contentWidth: contentWidth)
        }
    }

    private func addStructuredSection(_ section: HoverTooltipContent.HoverSection, to stack: NSStackView, contentWidth: CGFloat) {
        switch section {
        case .parameterList(let params):
            stack.addArrangedSubview(makeParameterListView(params, width: contentWidth))
        case .returnType(let type, let desc):
            stack.addArrangedSubview(makeReturnTypeView(type: type, description: desc, width: contentWidth))
        case .example(let code):
            stack.addArrangedSubview(makeSectionHeader("Example"))
            addCodeField(CodeFieldParams(code: code, language: content.sourceLanguage ?? "text", contentWidth: contentWidth, fontSize: 10.5, hasBg: true), to: stack)
        case .deprecation(let msg):
            addDeprecationMessage(msg, to: stack, contentWidth: contentWidth)
        case .seeAlso(let refs):
            stack.addArrangedSubview(makeSectionHeader("See also"))
            for ref in refs { stack.addArrangedSubview(makeLinkField(ref, width: contentWidth)) }
        case .throwsDoc(let desc):
            stack.addArrangedSubview(makeThrowsView(desc, width: contentWidth))
        default:
            break
        }
    }

    struct CodeFieldParams {
        let code: String
        let language: String
        let contentWidth: CGFloat
        let fontSize: CGFloat
        let hasBg: Bool
    }

    private func addCodeField(_ params: CodeFieldParams, to stack: NSStackView) {
        let codeField = NSTextField(labelWithAttributedString: highlightedCodeString(params.code, language: params.language, fontSize: params.fontSize))
        codeField.maximumNumberOfLines = 0
        codeField.preferredMaxLayoutWidth = params.contentWidth
        if params.hasBg {
            codeField.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.5)
            codeField.wantsLayer = true
            codeField.layer?.cornerRadius = 3
        }
        stack.addArrangedSubview(codeField)
    }

    private func addDocField(_ text: String, to stack: NSStackView, contentWidth: CGFloat) {
        let docField = NSTextField(labelWithAttributedString:
            HoverMarkdownParser.attributedString(from: text, fontSize: 11, isCode: false))
        docField.maximumNumberOfLines = 0
        docField.preferredMaxLayoutWidth = contentWidth
        stack.addArrangedSubview(docField)
    }

    private func addSeparator(to stack: NSStackView, contentWidth: CGFloat) {
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(sep)
        NSLayoutConstraint.activate([sep.widthAnchor.constraint(equalToConstant: contentWidth)])
    }

    private func addDeprecationMessage(_ msg: String, to stack: NSStackView, contentWidth: CGFloat) {
        if msg != "This symbol is deprecated." {
            let depField = NSTextField(labelWithAttributedString:
                HoverMarkdownParser.attributedString(from: msg, fontSize: 11, isCode: false))
            depField.maximumNumberOfLines = 0
            depField.preferredMaxLayoutWidth = contentWidth
            depField.textColor = .systemOrange
            stack.addArrangedSubview(depField)
        }
    }

    private func highlightedCodeString(_ code: String, language: String, fontSize: CGFloat) -> NSAttributedString {
        let resolvedLanguage = normalizeHoverLanguage(language)
        let theme = ThemeManager.shared.builtInColors(for: isDarkAppearance ? .dark : .light)
        return MultiLanguageHighlighter().getAttributedString(
            for: code,
            language: resolvedLanguage,
            colors: theme,
            fontSize: fontSize
        )
    }

    private func normalizeHoverLanguage(_ language: String) -> String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty { return "text" }

        switch trimmed {
        case "ts":
            return "typescript"
        case "js":
            return "javascript"
        case "py":
            return "python"
        case "rb":
            return "ruby"
        case "sh", "shell", "zsh":
            return "bash"
        case "objc":
            return "objective-c"
        default:
            return trimmed
        }
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}
