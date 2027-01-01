//
//  DebugManager+LaunchForLanguage.swift
//  burin
//
//  Generic per-language DAP launch path. Looks up the adapter via
//  `DAPAdapterCatalog`, resolves the candidate binary on disk, and hands
//  the universal DAP wire flow off to `DebugManager.startSession`. The
//  Harn-specific reverse-request bridge is NOT installed here — it stays
//  scoped to `startHarn`, per the design note in the session prompt.
//

import Foundation
import BurinCore
import LSPClient

extension DebugManager {

    /// Result of a per-language launch attempt. Distinct from
    /// `HarnStartResult` because the non-Harn path has its own failure
    /// modes (adapter not installed, language unsupported).
    enum LanguageStartResult: Sendable, Equatable {
        case started
        case unsupportedLanguage(fileExtension: String)
        case adapterMissing(languageId: String, adapterName: String)
        case fileUnreadable(String)
    }

    /// Launch the DAP adapter for `filePath`'s language. `.harn` files
    /// short-circuit into the Harn-specific path (which installs the host
    /// bridge); everything else goes through the generic catalog.
    ///
    /// `customLaunchArgs` lets the launch-config editor override the
    /// catalog defaults (e.g., a specific binary for Rust, `buildFlags`
    /// for Go). Pass `nil` for "use the catalog defaults as-is".
    @discardableResult
    @MainActor
    func startForLanguage(
        filePath: String,
        projectRoot: String,
        programOverride: String? = nil,
        programArgs: [String] = [],
        customLaunchArgs: [String: Any]? = nil,
        stopOnEntry: Bool = false,
        in window: EditorServices? = nil
    ) async -> LanguageStartResult {
        let ext = (filePath as NSString).pathExtension.lowercased()

        guard FileManager.default.isReadableFile(atPath: filePath) else {
            appendOutput(category: "stderr", text: "Cannot read source file at \(filePath)")
            return .fileUnreadable(filePath)
        }

        guard let config = DAPAdapterCatalog.shared.config(forExtension: ext) else {
            appendOutput(category: "stderr",
                         text: "No debug adapter registered for .\(ext) files.")
            return .unsupportedLanguage(fileExtension: ext)
        }

        guard let resolved = DAPAdapterCatalog.shared.resolve(forLanguageId: config.languageId) else {
            appendOutput(category: "stderr",
                         text: "Debug adapter '\(config.adapterName)' for \(config.languageId) is not installed.")
            return .adapterMissing(languageId: config.languageId, adapterName: config.adapterName)
        }

        if isDebugging {
            await stopSession()
        }

        restoreBreakpoints(projectRoot: projectRoot)

        let sessionEntry = HarnSessionEntry(
            kind: .debugLaunch,
            label: URL(fileURLWithPath: filePath).lastPathComponent,
            projectRoot: projectRoot,
            pipelinePath: filePath,
            task: "\(config.languageId) debug",
            model: nil,
            provider: nil,
            state: .starting
        )
        HarnSessionRegistry.shared.register(sessionEntry)
        self.activeDebugSessionId = sessionEntry.id

        let adapterConfig = DebugAdapterConfig(
            adapterPath: resolved.adapterPath,
            adapterArgs: resolved.adapterArgs,
            type: config.languageId,
            extraEnvironment: [:]
        )

        // Build merged launch args: catalog defaults ⊕ custom overrides
        // from the launch-config editor, if any.
        var mergedArgs = config.defaultLaunchArgs
        if let overrides = customLaunchArgs {
            for (k, v) in overrides { mergedArgs[k] = v }
        }
        let extraJSON = try? JSONSerialization.data(withJSONObject: mergedArgs)

        let launchConfig = DebugLaunchConfig(
            program: programOverride ?? filePath,
            args: programArgs,
            cwd: projectRoot,
            env: [:],
            stopOnEntry: stopOnEntry,
            type: config.languageId,
            pythonPath: nil,
            runtimeArgs: nil,
            extraLaunchArgsJSON: extraJSON
        )

        // Explicitly clear any Harn-specific pre-launch hook left over
        // from a prior session so the generic path never wires a bridge
        // that doesn't belong.
        preLaunchHook = nil

        await startSession(
            config: adapterConfig,
            projectRoot: projectRoot,
            launchArgs: launchConfig,
            in: window
        )
        return .started
    }

    /// True when the currently open file has a registered DAP adapter
    /// (installed or not). Used by the editor toolbar to light up the
    /// play button without promising success.
    static func isDebuggable(fileExtension ext: String) -> Bool {
        if ext.lowercased() == "harn" { return true }
        return DAPAdapterCatalog.shared.config(forExtension: ext) != nil
    }
}
