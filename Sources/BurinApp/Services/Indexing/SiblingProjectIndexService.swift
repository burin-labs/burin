//
//  SiblingProjectIndexService.swift
//  burin
//
//  Cheap sibling-project detection for proactive scope reminders.
//

import Foundation
import BurinCore

struct SiblingProjectDetectionSettings: Equatable {
    static let enabledDefaultsKey = "burin_siblingProjectDetectionEnabled"
    static let thresholdDefaultsKey = "burin_siblingProjectDetectionThreshold"
    static let defaultEnabled = true
    static let defaultThreshold = 4
    static let thresholdRange = 1...64

    var enabled: Bool
    var minimumNameLength: Int

    init(enabled: Bool = Self.defaultEnabled, minimumNameLength: Int = Self.defaultThreshold) {
        self.enabled = enabled
        self.minimumNameLength = Self.clampedThreshold(minimumNameLength)
    }

    static func load(defaults: UserDefaults = .standard) -> SiblingProjectDetectionSettings {
        let enabled: Bool
        if defaults.object(forKey: enabledDefaultsKey) == nil {
            enabled = defaultEnabled
        } else {
            enabled = defaults.bool(forKey: enabledDefaultsKey)
        }

        let rawThreshold = defaults.object(forKey: thresholdDefaultsKey) == nil
            ? defaultThreshold
            : defaults.integer(forKey: thresholdDefaultsKey)
        return SiblingProjectDetectionSettings(
            enabled: enabled,
            minimumNameLength: rawThreshold
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Self.enabledDefaultsKey)
        defaults.set(minimumNameLength, forKey: Self.thresholdDefaultsKey)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledDefaultsKey)
    }

    static func setMinimumNameLength(_ value: Int, defaults: UserDefaults = .standard) {
        defaults.set(clampedThreshold(value), forKey: thresholdDefaultsKey)
    }

    static func clampedThreshold(_ value: Int) -> Int {
        min(max(value, thresholdRange.lowerBound), thresholdRange.upperBound)
    }
}

@MainActor
final class SiblingProjectIndexService {
    struct Entry: Equatable, Sendable {
        let name: String
        let path: String
    }

    typealias Scanner = @Sendable (_ workspaceRoot: String) -> [Entry]

    static let shared = SiblingProjectIndexService()

    private struct Snapshot: Sendable {
        let workspaceRoot: String
        let parentPath: String
        let parentModificationDate: Date?
        let entries: [Entry]
    }

    private struct PendingScan {
        let workspaceRoot: String
        let generation: Int
        let task: Task<Snapshot, Never>
    }

    private let scanner: Scanner
    private var snapshot: Snapshot?
    private var pendingScan: PendingScan?
    private var scanGeneration = 0

    init(scanner: @escaping Scanner = { SiblingProjectIndexService.scanSiblings(ofWorkspaceRoot: $0) }) {
        self.scanner = scanner
    }

    /// The parent can be a directory of tens of thousands of entries (the OS
    /// temp directory took seconds), so the scan never runs on the main actor.
    func entries(forWorkspaceRoot workspaceRoot: String) async -> [Entry] {
        let root = Self.normalizedPath(workspaceRoot)
        guard !root.isEmpty else { return [] }

        if let snapshot, snapshot.workspaceRoot == root {
            if pendingScan?.workspaceRoot != root,
               snapshot.parentModificationDate != Self.modificationDate(path: snapshot.parentPath) {
                startScan(workspaceRoot: root)
            }
            return snapshot.entries
        }
        if let pendingScan, pendingScan.workspaceRoot == root {
            return await pendingScan.task.value.entries
        }
        return await startScan(workspaceRoot: root).value.entries
    }

    func refresh(workspaceRoot: String) {
        snapshot = nil
        let root = Self.normalizedPath(workspaceRoot)
        guard !root.isEmpty else {
            pendingScan = nil
            return
        }
        startScan(workspaceRoot: root)
    }

