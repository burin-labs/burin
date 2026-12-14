//
//  StatusLineDetailStore.swift
//  BurinApp
//
//  The IDE's live copy of how much status line to show. One process-wide store:
//  it is a display preference of the person, and it round-trips through
//  `tui.statusLine` so the TUI sees the same choice.
//

import BurinCore
import Combine
import SwiftUI

@MainActor
final class StatusLineDetailStore: ObservableObject {
    static let shared = StatusLineDetailStore()

    @Published private(set) var detail: StatusLineDetail

    /// The last persistence failure, cleared by the next successful write. The
    /// in-memory value still changes on failure so this session follows the choice.
    @Published private(set) var persistenceError: String?

    private let configPath: String

    private var subscriptions: Set<AnyCancellable> = []

    init(
        configPath: String = StatusLineDetailSettings.configPath(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.configPath = configPath
        self.detail = StatusLineDetailSettings.load(path: configPath)
        notificationCenter.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.reloadFromDisk() }
            .store(in: &subscriptions)
    }

    func set(_ detail: StatusLineDetail) {
        guard detail != self.detail else { return }
        self.detail = detail
        do {
            try StatusLineDetailSettings.persist(detail, path: configPath)
            persistenceError = nil
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    /// Pick up a level set in the TUI while the IDE was open.
    func reloadFromDisk() {
        let stored = StatusLineDetailSettings.load(path: configPath)
        if stored != detail {
            detail = stored
        }
    }
}

extension StatusLineDetail {
    /// The label a person reads. Protocol spelling stays in the raw value.
    var displayName: String {
        switch self {
        case .simplified: return L10n.StatusLineDetail.simplified
        case .standard: return L10n.StatusLineDetail.standard
        }
    }
}

/// The settings row for the status-line detail level.
struct StatusLineDetailPicker: View {
    @ObservedObject var store: StatusLineDetailStore

    var body: some View {
        Picker(L10n.StatusLineDetail.title, selection: Binding(
            get: { store.detail },
            set: { store.set($0) }
        )) {
            ForEach(StatusLineDetail.allCases, id: \.self) { level in
                Text(level.displayName).tag(level)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 200)
        .help(L10n.StatusLineDetail.help)
        .accessibilityLabel(L10n.StatusLineDetail.title)
        .accessibilityValue(store.detail.displayName)
    }
}
