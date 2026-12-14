//
//  FirstRunWizardStore.swift
//  BurinApp
//
//  Persistent first-run wizard progress under ~/.config/burin.
//

import Foundation

enum FirstRunWizardStep: String, Codable, CaseIterable {
    case providerDetection
    case privacyChoices
    case demoCTA
}

struct FirstRunWizardState: Codable, Equatable {
    var step: FirstRunWizardStep = .providerDetection
    var selectedProviderID: String?
    var remoteProviderConsent: Bool = false
    var demoAccepted: Bool = false
}

struct FirstRunWizardStore: Sendable {
    static let standard = FirstRunWizardStore()

    let configDirectory: URL

    init(
        configDirectory: URL = FirstRunWizardStore.defaultConfigDirectory()
    ) {
        self.configDirectory = configDirectory
    }

    var completedMarkerURL: URL {
        configDirectory.appendingPathComponent("wizard-completed", isDirectory: false)
    }

    var stateURL: URL {
        configDirectory.appendingPathComponent("wizard-state.json", isDirectory: false)
    }

    var shouldPresentOnLaunch: Bool {
        !FileManager.default.fileExists(atPath: completedMarkerURL.path)
    }

    func loadState() -> FirstRunWizardState {
        guard FileManager.default.fileExists(atPath: stateURL.path),
              let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(FirstRunWizardState.self, from: data) else {
            return FirstRunWizardState()
        }
        return state
    }

    func saveState(_ state: FirstRunWizardState) throws {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateURL, options: .atomic)
    }

    func markCompleted(_ state: FirstRunWizardState) throws {
        try saveState(state)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let marker = "completed_at=\(SharedISO8601.string(from: Date()))\n"
        try marker.write(to: completedMarkerURL, atomically: true, encoding: .utf8)
    }

    static func defaultConfigDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let xdg = environment["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("burin", isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("burin", isDirectory: true)
    }
}
