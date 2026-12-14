//
//  ReminderChipView.swift
//  BurinApp
//
//  Dedicated transcript lane for Harn reminder lifecycle events.
//

import Foundation
import BurinCore
import SwiftUI

/// Reader-facing form of a reminder body. Harn frames agent-facing context in
/// XML-style blocks (`<workspace-anchor>` … `</workspace-anchor>`); those tags
/// are markup for the model, so the card names the block and drops the tags.
struct ReminderPresentation: Equatable {
    let title: String
    let body: String

    // A line that is nothing but one opening or closing lowercase tag. Inline
    // text such as `Vec<String>` is left alone.
    private static let tagLine = try? NSRegularExpression(
        pattern: #"^[ \t]*<(/?)([a-z][a-z0-9_-]*)(?:\s[^>]*)?>[ \t]*$"#,
        options: [.anchorsMatchLines]
    )

    /// A scope alert shown without its action bar reads as a notice about a
    /// path outside the workspace, with markup and option list removed by the
    /// scope-alert owner.
    init(reminder: ReminderEntry) {
        if let scopeAlert = ScopeAlertReminderContext(reminder: reminder, workspace: nil) {
            self.init(title: L10n.Reminders.outsideWorkspace, body: scopeAlert.message)
        } else {
            self.init(body: reminder.body)
        }
    }

    private init(title: String, body: String) {
        self.title = title
        self.body = body
    }

    init(body raw: String) {
        var title: String?
        var kept: [Substring] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = Self.tagLine?.firstMatch(in: text, range: range),
                  let closing = Range(match.range(at: 1), in: text),
                  let name = Range(match.range(at: 2), in: text)
            else {
                kept.append(line)
                continue
            }
            if title == nil, text[closing].isEmpty {
                title = Self.humanized(String(text[name]))
            }
        }
        self.init(
            title: title ?? "Reminder",
            body: kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func humanized(_ tag: String) -> String {
        let words = tag.replacingOccurrences(of: "_", with: "-").split(separator: "-")
        guard let first = words.first else { return "Reminder" }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst().map(String.init))
            .joined(separator: " ")
    }
}

struct ReminderChipView: View {
    let reminder: ReminderEntry
    @State private var isExpanded: Bool
    private let presentation: ReminderPresentation

    init(reminder: ReminderEntry, initiallyExpanded: Bool = false) {
        self.reminder = reminder
        self.presentation = ReminderPresentation(reminder: reminder)
        self._isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            Text(presentation.body)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.primary)
                .lineLimit(revealsDetails ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)

            if revealsDetails {
                metadataFooter
            }
        }
        .padding(8)
        .background(accentColor.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(accentColor.opacity(0.22), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
        .contentShape(Rectangle())
        .onTapGesture {
            isExpanded.toggle()
        }
        .help(helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityAction { isExpanded.toggle() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "bell.badge")
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(accentColor)
            Text(presentation.title)
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(accentColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            Image(systemName: revealsDetails ? "chevron.up" : "chevron.down")
                .font(AgentTypography.font(9, minimum: 8))
                .foregroundColor(.secondary)
        }
    }

    private var metadataFooter: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(metadataLines, id: \.self) { line in
                Text(line)
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private var metadataLines: [String] {
        var lines: [String] = []
        if !reminder.tags.isEmpty {
            lines.append("tags: \(reminder.tags.joined(separator: ", "))")
        }
        if let source = nonEmpty(reminder.source) {
            lines.append("source: \(source)")
        }
        if let roleHint = nonEmpty(reminder.roleHint) {
            lines.append("role_hint: \(roleHint)")
        }
        if let renderedRole = nonEmpty(reminder.renderedRole) {
            lines.append("rendered_role: \(renderedRole)")
        }
        if let firedAtTurn = reminder.firedAtTurn {
            lines.append("fired_at_turn: \(firedAtTurn)")
        }
        if let ttl = reminder.ttlTurnsRemaining {
            lines.append("ttl_turns_remaining: \(ttl)")
        }
        if let dedupeKey = nonEmpty(reminder.dedupeKey) {
            lines.append("dedupe_key: \(dedupeKey)")
        }
        return lines
    }

    private var accentColor: Color {
        switch reminder.roleHint {
        case "system":
            return BurinColors.info
        case "developer":
            return BurinColors.reasoning
        case "user_block":
            return .orange
        case "ephemeral_cache":
            return .gray
        default:
            return .secondary
        }
    }

    private var revealsDetails: Bool {
        isExpanded
    }

    private var helpText: String {
        ([presentation.body] + metadataLines).joined(separator: "\n")
    }

    private var accessibilityText: String {
        let metadata = metadataLines.isEmpty ? "" : ". \(metadataLines.joined(separator: ". "))"
        return "\(presentation.title). \(presentation.body)\(metadata)"
    }

    private func nonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }
}
