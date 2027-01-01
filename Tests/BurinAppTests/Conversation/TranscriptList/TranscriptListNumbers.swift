import AppKit
import XCTest
@testable import BurinApp

/// Scratch branch only: numbers for the review.
@MainActor
final class TranscriptListNumbers: XCTestCase {
    private func say(_ text: String) { FileHandle.standardError.write(Data("NUMBER \(text)\n".utf8)) }

    private func megabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Double(info.phys_footprint) / 1_048_576
    }

    func testAHundredReplies() {
        let pane = ListPane(ListChat(count: 10))
        let start = megabytes()
        for number in 1...100 {
            autoreleasepool {
                let reply = pane.chat.beginReply()
                for chunk in AssistantPaneFixture.chunks(of: String(AssistantPaneFixture.longReply().prefix(3_000)), count: 10) {
                    pane.chat.stream(chunk, to: reply)
                    pane.step()
                }
                pane.chat.finish(reply)
                pane.step()
            }
            if number % 25 == 0 { say(String(format: "after %d replies: %d hosts, %+.0f MB", number, pane.scrollView.hostCount, megabytes() - start)) }
        }
        pane.close()
    }

    func testVoiceOverAsksAbout500LongMessages() {
        AccessibilityProbe.enable()
        let chat = ListChat(count: 500)
        for index in chat.entries.indices where chat.entries[index].kind == .assistantText { chat.entries[index].text = "Row \(index).\n\n" + AssistantPaneFixture.longReply() }
        let pane = ListPane(chat)
        func milliseconds(_ action: () -> Void) -> Double {
            let start = CACurrentMediaTime()
            action()
            return (CACurrentMediaTime() - start) * 1000
        }
        var children: [Any] = []
        for turn in 1...4 { say(String(format: "VoiceOver asks, time %d: %.2f ms", turn, milliseconds { children = pane.scrollView.documentView?.accessibilityChildren() ?? [] })) }
        say(String(format: "all %d labels: %.2f ms", children.count, milliseconds { for child in children { _ = (child as? NSAccessibilityElement)?.accessibilityLabel() } }))
        pane.close()
    }
}
