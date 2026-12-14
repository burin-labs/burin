// EditorView+ObserverModifiers.swift
// Reusable view modifiers for editor-level observer surfaces.

import SwiftUI
import LSPClient
import BurinCore
import CanvasCore
import os

struct RunConfigurationObserverModifier: ViewModifier {
    @Binding var isEditorPresented: Bool
    let runSelectedConfiguration: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .runSelectedConfiguration)) { _ in
                runSelectedConfiguration()
            }
            .onReceive(NotificationCenter.default.publisher(for: .editRunConfigurations)) { _ in
                isEditorPresented = true
            }
            .sheet(isPresented: $isEditorPresented) {
                RunConfigEditorView(configManager: RunConfigurationManager.shared)
            }
    }
}

/// Listens for `.showEngineVersion` (Debug menu "Show Engine
/// Version…") and presents an NSAlert with the result of running
/// the resolved Harn VM binary with `--version`.
struct ShowEngineVersionObserverModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .showEngineVersion)) { _ in
            guard FeatureFlags.shared.isNotificationVisible(.showEngineVersion) else { return }
            EngineVersionAlert.show()
        }
    }
}

/// Listens for `.openImportPackPicker` (File → Import Pack…) and
/// drives the .harnpack import + run flow via `HarnpackImporter`.
/// Issue #909.
struct ImportPackObserverModifier: ViewModifier {
    let projectRoot: String?

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .openImportPackPicker)) { _ in
            HarnpackImporter.runImport(projectRoot: projectRoot)
        }
    }
}
