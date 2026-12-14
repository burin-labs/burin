// CanvasNSView+Events.swift
// burin
//
// Mouse, trackpad, and keyboard event handling for CanvasNSView.
// Implements a state-machine driven by the current tool.
//

import AppKit
import CanvasCore

extension CanvasNSView {

    // MARK: - Mouse events

    override func mouseDown(with event: NSEvent) {
        guard let vm = viewModelRef else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        let canvasPt = viewToCanvas(viewPt)

        if isSpaceDown {
            interactionState = .panning(viewPt)
            return
        }

        switch vm.activeTool {
        case .select:
            handleSelectDown(viewPt: viewPt, canvasPt: canvasPt, event: event, vm: vm)
        case .draw:
            interactionState = .drawing([canvasPt])
        case .comment:
            let attachedIds = commentAttachmentIds(at: viewPt, vm: vm)
            promptForComment(at: canvasPt, attachedElementIds: attachedIds, vm: vm)
        case .text:
            placeTextField(at: canvasPt, vm: vm)
        case .rectangle, .circle, .triangle, .diamond, .cylinder:
            let kind = vm.activeTool.shapeKind ?? .rectangle
            interactionState = .placingShape(kind, canvasPt, canvasPt)
        }

        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let vm = viewModelRef else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        let canvasPt = viewToCanvas(viewPt)

        switch interactionState {
        case .panning(let last):
            let dx = viewPt.x - last.x
            let dy = viewPt.y - last.y
            panOffset = CGPoint(x: panOffset.x + dx, y: panOffset.y + dy)
            interactionState = .panning(viewPt)
        case .drawing(var pts):
            pts.append(canvasPt)
            interactionState = .drawing(pts)
        case .placingShape(let kind, let start, _):
            interactionState = .placingShape(kind, start, canvasPt)
        case .dragging(let ids, let origin, _):
            interactionState = .dragging(ids, origin, canvasPt)
        case .idle:
            break
        }

        needsDisplay = true
        _ = vm // suppress warning
    }

