//
//  WorkspaceTrustPrompt.swift
//  BurinApp
//
//  Native presentation of the first-run setup card, shown as a folder opens.
//  What it asks, its wording and its default come from the shared first-run
//  contract (`FirstRunSetupCard`), the same one the terminal app asks.
//

import AppKit
import BurinCore

@MainActor
protocol WorkspaceTrustPrompting {
    /// Ask the card without blocking the app. `answer` receives the choice, or
    /// nil when the person dismissed the card.
    func presentFirstRunSetup(
        projectRoot: String,
        card: FirstRunSetupCard,
        answer: @escaping @MainActor (FirstRunSetupOption?) -> Void
    )
}

/// The facts the IDE owns for the first-run contract, and where its
/// destination answer is saved.
@MainActor
struct FirstRunHost {
    var hostedCredential: () -> Bool
    var destinationSaved: () -> Bool
    var saveDestination: (InferenceReach) -> Void

    static let live = FirstRunHost(
        hostedCredential: { ModelProviderStatus.hasHostedCredential },
        destinationSaved: { PrivacyProfileStore.shared.isSaved },
        saveDestination: { PrivacyProfileStore.shared.setInferenceReach($0) }
    )
}

/// A sheet on the window, so the rest of the app, the integrated terminal
/// included, keeps drawing while the card waits for an answer.
struct WorkspaceTrustAlertPrompt: WorkspaceTrustPrompting {
    func presentFirstRunSetup(
        projectRoot: String,
        card: FirstRunSetupCard,
        answer: @escaping @MainActor (FirstRunSetupOption?) -> Void
    ) {
        // Asked on the next turn of the run loop, after the folder's first
        // frame, and on whichever window is on screen by then.
        Task { @MainActor in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = card.title
            alert.informativeText = String(localized: "\(card.question)\n\n\(projectRoot)\n\n\(card.detail)")

            let choices = FirstRunChoiceList(card: card)
            alert.accessoryView = choices.view
            alert.addButton(withTitle: L10n.FirstRunSetup.continueButton)
            alert.addButton(withTitle: L10n.Common.cancel)

            let finish: @MainActor (NSApplication.ModalResponse) -> Void = { response in
                answer(response == .alertFirstButtonReturn ? card.options[choices.selectedIndex] : nil)
            }
            if let window = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) {
                alert.beginSheetModal(for: window) { response in
                    MainActor.assumeIsolated { finish(response) }
                }
            } else {
                finish(alert.runModal())
            }
        }
    }
}

/// One radio button per answer, starting on the card's restrictive default.
@MainActor
private final class FirstRunChoiceList: NSObject {
    let view: NSStackView
    private(set) var selectedIndex: Int
    private var buttons: [NSButton] = []

    init(card: FirstRunSetupCard) {
        selectedIndex = card.defaultIndex
        view = NSStackView()
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        super.init()
        for (index, option) in card.options.enumerated() {
            let button = NSButton(radioButtonWithTitle: option.label, target: self, action: #selector(select(_:)))
            button.tag = index
            button.state = index == card.defaultIndex ? .on : .off
            button.setAccessibilityIdentifier("first-run-option-\(option.id)")
            buttons.append(button)
            view.addArrangedSubview(button)
        }
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
    }

    @objc private func select(_ sender: NSButton) {
        selectedIndex = sender.tag
        for button in buttons {
            button.state = button.tag == sender.tag ? .on : .off
        }
    }
}
