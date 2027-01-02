//
//  TestbenchReplaySidebarView.swift
//  burin
//
//  The project's recorded runs, and the form that records a new one.
//

import Foundation
import BurinCore
import SwiftUI

struct TestbenchReplaySidebarView: View {
    @ObservedObject var store: TestbenchReplayStore
    @ObservedObject var fileSystem: FileSystemModel
    @StateObject private var modelRegistry = ModelRegistry.shared
    @State private var showRecord = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if showRecord || store.tapes.isEmpty || store.recording?.isRunning == true
                || store.studioResult?.checkPassedBefore == true {
                StudioRecordPanel(store: store, fileSystem: fileSystem, modelRegistry: modelRegistry)
            }
            if let error = store.lastError {
                errorBanner(error)
            }
            if store.tapes.isEmpty {
                emptyState
            } else {
                StudioRunList(store: store)
            }
        }
        .accessibilityIdentifier("testbench.replay.sidebar")
    }

    private var header: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text("Replay")
                .font(.burin(BurinFontSize.headline, weight: .semibold))
            Spacer(minLength: BurinSpacing.xs)
            if !store.tapes.isEmpty {
                Button(action: { showRecord.toggle() }, label: {
                    Image(systemName: showRecord ? "xmark.circle" : "plus.circle")
                        .font(.burin(BurinFontSize.bodyLarge))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(showRecord ? String(localized: "Close the new run form") : String(localized: "Record a new run"))
                .accessibilityLabel("Record a new run")
                .accessibilityIdentifier("studio.record.toggle")
            }
            Button(action: { store.refresh() }, label: {
                Image(systemName: "arrow.clockwise")
                    .font(.burin(BurinFontSize.bodyLarge))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Refresh")
            .accessibilityLabel("Refresh")
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text("No recorded runs")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text("Record a run above. Older runs in this project's .harn-runs folder are no longer listed.")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(text)
                .font(.burin(BurinFontSize.body))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(BurinSpacing.md)
        .background(Color.orange.opacity(0.1))
        .borderBottom()
    }
}
