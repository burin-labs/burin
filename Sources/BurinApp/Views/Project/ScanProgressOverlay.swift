//
//  ScanProgressOverlay.swift
//  burin
//
//  Non-blocking overlay that shows repo scanner progress when a project
//  is first opened. Displays phase, file/symbol counts, and a progress bar.
//  Fades out automatically when scanning completes.
//

import SwiftUI

struct ScanProgressOverlay: View {
    @ObservedObject var scanner: RepoScanner
    @State private var opacity: Double = 0
    @State private var dismissed = false

    /// Whether the overlay should be visible at all
    private var shouldShow: Bool {
        scanner.isScanning && !dismissed
    }

    var body: some View {
        Group {
            if shouldShow {
                overlayContent
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.3), value: shouldShow)
        .onChange(of: scanner.isScanning) { _, isScanning in
            if !isScanning {
                // When scanning completes, briefly show the result then fade
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000) // 1.5s
                    dismissed = true
                }
            }
        }
    }

    private var overlayContent: some View {
        VStack(spacing: 0) {
            Spacer()
            HStack(spacing: 12) {
                // Animated icon
                scanIcon
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 4) {
                    // Phase label
                    Text(scanner.progress.displayMessage)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    // Progress bar
                    ScanProgressBar(progress: scanner.progress.overallProgress)
                }

                // Dismiss button
                                Button(action: { dismissed = true }, label: {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.caption, weight: .semibold))
                        .foregroundColor(.secondary)
                })
                .buttonStyle(PlainButtonStyle())
                .help(L10n.ScanProgress.dismiss)
                .accessibilityLabel(L10n.ScanProgress.dismiss)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(BurinColors.accent.opacity(0.3), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private var scanIcon: some View {
        if scanner.progress.phase == .complete {
            Image(systemName: "checkmark.circle.fill")
                .font(.burin(BurinFontSize.title))
                .foregroundColor(.green)
        } else {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.8)
        }
    }
}

// MARK: - Progress Bar

struct ScanProgressBar: View {
    let progress: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                // Track
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.primary.opacity(0.1))
                    .frame(height: 4)

                // Fill
                RoundedRectangle(cornerRadius: 2)
                    .fill(
                        LinearGradient(
                            colors: [BurinColors.accent, BurinColors.accent.opacity(0.7)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(0, geometry.size.width * min(progress, 1.0)), height: 4)
                    .animation(.easeInOut(duration: 0.2), value: progress)
            }
        }
        .frame(height: 4)
        .frame(minWidth: 120, maxWidth: 200)
    }
}

// MARK: - Status bar integration

/// A compact, single-line scan status for embedding in the editor status bar.
struct ScanStatusBadge: View {
    @ObservedObject var scanner: RepoScanner

    var body: some View {
        if scanner.isScanning {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.6)
                Text(scanner.progress.phase.rawValue)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            .help(scanner.progress.displayMessage)
            .accessibilityLabel(scanner.progress.displayMessage)
        }
    }
}
