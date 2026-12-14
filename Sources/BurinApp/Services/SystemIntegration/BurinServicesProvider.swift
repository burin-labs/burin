//
//  BurinServicesProvider.swift
//  BurinApp
//

import Foundation
import AppKit

@objc final class BurinServicesProvider: NSObject {
    @objc(openInBurin:userData:error:)
    func openInBurin(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let url = firstFileURL(from: pasteboard) else {
            error.pointee = "Burin Code could not find a file or folder in the selection."
            return
        }

        guard let action = BurinFileOpenResolver.action(for: url) else {
            error.pointee = "Burin Code could not open the selected file or folder."
            return
        }
        Task { @MainActor in
            SystemIntegrationActionDispatcher.dispatch(action)
        }
    }

    @objc(runBurinTaskOnSelection:userData:error:)
    func runBurinTaskOnSelection(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let text = pasteboard.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            error.pointee = "Burin Code could not find text in the selection."
            return
        }
        Task { @MainActor in
            SystemIntegrationActionDispatcher.dispatch(
                .runAgentTask(
                    prompt: text,
                    projectPath: AssistiveCommandRouterProjectRoot.shared.path
                )
            )
        }
    }

    private func firstFileURL(from pasteboard: NSPasteboard) -> URL? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL],
           let first = urls.first {
            return first
        }

        guard let file = pasteboard.propertyList(forType: .fileURL) as? String else {
            return nil
        }
        return URL(string: file)
    }

}
