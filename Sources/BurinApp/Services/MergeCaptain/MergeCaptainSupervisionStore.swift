//
//  MergeCaptainSupervisionStore.swift
//  BurinApp
//
//  ObservableObject backing the Merge Captain Supervision view. The
//  `captain/supervise.harn` pipeline owns dispatch and envelope
//  construction; this store only invokes it and decodes the resulting
//  `MergeCaptainSupervisionEnvelope`.
//

import Foundation
import Combine
import BurinCore

@MainActor
final class MergeCaptainSupervisionStore: ObservableObject {
    @Published private(set) var snapshot: MergeCaptainSupervisionState?
    @Published private(set) var lifecycle: MergeCaptainLifecycle?
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var lastError: String?

    private let projectRoot: () -> String?
    private let invoker: MergeCaptainPipelineInvoker

    init(
        projectRoot: @escaping () -> String?,
        invoker: MergeCaptainPipelineInvoker = DefaultMergeCaptainPipelineInvoker()
    ) {
        self.projectRoot = projectRoot
        self.invoker = invoker
    }

    func refresh() async {
        isLoading = true
        lastError = nil
        defer { isLoading = false }
        let root = projectRoot()
        let result = await invoker.invoke(action: "sweep", projectRoot: root)
        switch result {
        case .success(let data):
            do {
                let envelope = try JSONDecoder().decode(
                    MergeCaptainSupervisionEnvelope.self,
                    from: data
                )
                let state = MergeCaptainSupervisionState(envelope: envelope)
                snapshot = state
                lifecycle = state.lifecycle
            } catch {
                lastError = "Failed to decode merge-captain envelope: \(error.localizedDescription)"
            }
        case .failure(let error):
            lastError = error.message
        }
    }

    func pause() async { await applyLifecycle(action: "pause") }
    func resume() async { await applyLifecycle(action: "resume") }
    func disable() async { await applyLifecycle(action: "stop") }

    private func applyLifecycle(action: String) async {
        let root = projectRoot()
        let result = await invoker.invoke(action: action, projectRoot: root)
        switch result {
        case .success(let data):
            do {
                let envelope = try JSONDecoder().decode(
                    MergeCaptainLifecycleActionEnvelope.self,
                    from: data
                )
                let returnedAction = envelope.action.rawValue
                guard returnedAction == action else {
                    lastError = "Merge-captain returned \(returnedAction) for requested \(action)"
                    return
                }
                let updated = MergeCaptainLifecycle(envelope: envelope.lifecycle)
                lifecycle = updated
                if var existing = snapshot {
                    existing = MergeCaptainSupervisionState(
                        sweep: existing.sweep,
                        lifecycle: updated,
                        generatedAt: existing.generatedAt
                    )
                    snapshot = existing
                }
            } catch {
                lastError = "Failed to decode lifecycle payload: \(error.localizedDescription)"
                return
            }
        case .failure(let error):
            lastError = error.message
        }
    }
}

private extension MergeCaptainSupervisionState {
    init(envelope: MergeCaptainSupervisionEnvelope) {
        self.init(
            sweep: envelope.sweep,
            lifecycle: MergeCaptainLifecycle(envelope: envelope.lifecycle),
            generatedAt: Date()
        )
    }
}

// MARK: - Pipeline invoker

protocol MergeCaptainPipelineInvoker: Sendable {
    func invoke(action: String, projectRoot: String?) async -> Result<Data, HarnPipelineInvocationError>
}

struct DefaultMergeCaptainPipelineInvoker: MergeCaptainPipelineInvoker {
    func invoke(action: String, projectRoot: String?) async -> Result<Data, HarnPipelineInvocationError> {
        await HarnPipelineInvocation.runJSONData(
            pipeline: "captain/supervise",
            projectRoot: projectRoot,
            input: [
                "action": .string(action),
                "output_format": .string("json")
            ]
        )
    }
}
