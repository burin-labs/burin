//
//  PersonaFixtureRunSheet.swift
//  BurinApp
//
//  Sheet that runs a persona fixture against the configured executor (the
//  synthetic executor by default), then renders the resulting transcript,
//  handoffs, redacted receipt, and cost reconciliation.
//

import SwiftUI
import BurinCore

struct PersonaFixtureRunSheet: View {
    let manifest: PersonaManifest
    let fixture: PersonaFixture
    @ObservedObject var store: PersonaManagerStore
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if let error = store.fixtureError {
                Text(error)
                    .foregroundColor(.red)
                    .font(.burin(BurinFontSize.body))
            }

            if let result = store.lastFixtureRun, result.fixtureName == fixture.name {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        statusRow(result)
                        costRow(result)
                        transcriptSection(result)
                        handoffSection(result)
                        receiptSection(result)
                    }
                }
            } else if store.isRunningFixture {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.7)
                    Text("Running \(fixture.name)…")
                        .font(.burin(BurinFontSize.body))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 30)
            } else {
                Text("Press Run to execute the \(fixture.name) fixture against the \(manifest.name) pipeline. The default executor is synthetic — no LLM calls or external commands are made.")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            }

            HStack {
                Button("Close", action: onClose)
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(action: { Task { await store.runFixture(manifest, fixtureName: fixture.name) } }, label: {
                    Label("Run fixture", systemImage: "play.fill")
                })
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(store.isRunningFixture)
            }
        }
        .padding(20)
        .frame(width: 640, height: 600)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: manifest.iconName)
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(BurinColors.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(manifest.name), \(fixture.name)")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text(fixture.description)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }

    private func statusRow(_ result: PersonaFixtureRunResult) -> some View {
        HStack(spacing: 8) {
            Image(systemName: statusIcon(result.status))
                .foregroundColor(statusColor(result.status))
            Text("Status: \(result.status)")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Spacer()
            Text(String(format: "%.2fs", result.durationSeconds))
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
        }
    }

    private func costRow(_ result: PersonaFixtureRunResult) -> some View {
        HStack(spacing: 12) {
            costCell(label: String(localized: "Estimated"), cents: result.estimatedCostCents)
            costCell(label: String(localized: "Actual"), cents: result.actualCostCents)
        }
    }

    private func costCell(label: String, cents: Int?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
            Text(cents.map { String(format: "$%.2f", Double($0) / 100.0) } ?? "—")
                .font(.burin(BurinFontSize.body, weight: .semibold))
        }
        .padding(8)
        .background(BurinColors.surfaceChrome)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func transcriptSection(_ result: PersonaFixtureRunResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Transcript")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            VStack(alignment: .leading, spacing: 2) {
                ForEach(result.transcript) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(line.kind.rawValue.uppercased())
                            .font(.burin(BurinFontSize.caption, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: 70, alignment: .leading)
                        Text(line.text)
                            .font(.burin(BurinFontSize.body))
                    }
                }
            }
            .padding(8)
            .background(BurinColors.surfaceChrome)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private func handoffSection(_ result: PersonaFixtureRunResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Handoffs")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            if result.handoffs.isEmpty {
                Text("No handoffs were emitted.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            } else {
                ForEach(result.handoffs) { handoff in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(handoff.name)
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                        Text(harnPretty(handoff.payload))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(BurinColors.surfaceChrome)
                            .continuousCornerRadius(BurinCornerRadius.sm)
                    }
                }
            }
        }
    }

    private func receiptSection(_ result: PersonaFixtureRunResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Receipt (redacted)")
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                if !manifest.receipts.redactPaths.isEmpty {
                    Text("\(manifest.receipts.redactPaths.count) path(s) redacted")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
            }
            Text(harnPretty(result.receipt))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(BurinColors.surfaceChrome)
                .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    // MARK: - Helpers

    private func statusIcon(_ status: String) -> String {
        switch status {
        case "completed": return "checkmark.circle.fill"
        case "blocked": return "exclamationmark.octagon.fill"
        case "skipped": return "minus.circle.fill"
        default: return "clock.fill"
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "completed": return .green
        case "blocked": return .orange
        case "skipped": return .gray
        default: return .secondary
        }
    }

    private func harnPretty(_ value: HarnValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return value.description
    }
}