    func reminders(
        forMessage message: String,
        workspaceRoot: String,
        settings: SiblingProjectDetectionSettings = .load()
    ) async -> [ReminderSpec] {
        guard settings.enabled else { return [] }

        let messageTokens = Self.messageTokens(in: message)
        guard !messageTokens.isEmpty else { return [] }

        return await entries(forWorkspaceRoot: workspaceRoot)
            .filter { $0.name.count >= settings.minimumNameLength }
            .filter { messageTokens.contains($0.name.lowercased()) }
            .map(Self.reminderSpec(for:))
    }

    @discardableResult
    private func startScan(workspaceRoot root: String) -> Task<Snapshot, Never> {
        scanGeneration += 1
        let generation = scanGeneration
        let scanner = self.scanner
        let task = Task.detached(priority: .utility) {
            let parentPath = Self.parentPath(ofWorkspaceRoot: root)
            let parentModificationDate = Self.modificationDate(path: parentPath)
            return Snapshot(
                workspaceRoot: root,
                parentPath: parentPath,
                parentModificationDate: parentModificationDate,
                entries: scanner(root)
            )
        }
        pendingScan = PendingScan(workspaceRoot: root, generation: generation, task: task)
        Task { [weak self] in
            let result = await task.value
            guard let self, self.pendingScan?.generation == generation else { return }
            self.snapshot = result
            self.pendingScan = nil
        }
        return task
    }

    /// A parent with more visible entries than this is a downloads or scratch
    /// folder, not a folder of sibling projects; detection is skipped for it so
    /// the first message never waits seconds for a listing.
    nonisolated static let defaultEntryBudget = 2_000

    nonisolated static func scanSiblings(
        ofWorkspaceRoot root: String,
        entryBudget: Int = defaultEntryBudget
    ) -> [Entry] {
        let fileManager = FileManager.default
        let parentURL = URL(fileURLWithPath: parentPath(ofWorkspaceRoot: root))
        // The enumerator reads lazily, so stopping at the budget avoids listing the rest.
        guard let enumerator = fileManager.enumerator(
            at: parentURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator {
            guard urls.count < entryBudget else { return [] }
            urls.append(url)
        }

        return urls.compactMap { url -> Entry? in
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return nil
            }

            let path = normalizedPath(url.path)
            guard path != root else { return nil }

            let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !excludedDirectoryNames.contains(name) else { return nil }

            return Entry(name: name, path: path)
        }
        .sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private nonisolated static func parentPath(ofWorkspaceRoot root: String) -> String {
        URL(fileURLWithPath: root).deletingLastPathComponent().standardizedFileURL.path
    }

    private nonisolated static func modificationDate(path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    private nonisolated static func normalizedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private static func reminderSpec(for entry: Entry) -> ReminderSpec {
        let name = escapeScopeAlertText(entry.name)
        let path = escapeScopeAlertText(entry.path)
        return ReminderSpec(
            contentOrigin: .host,
            body: """
            <scope-alert kind="sibling_mention">
            The user mentioned '\(name)'. This is a sibling project at \(path), which is not in the current workspace anchor.
            Three options: add_root, reanchor, fork-to-new-session.
            </scope-alert>
            """,
            tags: ["scope_alert", "sibling_mention"],
            dedupeKey: "scope-alert/sibling-mention/\(entry.name.lowercased())",
            ttlTurns: 1,
            preserveOnCompact: false,
            propagate: .session,
            roleHint: .system
        )
    }

    private static func messageTokens(in text: String) -> Set<String> {
        Set(text.lowercased().split { character in
            character.isLetter || character.isNumber || character == "-" || character == "_" || character == "."
                ? false
                : true
        }.map(String.init))
    }

    private static func escapeScopeAlertText(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private nonisolated static let excludedDirectoryNames: Set<String> = [
        ".build",
        ".git",
        "DerivedData",
        "dist",
        "node_modules"
    ]
}
