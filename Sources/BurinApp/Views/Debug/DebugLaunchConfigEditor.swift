//
//  DebugLaunchConfigEditor.swift
//  burin
//
//  Lightweight prompt sheet for languages where "the thing to debug" isn't
//  the source file itself (Rust/Go/C-family need a built artifact). The
//  catalog entry's `promptFields` drives which inputs render, so adding a
//  language is JSON-only.
//

import SwiftUI
import BurinCore

struct DebugLaunchConfigEditor: View {
    let config: DAPLanguageConfig
    /// Initial program path — typically the currently open file, but the
    /// user is expected to edit this for compiled languages.
    let initialProgram: String
    let initialCwd: String
    let onLaunch: (_ program: String, _ args: [String], _ cwd: String, _ extra: [String: Any]) -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var program: String = ""
    @State private var argsLine: String = ""
    @State private var cwd: String = ""
    @State private var buildFlags: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            form
            Spacer(minLength: 0)
            footer
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            program = initialProgram
            cwd = initialCwd
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Launch \(config.languageId) debug session")
                .font(.title3).bold()
            Text("Adapter: \(config.adapterName)")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            if config.promptFields.contains(.program) {
                labeledField(String(localized: "Program"),
                             help: programHelp,
                             text: $program)
            }
            if config.promptFields.contains(.args) {
                labeledField(String(localized: "Arguments (space-separated)"),
                             help: String(localized: "Forwarded as argv to the target program."),
                             text: $argsLine)
            }
            if config.promptFields.contains(.cwd) {
                labeledField(String(localized: "Working directory"),
                             help: String(localized: "Default is the project root."),
                             text: $cwd)
            }
            if config.promptFields.contains(.buildFlags) {
                labeledField(String(localized: "Build flags"),
                             help: String(localized: "Passed to the adapter (e.g., `-tags=integration` for Go)."),
                             text: $buildFlags)
            }
        }
    }

    private var programHelp: String {
        switch config.languageId {
        case "rust":
            return "Absolute path to the built binary (e.g., target/debug/<crate>)."
        case "go":
            return "Source file or package directory; dlv builds it."
        case "swift":
            return "Built binary from `swift build` (.build/debug/<target>)."
        case "c", "cpp":
            return "Compiled executable (compile with -g)."
        default:
            return "Entry-point file or built binary."
        }
    }

    private func labeledField(_ title: String, help: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            TextField(title, text: text)
                .textFieldStyle(.burin)
            Text(help).font(.caption2).foregroundColor(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            Button("Cancel") {
                onCancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Launch") {
                let trimmedArgs = argsLine
                    .split(separator: " ", omittingEmptySubsequences: true)
                    .map(String.init)
                var extra: [String: Any] = [:]
                if !buildFlags.isEmpty {
                    extra["buildFlags"] = buildFlags
                }
                onLaunch(
                    program,
                    trimmedArgs,
                    cwd.isEmpty ? initialCwd : cwd,
                    extra
                )
                dismiss()
            }
            .disabled(program.isEmpty)
            .keyboardShortcut(.defaultAction)
        }
    }
}
