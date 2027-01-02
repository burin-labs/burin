//
//  HandoffLaunchStore.swift
//  BurinApp
//

import Foundation

@MainActor
final class HandoffLaunchStore {
    static let shared = HandoffLaunchStore()

    private var pendingByPrimaryPath: [String: [HandoffEnvelope]] = [:]

    private init() {}

    @discardableResult
    func launch(_ envelope: HandoffEnvelope) -> Bool {
        let targetPath = envelope.targetPrimaryPath
        guard envelope.kind == HandoffEnvelope.defaultKind else {
            NotificationManager.shared.addNotification(
                .error("Unsupported handoff envelope", detail: envelope.kind)
            )
            return false
        }
        guard directoryExists(targetPath) else {
            NotificationManager.shared.addNotification(
                .error("Choose a valid folder before opening a handoff window")
            )
            return false
        }

        pendingByPrimaryPath[targetPath, default: []].append(envelope)
        SystemIntegrationActionDispatcher.dispatch(.openProject(path: targetPath), activateApp: false)
        return true
    }

    func consume(for workspace: Workspace) -> HandoffEnvelope? {
        consume(forPrimaryPath: workspace.primary.path)
    }

    func consume(forPrimaryPath rawPath: String) -> HandoffEnvelope? {
        let path = (rawPath as NSString).standardizingPath
        guard var pending = pendingByPrimaryPath[path],
              !pending.isEmpty else {
            return nil
        }
        let envelope = pending.removeFirst()
        if pending.isEmpty {
            pendingByPrimaryPath.removeValue(forKey: path)
        } else {
            pendingByPrimaryPath[path] = pending
        }
        return envelope
    }

    func pendingEnvelopeCount(forPrimaryPath rawPath: String) -> Int {
        let path = (rawPath as NSString).standardizingPath
        return pendingByPrimaryPath[path]?.count ?? 0
    }

    func resetForTesting() {
        pendingByPrimaryPath.removeAll()
    }

    private func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
