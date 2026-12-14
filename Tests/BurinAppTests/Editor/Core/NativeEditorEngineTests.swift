import XCTest
@testable import BurinApp

@MainActor
final class NativeEditorEngineTests: XCTestCase {

    func testRuntimeSnapshotIdentifierIsNativeCore() {
        XCTAssertEqual(NativeEditorRuntime.snapshotIdentifier, "native-core")
    }

    func testNativeDocumentViewLayoutsTextBesideGutter() {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        scrollView.contentView = NSClipView(frame: scrollView.bounds)

        let textView = NativeEditorTextView(frame: .zero)
        textView.string = "line 1\nline 2\nline 3"
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.textContainer?.lineFragmentPadding = 0

        let gutterView = GutterView(textView: textView, scrollView: scrollView)
        let documentView = NativeEditorDocumentView(
            scrollView: scrollView,
            textView: textView,
            gutterView: gutterView
        )
        scrollView.documentView = documentView

        documentView.syncLayoutToViewport()

        XCTAssertEqual(gutterView.frame.minX, 0)
        XCTAssertEqual(textView.frame.minX, gutterView.frame.width)
        XCTAssertEqual(documentView.frame.width, gutterView.frame.width + textView.frame.width)
        XCTAssertGreaterThanOrEqual(documentView.frame.height, scrollView.contentView.bounds.height)
    }

    func testAutomationSnapshotWritesToConfiguredStatePath() throws {
        let statePath = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinAutomation-\(UUID().uuidString).json")
        setenv(EditorAutomationSettings.statePathKey, statePath, 1)
        defer {
            unsetenv(EditorAutomationSettings.statePathKey)
            try? FileManager.default.removeItem(atPath: statePath)
        }

        let snapshot = EditorAutomationSnapshot(
            engine: NativeEditorRuntime.snapshotIdentifier,
            fileTreeVisible: true,
            tabBarVisible: true,
            worktreePickerVisible: true,
            editorVisible: true,
            llmPanelVisible: false,
            terminalVisible: true,
            rootPath: "/tmp/project",
            selectedFilePath: "/tmp/project/README.md",
            openTabCount: 2,
            mainActorHeartbeat: 1,
            accessibilityProbeSequence: 0,
            accessibilityProbeLatencyMs: nil,
            accessibilityWindowReachable: false,
            streamingReceivedChunkCount: 0,
            streamingFlushCount: 0,
            streamingMaxBufferedChunkCount: 0,
            syntheticStreamingBurst: false,
            promptConfigured: false,
            mockFixtureConfigured: false,
            promptSubmitted: false,
            cancelRequested: false,
            userTurnPersisted: false,
            harnTurnStarted: false,
            assistantReplyObserved: false,
            visibleAssistantReplyObserved: false,
            turnOutcomeNoticeVisible: false,
            isProcessing: false,
            replyMarker: nil,
            automationFilePath: nil,
            automationTurns: []
        )

        EditorAutomationSettings.writeSnapshot(snapshot)

        let data = try Data(contentsOf: URL(fileURLWithPath: statePath))
        let decoded = try JSONDecoder().decode(EditorAutomationSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
    }

}
