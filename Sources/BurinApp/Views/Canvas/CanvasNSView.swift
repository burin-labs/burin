// CanvasNSView.swift
// burin
//
// NSView-based infinite canvas with pan/zoom, freehand drawing,
// shape recognition, and shape/arrow rendering.
//

import AppKit
import SwiftUI
import CanvasCore

// MARK: - NSViewRepresentable wrapper

struct CanvasNSViewWrapper: NSViewRepresentable {
    @ObservedObject var viewModel: CanvasViewModel
    var onAskAgent: (CanvasComment) -> Void = { _ in }

    func makeCoordinator() -> CanvasCoordinator {
        CanvasCoordinator(viewModel: viewModel)
    }

    func makeNSView(context: Context) -> CanvasNSView {
        let view = CanvasNSView(viewModel: viewModel, coordinator: context.coordinator)
        view.onAskAgent = onAskAgent
        return view
    }

    func updateNSView(_ nsView: CanvasNSView, context: Context) {
        nsView.onAskAgent = onAskAgent
        nsView.needsDisplay = true
    }
}

// MARK: - Coordinator

final class CanvasCoordinator: NSObject {
    let viewModel: CanvasViewModel

    init(viewModel: CanvasViewModel) {
        self.viewModel = viewModel
    }
}

// MARK: - Canvas interaction state

enum CanvasInteractionState {
    case idle
    case drawing([CGPoint])                // freehand stroke in progress
    case placingShape(ShapeKind, CGPoint, CGPoint) // start, current
    case dragging(Set<String>, CGPoint, CGPoint) // dragging selection
    case panning(CGPoint)                  // space+drag or middle-button
}

// MARK: - Core NSView

final class CanvasNSView: NSView {

    // Model
    weak var viewModelRef: CanvasViewModel?
    weak var coordinator: CanvasCoordinator?
    var onAskAgent: (CanvasComment) -> Void = { _ in }

    // Canvas transform
    var panOffset: CGPoint = .zero
    var zoomScale: CGFloat = 1.0

    // Interaction
    var interactionState: CanvasInteractionState = .idle
    var isSpaceDown = false
    var activeTextField: NSTextField?
    var menuCanvasPoint: CGPoint = .zero
    var menuCommentId: String?
    var menuAttachedElementIds: [String] = []

    // Appearance
    var isDarkMode: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    init(viewModel: CanvasViewModel, coordinator: CanvasCoordinator) {
        self.viewModelRef = viewModel
        self.coordinator = coordinator
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // Restore viewport from document
        if let doc = viewModel as CanvasViewModel? {
            panOffset = CGPoint(x: doc.document.viewportX, y: doc.document.viewportY)
            zoomScale = doc.document.viewportZoom > 0 ? CGFloat(doc.document.viewportZoom) : 1.0
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    // MARK: - Coordinate conversion

    func canvasToView(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: pt.x * zoomScale + panOffset.x,
            y: pt.y * zoomScale + panOffset.y
        )
    }

    func viewToCanvas(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: (pt.x - panOffset.x) / zoomScale,
            y: (pt.y - panOffset.y) / zoomScale
        )
    }

    func canvasRect(for el: CanvasElement) -> CGRect {
        let origin = canvasToView(CGPoint(x: el.x.value, y: el.y.value))
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: el.width.value * zoomScale,
            height: el.height.value * zoomScale
        )
    }

    // MARK: - Hit testing

    func element(at viewPt: CGPoint) -> String? {
        guard let vm = viewModelRef else { return nil }
        let sorted = vm.document.visibleElements.sorted { $0.zIndex.value > $1.zIndex.value }
        for el in sorted {
            let r = canvasRect(for: el)
            if el.kind.value == "arrow" {
                // Hit test arrow as a thick line
                let start = canvasToView(CGPoint(x: el.x.value, y: el.y.value))
                let end = canvasToView(CGPoint(x: el.width.value, y: el.height.value))
                if lineHitTest(point: viewPt, from: start, to: end, threshold: 8) {
                    return el.id.stringKey
                }
            } else if r.insetBy(dx: -4, dy: -4).contains(viewPt) {
                return el.id.stringKey
            }
        }
        return nil
    }

    func comment(at viewPt: CGPoint) -> CanvasComment? {
        guard let vm = viewModelRef else { return nil }
        let canvasPt = viewToCanvas(viewPt)
        let radius = max(10 / zoomScale, 6)
        return vm.document.visibleComments.reversed().first { comment in
            let dx = CGFloat(comment.anchor.x) - canvasPt.x
            let dy = CGFloat(comment.anchor.y) - canvasPt.y
            return dx * dx + dy * dy <= radius * radius
        }
    }

    private func lineHitTest(
        point: CGPoint, from: CGPoint, to: CGPoint, threshold: CGFloat
    ) -> Bool {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0 else { return false }
        let t = max(0, min(1, ((point.x - from.x) * dx + (point.y - from.y) * dy) / lenSq))
        let nearX = from.x + t * dx
        let nearY = from.y + t * dy
        let distSq = (point.x - nearX) * (point.x - nearX) + (point.y - nearY) * (point.y - nearY)
        return distSq < threshold * threshold
    }
}
