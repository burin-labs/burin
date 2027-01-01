import AppKit
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// A chat of the app's own rows and of rows that are awkward on purpose.
@MainActor
final class ListChat: ObservableObject {
    @Published var entries: [ChatEntry] = []
    @Published var zoom = 0
    let tree = ConversationTree()
    @Published private(set) var store = TranscriptStore()
    let expansion = ToolCallExpansionStore()
    private var images: [UUID: LateImage] = [:]
    /// The row that holds a text field, as the planner's questions do.
    var fieldRow: UUID?
    var restlessRow: UUID?
    private static let start = Date(timeIntervalSince1970: 1_000_000)

    init(count: Int) { entries = (0..<count).map(add) }

    /// Another chat in the same pane.
    func show(_ other: ListChat) {
        store = other.store
        images = other.images
        entries = other.entries
    }

    var isLoadingAnImage: Bool { images.values.contains { $0.isLoading && !$0.isLoaded } }

    func image(_ id: UUID) -> LateImage {
        if let image = images[id] { return image }
        let image = LateImage()
        images[id] = image
        return image
    }

    static func toolID(_ index: Int) -> String { "tool-\(index)" }

    /// Every message says its number, so a test can tell which one it sees.
    private func add(_ index: Int) -> ChatEntry {
        let time = Self.start.addingTimeInterval(Double(index))
        var text = "Row \(index).\n\nThe parser returns early. It keeps **one** token per word.\n\n- first point\n- second point"
        var kind = ChatEntryKind.assistantText
        switch index % 10 {
        case 0, 4:
            kind = .userMessage
            text = "Row \(index): why does the parser fail on empty input?"
        case 2:
            text = "Row \(index).\n\n" + AssistantPaneFixture.longReply(tag: "r\(index)x").components(separatedBy: "\n\n").prefix(12).joined(separator: "\n\n")
        case 3:
            let code = (0..<(5 + index % 40)).map { "let value\($0) = parse(\"row \(index)\")" }.joined(separator: "\n")
            text = "Row \(index).\n\n```swift\n\(code)\n```"
        case 5:
            store.apply(.beginToolCall(toolCallId: Self.toolID(index), name: "read", kind: .read, lifecycle: .completed, startedAt: time.addingTimeInterval(0.5)))
            store.apply(.updateToolCall(toolCallId: Self.toolID(index), patch: ToolCallPatch(
                rawInput: .object(["path": .string("Sources/File\(index).swift")]),
                rawOutput: .string((0..<30).map { "line \($0) of file \(index)" }.joined(separator: "\n"))
            )))
        case 7: text = "PLAIN \(index) \(20 + (index * 7_919) % 880)"
        case 8: text = "IMAGE \(index)"
        default: break
        }
        return ChatEntry(
            kind: kind, text: text, origin: kind == .userMessage ? .ideUser : .transcript, stream: .conversation, timestamp: time
        )
    }

    // MARK: A streaming reply

    func beginReply() -> UUID {
        for entry in entries where tree.nodes[entry.id] == nil { tree.append(entry: entry, parentId: nil) }
        var entry = ChatEntry(kind: .assistantText, text: "", stream: .conversation, isStreaming: true)
        entry.timestamp = Self.start.addingTimeInterval(1_000_000)
        tree.append(entry: entry, parentId: nil)
        entries = tree.activePath().map(\.entry)
        return entry.id
    }

    func stream(_ delta: String, to id: UUID) {
        let isFirst = tree.nodes[id]?.entry.text.isEmpty == true
        tree.appendText(delta, to: id)
        if isFirst { entries = tree.activePath().map(\.entry) }
    }

    func finish(_ id: UUID) {
        tree.updateEntry(id: id) { $0.isStreaming = false }
        entries = tree.activePath().map(\.entry)
    }

    // MARK: Rows

    @ViewBuilder
    func view(_ entry: ChatEntry) -> some View {
        Group {
            let words = entry.text.split(separator: " ")
            if entry.id == fieldRow {
                FieldRow()
            } else if entry.id == restlessRow {
                RestlessRow()
            } else if words.first == "PLAIN", let height = Double(words[2]) {
                Text("Row \(words[1]).").frame(maxWidth: .infinity).frame(height: height).background(Color.blue.opacity(0.2))
            } else if words.first == "IMAGE" {
                LateImageRow(image: image(entry.id), label: "Row \(words[1]).")
            } else {
                ChatEntryView(entry: entry)
            }
        }
        .id(zoom)
        .background(RowMarker(id: "entry-\(entry.id.uuidString)"))
    }

    func tools(_ ids: [String], forcesDetail: Bool) -> some View {
        AgentToolCallGroupView(store: store, ids: ids, expansion: expansion, forceSingleCallDetail: forcesDetail)
            .background(RowMarker(id: ids[0]))
    }
}

struct FieldRow: View {
    @State private var text = ""
    @State private var isOpen = false

    var body: some View {
        VStack {
            TextField("Your answer", text: $text).textFieldStyle(.plain).frame(height: 30)
            Button("Details") { isOpen.toggle() }
            if isOpen { Color.orange.frame(height: 100) }
        }
    }
}

/// Answers every question about its height differently.
struct RestlessRow: NSViewRepresentable {
    static var questions = 0

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        Self.questions += 1
        return CGSize(width: 100, height: CGFloat(40 + Self.questions % 50))
    }
}

/// An image whose size is not known until it has loaded, a little after its row
/// is first drawn.
@MainActor
final class LateImage: ObservableObject {
    static var delay = 0.05
    @Published private(set) var isLoaded = false
    private(set) var isLoading = false

    func load() {
        guard !isLoading else { return }
        isLoading = true
        // Not the main queue: some tests hold that one up.
        RunLoop.main.add(Timer(timeInterval: Self.delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.isLoaded = true }
        }, forMode: .common)
    }
}

struct LateImageRow: View {
    @ObservedObject var image: LateImage
    let label: String

    var body: some View {
        VStack {
            Text(label)
            if image.isLoaded { Color.green.frame(height: 260) } else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity)
        .onAppear { image.load() }
    }
}

/// Lets a test find each row's frame.
struct RowMarker: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.id = id }

    final class Marker: NSView {
        var id = ""
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The app's transcript with these rows in it.
struct ListChatView: View {
    @ObservedObject var chat: ListChat

    var body: some View {
        TranscriptView(
            transcript: chat.store, entries: chat.entries, isProcessing: false, pipelineTrace: nil, showsWelcome: false,
            density: .standard, toolCallExpansion: chat.expansion, streamingMessage: chat.tree.streamingMessage(for:),
            welcomeContent: { EmptyView() }, messageContent: { chat.view($0) },
            toolCallGroupContent: { chat.tools($0, forcesDetail: $1) },
            compositionRunContent: { _ in EmptyView() }, supervisionEventContent: { _ in EmptyView() },
            handoffEventContent: { _ in EmptyView() }, subagentSuspensionContent: { _ in EmptyView() },
            channelEmitContent: { _ in EmptyView() }, channelMatchContent: { _ in EmptyView() },
            drainDecisionContent: { _ in EmptyView() }, projectionContent: { _ in EmptyView() },
            compactionContent: { _ in EmptyView() }, reminderContent: { _ in EmptyView() },
            progressContent: { EmptyView() }, activityContent: { _ in EmptyView() }
        )
    }
}
