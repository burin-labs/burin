//
//  EngineVersionAlert.swift
//  BurinApp
//
//  Presents the result of `EngineVersionProbe.run()` in an NSAlert.
//  Triggered by the Debug menu's "Show Engine Version…" item. Lives
//  on the main thread; the subprocess runs on a background queue so
//  the UI doesn't stall while the Harn binary launches.
//

import AppKit
import Foundation

enum EngineVersionAlert {
    static func show() {
        Task.detached(priority: .userInitiated) {
            let result = Result<EngineVersionResult, Error> {
                // swiftlint:disable:next core_process_launch
                try EngineVersionProbe.run()
            }
            await MainActor.run {
                present(result)
            }
        }
    }

    @MainActor
    private static func present(_ result: Result<EngineVersionResult, Error>) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        switch result {
        case .success(let probe):
            alert.messageText = String(localized: "Burin engine version")
            alert.informativeText = EngineVersionProbe.summarize(probe)
            if probe.exitCode != 0 {
                alert.alertStyle = .warning
                alert.informativeText += "\n\nExit code: \(probe.exitCode)"
            }
        case .failure(let error):
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not probe engine version")
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }
}