    override func mouseUp(with event: NSEvent) {
        guard let vm = viewModelRef else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        let canvasPt = viewToCanvas(viewPt)

        defer {
            interactionState = .idle
            needsDisplay = true
        }

        switch interactionState {
        case .drawing(let pts) where pts.count >= 5:
            finalizeStroke(pts, vm: vm)
        case .placingShape(let kind, let start, let current):
            let w = abs(current.x - start.x)
            let h = abs(current.y - start.y)
            if w > 10 && h > 10 {
                let frame = CGRect(
                    x: min(start.x, current.x), y: min(start.y, current.y),
                    width: w, height: h
                )
                Task { @MainActor in vm.addShape(kind: kind, frame: frame) }
            }
        case .dragging(let ids, let origin, let current):
            let dx = current.x - origin.x
            let dy = current.y - origin.y
            if abs(dx) > 1 || abs(dy) > 1 {
                vm.beginUndoGroup()
                for sid in ids {
                    vm.move(elementId: sid, dx: dx, dy: dy)
                }
                vm.endUndoGroup()
            }
        default:
            break
        }

        _ = canvasPt // suppress warning
        _ = viewPt
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let vm = viewModelRef else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        menuCanvasPoint = viewToCanvas(viewPt)
        menuCommentId = comment(at: viewPt)?.id
        menuAttachedElementIds = commentAttachmentIds(at: viewPt, vm: vm)

        let menu = NSMenu()
        menu.addItem(canvasMenuItem(title: "Add Comment", action: #selector(addCommentFromMenu)))
        if menuCommentId != nil {
            menu.addItem(canvasMenuItem(title: "Ask Agent Here", action: #selector(askAgentFromMenu)))
            if let comment = menuComment {
                let title = comment.isResolved ? "Reopen Comment" : "Resolve Comment"
                menu.addItem(canvasMenuItem(title: title, action: #selector(toggleCommentResolvedFromMenu)))
            }
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: - Select helpers

    private func handleSelectDown(
        viewPt: CGPoint, canvasPt: CGPoint, event: NSEvent, vm: CanvasViewModel
    ) {
        if let hitComment = comment(at: viewPt) {
            if event.clickCount == 2 {
                onAskAgent(hitComment)
            }
            interactionState = .idle
            return
        }

        if let hitId = element(at: viewPt) {
            if event.modifierFlags.contains(.shift) {
                if vm.selectedIds.contains(hitId) {
                    vm.selectedIds.remove(hitId)
                } else {
                    vm.selectedIds.insert(hitId)
                }
            } else if !vm.selectedIds.contains(hitId) {
                vm.selectedIds = [hitId]
            }
            interactionState = .dragging(vm.selectedIds, canvasPt, canvasPt)
        } else {
            if !event.modifierFlags.contains(.shift) {
                vm.selectedIds.removeAll()
            }
            interactionState = .idle
        }
    }

    // MARK: - Stroke finalization

    private func finalizeStroke(_ pts: [CGPoint], vm: CanvasViewModel) {
        if let recognized = ShapeRecognizer.recognize(pts) {
            switch recognized {
            case .shape(let kind, let rect):
                Task { @MainActor in vm.addShape(kind: kind, frame: rect) }
            case .arrow(let start, let end):
                Task { @MainActor in vm.addArrow(from: start, to: end) }
            }
        }
        // Unrecognized strokes are discarded (no freeform ink in V1)
    }

    private func commentAttachmentIds(at viewPt: CGPoint, vm: CanvasViewModel) -> [String] {
        if !vm.selectedIds.isEmpty {
            return Array(vm.selectedIds)
        }
        return element(at: viewPt).map { [$0] } ?? []
    }

    private func canvasMenuItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func addCommentFromMenu() {
        guard let vm = viewModelRef else { return }
        promptForComment(at: menuCanvasPoint, attachedElementIds: menuAttachedElementIds, vm: vm)
    }

    @objc private func askAgentFromMenu() {
        guard let comment = menuComment else { return }
        onAskAgent(comment)
    }

    @objc private func toggleCommentResolvedFromMenu() {
        guard let comment = menuComment, let vm = viewModelRef else { return }
        vm.setCommentResolved(comment.id, isResolved: !comment.isResolved)
        needsDisplay = true
    }

    private var menuComment: CanvasComment? {
        guard let id = menuCommentId else { return nil }
        return viewModelRef?.document.comments[id]
    }

    private func promptForComment(at canvasPt: CGPoint, attachedElementIds: [String], vm: CanvasViewModel) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Add Comment")
        alert.informativeText = attachedElementIds.isEmpty
            ? "Leave a note at this canvas point."
            : "Leave a note attached to the selected canvas element."
        alert.addButton(withTitle: String(localized: "Add"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 320, height: 28))
        field.placeholderString = String(localized: "Comment or request...")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        let comment = vm.addComment(at: canvasPt, body: field.stringValue, attachedElementIds: attachedElementIds)
        if let comment {
            vm.selectedIds = Set(comment.anchor.elementIds)
        }
        needsDisplay = true
    }

    // MARK: - Pan + Zoom

    override func scrollWheel(with event: NSEvent) {
        panOffset = CGPoint(
            x: panOffset.x + event.scrollingDeltaX,
            y: panOffset.y + event.scrollingDeltaY
        )
        saveViewport()
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        let oldScale = zoomScale
        zoomScale = max(0.1, min(5.0, zoomScale * (1 + event.magnification)))
        // Zoom toward cursor
        let scaleDelta = zoomScale / oldScale
        panOffset = CGPoint(
            x: viewPt.x - scaleDelta * (viewPt.x - panOffset.x),
            y: viewPt.y - scaleDelta * (viewPt.y - panOffset.y)
        )
        saveViewport()
        needsDisplay = true
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        guard let vm = viewModelRef else { return }
        switch event.keyCode {
        case 49: // space
            isSpaceDown = true
        case 51, 117: // delete, forward delete
            Task { @MainActor in vm.deleteSelected() }
            needsDisplay = true
        case 6: // z
            if event.modifierFlags.contains(.command) {
                if event.modifierFlags.contains(.shift) {
                    Task { @MainActor in vm.performRedo() }
                } else {
                    Task { @MainActor in vm.performUndo() }
                }
                needsDisplay = true
            } else {
                super.keyDown(with: event)
            }
        case 53: // escape
            vm.selectedIds.removeAll()
            interactionState = .idle
            needsDisplay = true
        default:
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { isSpaceDown = false }
        super.keyUp(with: event)
    }

    // MARK: - Cursor

    override func resetCursorRects() {
        guard let vm = viewModelRef else { return }
        switch vm.activeTool {
        case .select:
            addCursorRect(bounds, cursor: .arrow)
        case .text:
            addCursorRect(bounds, cursor: .iBeam)
        case .comment:
            addCursorRect(bounds, cursor: .pointingHand)
        default:
            addCursorRect(bounds, cursor: isSpaceDown ? .openHand : .crosshair)
        }
    }

    // MARK: - Viewport persistence

    private func saveViewport() {
        guard let vm = viewModelRef else { return }
        Task { @MainActor in
            vm.updateViewport(x: panOffset.x, y: panOffset.y, zoom: zoomScale)
        }
    }
}
