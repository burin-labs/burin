//
//  DebugAdapterInstallSheet.swift
//  burin
//
//  Inline sheet presented when the user hits Play on a file whose debug
//  adapter isn't installed. Three visual modes matching the installer's
//  state machine: detected-missing (offer install), installing (progress
//  + live log), failed (error + manual fallback).
//

import SwiftUI
import BurinCore

struct DebugAdapterInstallSheet: View {
    let config: DAPLanguageConfig
    let host: HostOS
    /// Invoked with `true` when the install succeeds. Used by the editor
    /// to re-fire the original play action so the user doesn't have to
    /// click twice.
    let onFinished: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var installer = DAPAdapterInstaller.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            Divider()
            body(for: installer.state)
            Divider()
            footer
        }
        .padding(20)
        .frame(width: 560)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Debug support for \(displayLanguage)")
                .font(.title3).bold()
            Text("Adapter: \(config.adapterName)")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    // MARK: - Mode bodies

    @ViewBuilder
    private func body(for state: DAPAdapterInstaller.State) -> some View {
        switch state {
        case .idle:
            detectedMissingBody
        case .running:
            installingBody
        case .succeeded:
            succeededBody
        case .failed(let message):
            failedBody(message: message)
        }
    }

    private var detectedMissingBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let hint = config.installHint {
                Text(hint).font(.callout).foregroundColor(.secondary)
            }

            if let command = config.installCommands.command(for: host) {
                Text("Command that will run:").font(.caption).foregroundColor(.secondary)
                ScrollView(.horizontal) {
                    Text(command)
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.gray.opacity(0.1))
                }
            } else {
                Text("No automated install recipe for this OS. Install manually:")
                    .font(.caption).foregroundColor(.secondary)
                if let manual = config.installCommands.generic {
                    Text(manual).font(.system(.caption, design: .monospaced))
                }
            }
        }
    }

    private var installingBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.7)
                Text("Installing \(config.adapterName)...").font(.callout)
            }
            logScroll
        }
    }

    private var succeededBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Installed \(config.adapterName) successfully.", systemImage: "checkmark.circle.fill")
                .foregroundColor(.green)
            logScroll.frame(maxHeight: 120)
        }
    }

    private func failedBody(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Install failed: \(message)", systemImage: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            if let manual = config.installCommands.generic ?? config.installHint {
                Text("Manual fallback:").font(.caption).foregroundColor(.secondary)
                Text(manual).font(.system(.caption, design: .monospaced))
            }
            logScroll.frame(maxHeight: 180)
        }
    }

    private var logScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(installer.logLines.enumerated()), id: \.offset) { idx, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(idx)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 160)
            .background(Color.gray.opacity(0.08))
            .onChange(of: installer.logLines.count) { _, newCount in
                if newCount > 0 { proxy.scrollTo(newCount - 1, anchor: .bottom) }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Cancel") {
                installer.cancel()
                onFinished(false)
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Spacer()
            switch installer.state {
            case .idle:
                if config.installCommands.command(for: host) != nil {
                    Button("Install") {
                        Task {
                            let ok = await installer.run(for: config, host: host)
                            if ok {
                                onFinished(true)
                                dismiss()
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Copy install command") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            config.installCommands.generic ?? "",
                            forType: .string
                        )
                        #endif
                    }
                }
            case .running:
                Button("Cancel install") { installer.cancel() }
            case .succeeded:
                Button("Continue") {
                    onFinished(true)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            case .failed:
                Button("Close") {
                    onFinished(false)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var displayLanguage: String {
        switch config.languageId {
        case "cpp": return "C++"
        case "c": return "C"
        case "typescript": return "TypeScript"
        case "node": return "Node.js"
        default: return config.languageId.capitalized
        }
    }
}
