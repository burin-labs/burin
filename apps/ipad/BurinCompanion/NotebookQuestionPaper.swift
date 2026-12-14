import BurinCompanionKit
import PencilKit
import SwiftUI

struct NotebookQuestionPaper: View {
    @Environment(CompanionSession.self) private var session
    @Environment(SketchLibrary.self) private var library
    let documentID: UUID
    let region: NotebookRegion
    let question: Question
    var onDrawingActivity: (Bool) -> Void = { _ in }
    @State private var drawing = PKDrawing()
    @State private var controller = CanvasController()
    @State private var selected = Set<Int>()
    @State private var ambiguous = false
    @State private var sent = false
    @State private var loaded = false
    @State private var isDrawing = false
    private struct QuietInput: Equatable {
        var drawing: PKDrawing
        var isDrawing: Bool
        var connected: Bool
    }
    private var pending: Bool { session.question?.id == question.id && session.question?.target == question.target }
    private var boxes: [Rect] {
        question.options.indices.map { Rect(x: 24, y: Double(24 + $0 * 70), width: 44, height: 44) }
    }
    private var height: Double { Double(max(1, question.options.count) * 70 + 24) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Agent question", systemImage: "questionmark.bubble").font(Theme.captionFont.weight(.semibold))
            Text(question.text).font(.headline).textSelection(.enabled)
            if !question.options.isEmpty {
                PinnedPaperSurface(size: .init(width: 800, height: height), isDrawing: isDrawing) {
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(question.options.enumerated()), id: \.offset) { index, text in
                            HStack(spacing: 20) {
                                RoundedRectangle(cornerRadius: 6).stroke(selected.contains(index) ? .blue : .gray, lineWidth: 2)
                                    .frame(width: 44, height: 44)
                                Text(text).font(.system(size: 20, design: .rounded)).frame(width: 650, alignment: .leading)
                            }
                            .offset(x: 24, y: Double(24 + index * 70))
                        }
                        PencilCanvas(drawing: $drawing, tool: PKInkingTool(.pen, color: .systemBlue, width: 4), controller: controller,
                                     transparent: true, allowsDrawing: (pending && !sent) || isDrawing, scrolls: false, onDrawingActivity: { isDrawing = $0; onDrawingActivity($0) }, onSizeChange: { _ in })
                    }
                }
                .accessibilityLabel("Tick inside a choice box; X excludes it")
                HStack {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { index, text in
                        Button(text) {
                            if question.multiple {
                                if selected.contains(index) { selected.remove(index) } else { selected.insert(index) }
                            } else { send([index]) }
                        }.buttonStyle(.bordered).disabled(!pending || sent)
                            .accessibilityAddTraits(selected.contains(index) ? .isSelected : [])
                    }
                }
                if question.multiple {
                    Button("Answer with selected choices") { send(selected.sorted()) }.disabled(selected.isEmpty || !pending || sent)
                }
            }
            Text(ambiguous ? "The marks are ambiguous. Erase them or tap a choice." : (sent ? "Answer requested; waiting for the Mac" : (pending ? "Tick one clear box, or tap its choice" : "This question is no longer pending")))
                .font(Theme.captionFont).foregroundStyle(ambiguous ? .orange : .secondary).lineLimit(1)
        }
        .padding(16).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .onAppear {
            do { drawing = try library.drawing(for: region); loaded = true } catch { ambiguous = true }
        }
        .onDisappear {
            if loaded { library.updateRegion(documentID: documentID, regionID: region.id, drawing: controller.canvas?.drawing ?? drawing, note: question.text) }
            onDrawingActivity(false)
            loaded = false
            drawing = PKDrawing()
        }
        .onChange(of: drawing) {
            if loaded { library.updateRegion(documentID: documentID, regionID: region.id, drawing: drawing, note: question.text) }
        }
        .onChange(of: session.isConnected) { if session.isConnected, pending { sent = false } }
        .task(id: QuietInput(drawing: drawing, isDrawing: isDrawing, connected: session.isConnected)) {
            guard loaded, pending, !sent, !isDrawing else { return }
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            let marks = QuestionInk.selection(strokes: SketchRenderer.inkStrokes(drawing), boxes: boxes, multiple: question.multiple)
            selected = marks.selected
            ambiguous = marks.ambiguous
            guard !ambiguous, !selected.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard !Task.isCancelled, pending else { return }
            send(selected.sorted())
        }
    }

    private func send(_ indices: [Int]) {
        guard pending, !sent else { return }
        sent = session.answerChoices(indices, question: question)
    }
}
