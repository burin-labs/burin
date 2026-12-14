//
//  EnvironmentScanner.swift
//  burin
//
//  SwiftUI-observable wrapper around BurinCore.EnvironmentScannerCore. The
//  catalog, scanning, and per-OS install dispatch all live in BurinCore so
//  the GUI and eval preflight script share a single source of truth. This
//  file is the GUI shell only.
//

import Foundation
import BurinCore

// Re-export BurinCore types under their historical names so existing
// SwiftUI call sites keep compiling.
typealias ToolCategory = BurinCore.ToolCategory
typealias ToolStatus = BurinCore.ToolStatus
typealias DetectedTool = BurinCore.DetectedTool

@MainActor
class EnvironmentScanner: ObservableObject {
    static let shared = EnvironmentScanner()

    @Published var tools: [DetectedTool] = []
    @Published var isScanning = false
    @Published var lastScanDate: Date?

    var autoDetectEnabled: Bool {
        get {
            let key = "burin_envAutoDetect"
            if UserDefaults.standard.object(forKey: key) == nil { return true }
            return UserDefaults.standard.bool(forKey: key)
        }
        set { UserDefaults.standard.set(newValue, forKey: "burin_envAutoDetect") }
    }

    private let core: EnvironmentScannerCore
    /// The whole-catalog detection. Injectable so a test can stand in a
    /// detector that could not run, which a real host rarely produces on cue.
    private let detect: @Sendable () async -> [DetectedTool]?

    init(detect: (@Sendable () async -> [DetectedTool]?)? = nil) {
        let core = EnvironmentScannerCore()
        self.core = core
        self.detect = detect ?? { await core.scanResult() }
    }

    // MARK: - Scanning

    /// True when the last scan could not be run at all, as opposed to running
    /// and finding nothing. The pane must say which of the two happened:
    /// an empty list is a real answer for a machine with no tools installed,
    /// and bc#8991 is what a surface looks like when it cannot tell them apart.
    @Published var lastScanUnavailable = false

    func scanAll() async {
        isScanning = true
        defer { isScanning = false }

        if let detected = await detect() {
            tools = detected
            lastScanUnavailable = false
            lastScanDate = Date()
        } else {
            lastScanUnavailable = true
        }
    }

    func scanSingle(toolId: String) async {
        guard let result = await core.scan(toolId: toolId) else { return }
        if let idx = tools.firstIndex(where: { $0.id == toolId }) {
            tools[idx] = result
        } else {
            tools.append(result)
        }
    }

    func install(toolId: String) async {
        guard let result = await core.install(toolId: toolId) else { return }
        if let idx = tools.firstIndex(where: { $0.id == toolId }) {
            tools[idx] = result
        } else {
            tools.append(result)
        }
    }
}
