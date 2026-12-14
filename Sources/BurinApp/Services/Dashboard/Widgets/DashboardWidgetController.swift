//
//  DashboardWidgetController.swift
//  burin
//

import Foundation
import BurinCore

@MainActor
final class DashboardWidgetController: ObservableObject {
    @Published private(set) var state: DashboardWidgetLifecycleState = .unloaded
    @Published private(set) var isWebViewMounted = false
    @Published private(set) var blockedEvents: [DashboardWidgetBridgeBlocked] = []
    @Published private(set) var lastBridgeError: DashboardWidgetBridgeError?
    @Published private(set) var lastBridgeResponse: DashboardWidgetBridgeResponse?

    let instanceID: String
    let manifest: DashboardWidgetManifest
    let bundleRoot: URL?
    let session: DashboardWidgetSession

    private let runtime: DashboardWidgetRuntime
    private var hasLoadedWebContent = false

    init(
        manifest: DashboardWidgetManifest,
        bundleRoot: URL?,
        bridge: DashboardWidgetHostBridge,
        runtime: DashboardWidgetRuntime? = nil,
        instanceID: String = UUID().uuidString
    ) {
        self.instanceID = instanceID
        self.manifest = manifest
        self.bundleRoot = bundleRoot
        self.runtime = runtime ?? DashboardWidgetRuntime.shared
        self.session = DashboardWidgetSession(manifest: manifest, bridge: bridge)
        self.runtime.register(self)
    }

    func requestActivation() {
        lastBridgeError = nil
        lastBridgeResponse = nil
        guard runtime.requestActivation(for: self) else {
            isWebViewMounted = false
            transition(to: .unloaded, mounted: false)
            return
        }
        isWebViewMounted = true
        transition(to: .loading, mounted: true)
    }

    func markLoading() {
        guard isWebViewMounted else { return }
        transition(to: .loading, mounted: true)
    }

    func markActive() {
        guard isWebViewMounted else { return }
        hasLoadedWebContent = true
        transition(to: .active, mounted: true)
    }

    func markSuspended() {
        isWebViewMounted = false
        transition(to: .suspended, mounted: false)
    }

    func markFailed(_ error: DashboardWidgetBridgeError? = nil) {
        if let error { lastBridgeError = error }
        isWebViewMounted = false
        transition(to: .failed, mounted: false)
    }

    func retry() {
        hasLoadedWebContent = false
        requestActivation()
    }

    func snapshotForBackground() {
        guard isWebViewMounted || state == .active || state == .loading else { return }
        isWebViewMounted = false
        let nextState: DashboardWidgetLifecycleState = hasLoadedWebContent ? .snapshot : .unloaded
        transition(to: nextState, mounted: false)
    }

    func snapshotForBudgetPressure() {
        isWebViewMounted = false
        transition(to: .suspended, mounted: false)
    }

    func unloadForHomeClose() {
        isWebViewMounted = false
        hasLoadedWebContent = false
        transition(to: .unloaded, mounted: false)
    }

    func recordBlocked(_ event: DashboardWidgetBridgeBlocked) {
        blockedEvents.append(event)
        Task { await session.recordBlocked(event) }
    }

    func dispatchEnvelope(_ data: Data) async -> DashboardWidgetBridgeResponse? {
        let decoded = await session.decode(envelope: data)
        switch decoded {
        case .blocked(let blocked):
            await MainActor.run { self.recordBlocked(blocked) }
            return nil
        case .ok(let request):
            let response = await session.dispatch(request)
            await MainActor.run {
                self.lastBridgeResponse = response
                if let error = response.error {
                    self.lastBridgeError = error
                }
            }
            return response
        }
    }

    private func transition(to newState: DashboardWidgetLifecycleState, mounted: Bool) {
        state = newState
        runtime.record(controller: self, state: newState, isWebViewMounted: mounted)
        Task { await session.transition(to: newState) }
    }
}
