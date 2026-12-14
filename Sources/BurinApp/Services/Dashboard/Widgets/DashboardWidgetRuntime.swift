//
//  DashboardWidgetRuntime.swift
//  burin
//

import Foundation
import BurinCore

struct DashboardWidgetRuntimePolicy: Equatable {
    static let homeDefault = DashboardWidgetRuntimePolicy(maxActiveWidgetInstances: 1)

    let maxActiveWidgetInstances: Int

    init(maxActiveWidgetInstances: Int) {
        self.maxActiveWidgetInstances = max(1, maxActiveWidgetInstances)
    }
}

struct DashboardWidgetRuntimeDiagnostics: Equatable {
    let isHomeVisible: Bool
    let isWidgetPanelVisible: Bool
    let maxActiveWidgetInstances: Int
    let activeWidgetCount: Int
    let webProcessCount: Int?
    let entries: [DashboardWidgetRuntimeEntry]

    static func empty(policy: DashboardWidgetRuntimePolicy = .homeDefault) -> DashboardWidgetRuntimeDiagnostics {
        DashboardWidgetRuntimeDiagnostics(
            isHomeVisible: false,
            isWidgetPanelVisible: false,
            maxActiveWidgetInstances: policy.maxActiveWidgetInstances,
            activeWidgetCount: 0,
            webProcessCount: nil,
            entries: []
        )
    }
}

struct DashboardWidgetRuntimeEntry: Equatable, Identifiable {
    let id: String
    let widgetID: String
    let title: String
    let state: DashboardWidgetLifecycleState
    let isWebViewMounted: Bool
}

@MainActor
final class DashboardWidgetRuntime: ObservableObject {
    static let shared = DashboardWidgetRuntime()

    @Published private(set) var diagnostics: DashboardWidgetRuntimeDiagnostics

    let policy: DashboardWidgetRuntimePolicy

    private var homeVisible = false
    private var widgetPanelVisible = false
    private var activeOrder: [String] = []
    private var entriesByID: [String: DashboardWidgetRuntimeEntry] = [:]
    private var controllersByID: [String: WeakDashboardWidgetController] = [:]

    init(policy: DashboardWidgetRuntimePolicy = .homeDefault) {
        self.policy = policy
        self.diagnostics = .empty(policy: policy)
    }

    func register(_ controller: DashboardWidgetController) {
        controllersByID[controller.instanceID] = WeakDashboardWidgetController(controller)
        record(
            controller: controller,
            state: controller.state,
            isWebViewMounted: controller.isWebViewMounted
        )
    }

    func setHomeVisible(_ visible: Bool) {
        homeVisible = visible
        if !visible {
            widgetPanelVisible = false
            unloadRegisteredControllers()
        }
        publishDiagnostics()
    }

    func setWidgetPanelVisible(_ visible: Bool) {
        widgetPanelVisible = visible
        if !visible {
            snapshotMountedControllers()
        }
        publishDiagnostics()
    }

    func requestActivation(for controller: DashboardWidgetController) -> Bool {
        pruneControllers()
        register(controller)
        guard homeVisible else {
            record(controller: controller, state: .unloaded, isWebViewMounted: false)
            return false
        }

        widgetPanelVisible = true
        if !activeOrder.contains(controller.instanceID) {
            evictActiveControllersForNewActivation(excluding: controller.instanceID)
            activeOrder.append(controller.instanceID)
        }
        record(controller: controller, state: .loading, isWebViewMounted: true)
        return true
    }

    func record(
        controller: DashboardWidgetController,
        state: DashboardWidgetLifecycleState,
        isWebViewMounted: Bool
    ) {
        if isWebViewMounted {
            if !activeOrder.contains(controller.instanceID) {
                activeOrder.append(controller.instanceID)
            }
        } else {
            activeOrder.removeAll { $0 == controller.instanceID }
        }

        entriesByID[controller.instanceID] = DashboardWidgetRuntimeEntry(
            id: controller.instanceID,
            widgetID: controller.manifest.widgetID,
            title: controller.manifest.title,
            state: state,
            isWebViewMounted: isWebViewMounted
        )
        publishDiagnostics()
    }

    func resetForTests() {
        homeVisible = false
        widgetPanelVisible = false
        activeOrder = []
        entriesByID = [:]
        controllersByID = [:]
        publishDiagnostics()
    }

    private func evictActiveControllersForNewActivation(excluding instanceID: String) {
        while activeOrder.filter({ $0 != instanceID }).count >= policy.maxActiveWidgetInstances {
            guard let evictedID = activeOrder.first(where: { $0 != instanceID }) else { return }
            activeOrder.removeAll { $0 == evictedID }
            controllersByID[evictedID]?.value?.snapshotForBudgetPressure()
        }
    }

    private func snapshotMountedControllers() {
        let controllers = activeOrder.compactMap { controllersByID[$0]?.value }
        for controller in controllers {
            controller.snapshotForBackground()
        }
        activeOrder.removeAll()
    }

    private func unloadRegisteredControllers() {
        let controllers = controllersByID.values.compactMap(\.value)
        for controller in controllers {
            controller.unloadForHomeClose()
        }
        activeOrder.removeAll()
    }

    private func pruneControllers() {
        controllersByID = controllersByID.filter { $0.value.value != nil }
        let knownIDs = Set(controllersByID.keys)
        activeOrder.removeAll { !knownIDs.contains($0) }
        entriesByID = entriesByID.filter { knownIDs.contains($0.key) }
    }

    private func publishDiagnostics() {
        pruneControllers()
        let activeCount = activeOrder.count
        diagnostics = DashboardWidgetRuntimeDiagnostics(
            isHomeVisible: homeVisible,
            isWidgetPanelVisible: widgetPanelVisible,
            maxActiveWidgetInstances: policy.maxActiveWidgetInstances,
            activeWidgetCount: activeCount,
            webProcessCount: nil,
            entries: entriesByID.values.sorted { lhs, rhs in
                if lhs.widgetID == rhs.widgetID { return lhs.id < rhs.id }
                return lhs.widgetID < rhs.widgetID
            }
        )
    }
}

private struct WeakDashboardWidgetController {
    weak var value: DashboardWidgetController?

    init(_ value: DashboardWidgetController) {
        self.value = value
    }
}
