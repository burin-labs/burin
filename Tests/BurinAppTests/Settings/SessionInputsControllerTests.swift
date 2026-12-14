import AppKit
import BurinCore
import BurinHostCoreBindings
import XCTest
@testable import BurinApp

@MainActor
final class SessionInputsControllerTests: XCTestCase {
    func testClosingTheOwningWindowClearsInputsAndStopsItsRun() async throws {
        let controller = SessionInputsController()
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        let otherWindow = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        otherWindow.isReleasedWhenClosed = false
        controller.bind(to: window)
        let oldStorage = controller.storage
        let spec = try oldStorage.draft(name: "SERVICE_KEY", kind: .secret, retention: .session, websites: [], nowMs: SessionInputsController.now)
        _ = try oldStorage.put(spec: spec, value: "window-input-canary", replace: false, nowMs: SessionInputsController.now)
        otherWindow.close()
        await Task.yield()
        XCTAssertEqual(controller.storage.list(nowMs: SessionInputsController.now).count, 1)
        let closed = expectation(description: "Owning window close reached the input controller")
        controller.onWindowClose = { closed.fulfill() }
        window.close()
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertTrue(controller.storage.list(nowMs: SessionInputsController.now).isEmpty)
        XCTAssertThrowsError(try oldStorage.put(spec: spec, value: "late-input-canary", replace: true, nowMs: SessionInputsController.now))
    }

    func testAQueuedAddCannotMoveIntoAnotherConversation() async throws {
        let controller = SessionInputsController()
        let original = controller.storage
        let spec = try original.draft(name: "SERVICE_KEY", kind: .secret, retention: .session, websites: [], nowMs: SessionInputsController.now)
        controller.reset()
        do {
            try await controller.add(to: original, spec: spec, value: "old-conversation-canary", replace: false)
            XCTFail("An add for the old conversation must be cancelled")
        } catch is CancellationError {
            XCTAssertTrue(controller.entries.isEmpty)
        }
        XCTAssertTrue(controller.storage.list(nowMs: SessionInputsController.now).isEmpty)
    }

    func testAQueuedRemovalCannotDeleteTheNewConversationsInput() async throws {
        let controller = SessionInputsController()
        let original = controller.storage
        controller.reset()
        let current = controller.storage
        let spec = try current.draft(name: "SERVICE_KEY", kind: .secret, retention: .session, websites: [], nowMs: SessionInputsController.now)
        _ = try current.put(spec: spec, value: "new-conversation-canary", replace: false, nowMs: SessionInputsController.now)
        await controller.remove("SERVICE_KEY", from: original)
        XCTAssertEqual(current.list(nowMs: SessionInputsController.now).map(\.spec.name), ["SERVICE_KEY"])
        await controller.remove("SERVICE_KEY", from: current)
        XCTAssertTrue(current.list(nowMs: SessionInputsController.now).isEmpty)
    }

    func testResetLetsTheNewConversationSaveWhileTheOldTransferFinishes() async throws {
        let controller = SessionInputsController()
        let original = controller.storage
        let oldTransfer = InputTransferGate()
        let newTransfer = InputTransferGate()
        defer { oldTransfer.resume(); newTransfer.resume() }
        let oldStarted = expectation(description: "Old conversation reached private delivery")
        let newStarted = XCTestExpectation(description: "New conversation reached private delivery")
        controller.synchronize = { storage in
            if storage === original { await oldTransfer.wait(oldStarted) } else { await newTransfer.wait(newStarted) }
        }
        let first = Task {
            let spec = try original.draft(name: "OLD_KEY", kind: .secret, retention: .session, websites: [], nowMs: SessionInputsController.now)
            try await controller.add(to: original, spec: spec, value: "old-transfer-canary", replace: false)
        }
        await fulfillment(of: [oldStarted], timeout: 2)
        controller.reset()
        XCTAssertFalse(controller.isSaving, "An old transfer must not block entry in a new conversation")
        guard !controller.isSaving else {
            oldTransfer.resume()
            _ = try? await first.value
            return
        }
        let current = controller.storage
        let second = Task {
            let spec = try current.draft(name: "NEW_KEY", kind: .secret, retention: .session, websites: [], nowMs: SessionInputsController.now)
            try await controller.add(to: current, spec: spec, value: "new-transfer-canary", replace: false)
        }
        await fulfillment(of: [newStarted], timeout: 2)
        oldTransfer.resume()
        do {
            try await first.value
            XCTFail("The old conversation's add must report cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(controller.isSaving, "Finishing an old transfer must not clear the new save's progress")
        newTransfer.resume()
        try await second.value
        XCTAssertFalse(controller.isSaving)
        XCTAssertEqual(controller.entries.map(\.spec.name), ["NEW_KEY"])
    }
}

@MainActor
private final class InputTransferGate {
    private var continuation: CheckedContinuation<Void, Never>?

    func wait(_ reached: XCTestExpectation) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            reached.fulfill()
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
