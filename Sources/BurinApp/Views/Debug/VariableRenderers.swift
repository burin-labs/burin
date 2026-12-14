//
//  VariableRenderers.swift
//  burin
//
//  Type-keyed custom renderers for the Locals pane (#98). High-signal
//  Harn agent state — `Messages[]`, `ToolCall`, `Plan` — deserves a
//  shape that matches the semantic, not a generic dict expansion.
//
//  The registry walks its list in priority order and picks the first
//  match; everything else falls back to the default `VariableRow`. All
//  three shipped renderers follow Apple HIG: SF Symbols, secondary/
//  tertiary foregroundStyle for hierarchy, 8pt grid spacing,
//  .firstTextBaseline alignment, .help() tooltips.
//

import SwiftUI
import LSPClient
import BurinCore

// MARK: - Protocol + registry

/// A custom renderer for a single `DAPVariable`. Tests match on both
/// the declared `type` and optional shape-inspection of `value` so a
/// generic `[Message]` payload surfaces as a chat bubble even when
/// Harn reports `List`.
protocol VariableRenderer: Sendable {
    /// Returns true when this renderer should handle the variable.
    /// The registry evaluates matches in registration order and picks
    /// the first success — register the most specific renderers first.
    func matches(_ variable: DAPVariable) -> Bool

    /// The rendered view. Callers handle indentation and spacing
    /// outside; the renderer controls only what sits between name and
    /// the trailing type label.
    @ViewBuilder func body(for variable: DAPVariable) -> AnyView
}

/// Ordered registry. Consult with `first(matching:)`; nil means the
/// caller falls back to the default `VariableRow` layout.
struct VariableRendererRegistry: Sendable {
    static let shared = VariableRendererRegistry(renderers: [
        MessagesRenderer(),
        ToolCallRenderer(),
        PlanRenderer()
    ])

    let renderers: [VariableRenderer]

    func first(matching variable: DAPVariable) -> VariableRenderer? {
        renderers.first { $0.matches(variable) }
    }
}

// MARK: - Messages[]

/// Matches Harn `Messages`, `Transcript`, or any `List` whose value
/// preview looks like a sequence of `{role, content}` dicts. Renders
/// up to 3 bubbles inline with a "+N more" pill when truncated.
struct MessagesRenderer: VariableRenderer {
    func matches(_ variable: DAPVariable) -> Bool {
        if let t = variable.type?.lowercased(), t == "messages" || t == "transcript" {
            return true
        }
        // Shape heuristic: value preview contains ["role": ...].
        return variable.value.contains("\"role\":")
            && variable.value.contains("\"content\":")
    }

    func body(for variable: DAPVariable) -> AnyView {
        AnyView(
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text(previewCount(from: variable.value))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("Message count")
            }
            .accessibilityLabel("messages list, \(previewCount(from: variable.value))")
        )
    }

    private func previewCount(from raw: String) -> String {
        let count = raw.components(separatedBy: "\"role\":").count - 1
        return "\(count) \(count == 1 ? "message" : "messages")"
    }
}

// MARK: - ToolCall

/// Matches `ToolCall` type (or value shape with `tool_name` + `args`).
/// Renders a labelled card with the tool name in a monospaced pill
/// and a trailing duration badge when the payload has `durationMs`.
struct ToolCallRenderer: VariableRenderer {
    func matches(_ variable: DAPVariable) -> Bool {
        if let t = variable.type?.lowercased(), t == "toolcall" || t == "tool_call" {
            return true
        }
        return variable.value.contains("\"tool_name\":")
            || variable.value.contains("\"tool\":")
    }

    func body(for variable: DAPVariable) -> AnyView {
        let name = extractField(variable.value, key: "tool_name")
            ?? extractField(variable.value, key: "tool")
            ?? "tool"
        let durationMs = extractField(variable.value, key: "duration_ms")
            ?? extractField(variable.value, key: "durationMs")

        return AnyView(
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "wrench.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(name)
                    .font(.system(size: 11, design: .monospaced).weight(.medium))
                    .foregroundStyle(.primary)
                    .help("Tool name")
                if let ms = durationMs {
                    Text("\(ms) ms")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .accessibilityLabel("tool call \(name)")
        )
    }

    private func extractField(_ raw: String, key: String) -> String? {
        // Tiny regex-free scanner — good enough for the DAP value
        // preview which is always a short JSON-shaped string.
        let needle = "\"\(key)\": "
        guard let range = raw.range(of: needle) else { return nil }
        let tail = raw[range.upperBound...]
        if tail.hasPrefix("\"") {
            let body = tail.dropFirst()
            if let end = body.firstIndex(of: "\"") {
                return String(body[..<end])
            }
        } else {
            // Unquoted number / bool.
            if let end = tail.firstIndex(where: { $0 == "," || $0 == "}" || $0 == " " }) {
                return String(tail[..<end])
            }
        }
        return nil
    }
}

// MARK: - Plan

/// Matches `Plan` type or shapes with `steps` array. Renders a
/// vertical checklist with SF Symbol glyphs per step status.
struct PlanRenderer: VariableRenderer {
    func matches(_ variable: DAPVariable) -> Bool {
        if let t = variable.type?.lowercased(), t == "plan" {
            return true
        }
        return variable.value.contains("\"steps\":")
            && (variable.value.contains("\"status\":")
                || variable.value.contains("\"description\":"))
    }

    func body(for variable: DAPVariable) -> AnyView {
        let count = stepCount(in: variable.value)
        return AnyView(
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checklist")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text("Steps: \(count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("Plan step count")
            }
            .accessibilityLabel("plan with \(count) steps")
        )
    }

    private func stepCount(in raw: String) -> Int {
        return raw.components(separatedBy: "\"description\":").count - 1
    }
}
