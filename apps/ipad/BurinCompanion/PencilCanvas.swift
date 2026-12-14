import PencilKit
import SwiftUI

/// The drawing tools the companion offers. A small fixed set keeps the
/// header compact and the agent's input legible.
enum InkTool: String, CaseIterable, Identifiable {
    case pen, marker, eraser, lasso
    var id: String { rawValue }
    static let defaultPenWidth = 6.0
    static let defaultMarkerWidth = 18.0

    var symbol: String {
        switch self {
        case .pen: "pencil.tip"
        case .marker: "highlighter"
        case .eraser: "eraser"
        case .lasso: "lasso"
        }
    }

    var label: String {
        switch self {
        case .pen: L10n.Ink.pen
        case .marker: L10n.Ink.marker
        case .eraser: L10n.Ink.eraser
        case .lasso: L10n.Ink.lasso
        }
    }

    func pkTool(color: UIColor, width: CGFloat? = nil) -> PKTool {
        switch self {
        case .pen: PKInkingTool(.pen, color: color, width: width ?? Self.defaultPenWidth)
        case .marker: PKInkingTool(.marker, color: color.withAlphaComponent(0.35), width: width ?? Self.defaultMarkerWidth)
        case .eraser: PKEraserTool(.vector)
        case .lasso: PKLassoTool()
        }
    }
}

/// Owns the live `PKCanvasView` for one page so the header can drive undo,
/// redo, and the active tool without PencilKit's floating palette.
@MainActor
final class CanvasController {
    // Keep one canvas, including its undo history, when a page changes size.
    var canvas: PKCanvasView?

    func undo() { canvas?.undoManager?.undo() }
    func redo() { canvas?.undoManager?.redo() }
}

/// One drawing page backed by `PKCanvasView`. Pencil draws; a finger scrolls
/// and pans, so a resting palm never leaves marks.
struct PencilCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var tool: PKTool
    var controller: CanvasController
    /// Draws over whatever is beneath, such as a prototype being corrected.
    var transparent = false
    var allowsDrawing = true
    var scrolls = true
    var drawingLabel = String(localized: "Drawing")
    var drawingIdentifier: String?
    var onDrawingActivity: (Bool) -> Void = { _ in }
    var onSizeChange: (CGSize) -> Void

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = controller.canvas ?? PKCanvasView()
        controller.canvas = canvas
        canvas.delegate = context.coordinator
        context.coordinator.update(self, canvas: canvas)
        #if targetEnvironment(simulator)
        canvas.drawingPolicy = .anyInput
        #else
        canvas.drawingPolicy = .pencilOnly
        #endif
        canvas.backgroundColor = transparent ? .clear : .white
        canvas.isOpaque = !transparent
        canvas.overrideUserInterfaceStyle = .light
        canvas.tool = tool
        canvas.isScrollEnabled = scrolls
        canvas.isUserInteractionEnabled = allowsDrawing
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        context.coordinator.update(self, canvas: canvas)
        canvas.tool = tool
        canvas.isUserInteractionEnabled = allowsDrawing
        DispatchQueue.main.async { onSizeChange(canvas.bounds.size) }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(drawing: $drawing, onDrawingActivity: onDrawingActivity)
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        private var drawing: Binding<PKDrawing>
        private var onDrawingActivity: (Bool) -> Void
        private var applyingDrawing = false

        init(drawing: Binding<PKDrawing>, onDrawingActivity: @escaping (Bool) -> Void) {
            self.drawing = drawing
            self.onDrawingActivity = onDrawingActivity
        }

        func update(_ parent: PencilCanvas, canvas: PKCanvasView) {
            drawing = parent.$drawing
            onDrawingActivity = parent.onDrawingActivity
            canvas.accessibilityLabel = parent.drawingLabel
            canvas.accessibilityIdentifier = parent.drawingIdentifier
            // PencilKit synchronously reports normalized strokes from this
            // assignment. That is a renderer echo, not new authored ink, and
            // must not write SwiftUI state during UIViewRepresentable update.
            if canvas.drawing != parent.drawing {
                applyingDrawing = true
                defer { applyingDrawing = false }
                canvas.drawing = parent.drawing
            }
            canvas.accessibilityValue = String(localized: "\(canvas.drawing.strokes.count) strokes")
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !applyingDrawing else { return }
            canvasView.accessibilityValue = String(localized: "\(canvasView.drawing.strokes.count) strokes")
            if drawing.wrappedValue != canvasView.drawing {
                drawing.wrappedValue = canvasView.drawing
            }
        }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) { onDrawingActivity(true) }
        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) { onDrawingActivity(false) }
    }
}

/// Keep the authored coordinate transform fixed until PencilKit releases the
/// tool, even if a reply or a window resize changes the surrounding layout.
struct PinnedPaperSurface<Content: View>: View {
    let size: CGSize
    let isDrawing: Bool
    @ViewBuilder let content: () -> Content
    @State private var latestWidth: CGFloat = 0
    @State private var heldWidth: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            content()
                .frame(width: size.width, height: size.height)
                .scaleEffect((heldWidth ?? geometry.size.width) / size.width, anchor: .topLeading)
                .onAppear { latestWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { latestWidth = geometry.size.width }
        }
        .aspectRatio(size.width / size.height, contentMode: .fit)
        .onChange(of: isDrawing) { heldWidth = isDrawing ? latestWidth : nil }
    }
}
