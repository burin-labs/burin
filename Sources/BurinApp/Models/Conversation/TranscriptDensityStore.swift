//
//  TranscriptDensityStore.swift
//  BurinApp
//
//  The IDE's live copy of the reader's transcript density. One process-wide
//  store, because density is a display preference of the person, not of a
//  conversation: the toolbar control, the View menu, the shortcut, and every
//  transcript read and write the same value, and the value round-trips through
//  `tui.transcriptDensity` so the TUI sees the same choice.
//

import BurinCore
import Combine
import SwiftUI

@MainActor
final class TranscriptDensityStore: ObservableObject {
    static let shared = TranscriptDensityStore()

    @Published private(set) var density: TranscriptDensity

    /// The last persistence failure, as a sentence a banner can show. Cleared by
    /// the next successful write. The in-memory value still changes on failure
    /// so the transcript follows the reader's choice for this session.
    @Published private(set) var persistenceError: String?

    private let configPath: String

    private var subscriptions: Set<AnyCancellable> = []

    init(
        configPath: String = TranscriptDensitySettings.configPath(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.configPath = configPath
        self.density = TranscriptDensitySettings.load(path: configPath)
        notificationCenter.publisher(for: .cycleTranscriptDensity)
            .sink { [weak self] _ in self?.cycle() }
            .store(in: &subscriptions)
        notificationCenter.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.reloadFromDisk() }
            .store(in: &subscriptions)
    }

    func set(_ density: TranscriptDensity) {
        guard density != self.density else { return }
        self.density = density
        do {
            try TranscriptDensitySettings.persist(density, path: configPath)
            persistenceError = nil
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    /// Cycle forward, matching the TUI's `ctrl+t`.
    func cycle() {
        set(density.next)
    }

    /// Re-read the persisted value, so a level set in the TUI while the IDE is
    /// open arrives when the window regains focus rather than on next launch.
    func reloadFromDisk() {
        let stored = TranscriptDensitySettings.load(path: configPath)
        if stored != density {
            density = stored
        }
    }
}

extension TranscriptDensity {
    /// The label a person reads. Protocol spelling stays in the raw value.
    var displayName: String {
        switch self {
        case .minimal: return L10n.TranscriptDensity.minimal
        case .standard: return L10n.TranscriptDensity.standard
        case .full: return L10n.TranscriptDensity.full
        }
    }
}

/// View → Transcript Density radio items. A check mark on the level in force;
/// choosing one sets it.
struct TranscriptDensityMenuItems: View {
    @ObservedObject var store: TranscriptDensityStore

    var body: some View {
        Picker(L10n.TranscriptDensity.title, selection: Binding(
            get: { store.density },
            set: { store.set($0) }
        )) {
            ForEach(TranscriptDensity.allCases, id: \.self) { level in
                Text(level.displayName).tag(level)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

/// The three-segment control above the transcript.
struct TranscriptDensityPicker: View {
    @ObservedObject var store: TranscriptDensityStore

    var body: some View {
        Picker(L10n.TranscriptDensity.title, selection: Binding(
            get: { store.density },
            set: { store.set($0) }
        )) {
            ForEach(TranscriptDensity.allCases, id: \.self) { level in
                Text(level.displayName).tag(level)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .labelsHidden()
        .fixedSize()
        .help(L10n.TranscriptDensity.help)
        .accessibilityLabel(L10n.TranscriptDensity.title)
        .accessibilityValue(store.density.displayName)
    }
}
