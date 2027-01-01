import Foundation
import AppKit
import BurinCore
import BurinHostCoreBindings
import Combine

@MainActor
final class SessionInputsController: ObservableObject {
    private(set) var storage = HostSessionInputs(mayOpenSavedCredentials: !SystemCredentialAccessPolicy.isDisabled())
    @Published private(set) var entries: [InputDescription] = []
    @Published private(set) var isSaving = false
    @Published var notice: String?
    @Published var requestedName: String?
    var synchronize: ((HostSessionInputs) async throws -> Void)?
    var onWindowClose: (() -> Void)?
    var onReset: ((HostSessionInputs) -> Void)?
    private var generation = UUID()
    private var windowID: ObjectIdentifier?
    private var windowCloseSubscription: AnyCancellable?
    private var refreshSubscription: AnyCancellable?

    deinit { storage.close() }

    static var now: UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1_000)) }

    func refresh() {
        let current = storage.list(nowMs: Self.now)
        if entries != current { entries = current }
    }

    func bind(to window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard windowID != id else { return }
        if windowID != nil { reset() }
        windowID = id
        refreshSubscription = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sinkOnMainActor { [weak self] _ in self?.refresh() }
        windowCloseSubscription = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .compactMap { @Sendable notification in
                (notification.object as? NSWindow).map(ObjectIdentifier.init)
            }
            .sinkOnMainActor { [weak self] closingID in
                guard let self, self.windowID == closingID else { return }
                self.windowID = nil
                self.refreshSubscription = nil
                self.reset()
                self.onWindowClose?()
            }
    }

    func add(to expectedStorage: HostSessionInputs, spec: InputSpec, value: String, replace: Bool) async throws {
        guard !isSaving, storage === expectedStorage else { throw CancellationError() }
        let generation = generation
        isSaving = true
        defer { if generation == self.generation { isSaving = false } }
        let storage = storage
        let now = Self.now
        _ = try await Task.detached {
            try storage.put(spec: spec, value: value, replace: replace, nowMs: now)
        }.value
        guard generation == self.generation else { throw CancellationError() }
        await publishChange()
        guard generation == self.generation else { throw CancellationError() }
    }

    func remove(_ name: String, from expectedStorage: HostSessionInputs) async {
        guard storage === expectedStorage else { return }
        _ = storage.remove(name: name)
        await publishChange()
    }

    func useSaved(_ name: String, in expectedStorage: HostSessionInputs) async throws {
        guard !isSaving, storage === expectedStorage else { throw CancellationError() }
        let generation = generation
        isSaving = true
        defer { if generation == self.generation { isSaving = false } }
        let storage = storage
        let now = Self.now
        _ = try await Task.detached { try storage.useSaved(name: name, replace: false, nowMs: now) }.value
        guard generation == self.generation else { throw CancellationError() }
        await publishChange()
        guard generation == self.generation else { throw CancellationError() }
    }

    func reset() {
        generation = UUID()
        isSaving = false
        storage.close()
        onReset?(storage)
        storage = HostSessionInputs(mayOpenSavedCredentials: !SystemCredentialAccessPolicy.isDisabled())
        notice = nil
        requestedName = nil
        refresh()
    }

    private func publishChange() async {
        let generation = generation
        let storage = storage
        refresh()
        do {
            try await synchronize?(storage)
            if generation == self.generation { notice = nil }
        } catch {
            if generation == self.generation { notice = L10n.SessionInputs.pendingSync }
        }
    }
}
