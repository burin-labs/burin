import BurinCore
import Foundation
@testable import BurinApp

/// What became of a request to open a file, for when it doesn't open.
@MainActor
final class FileRequest {
    private let file: String
    private let windows: [EditorServices]
    private let start = Date()
    private let startCPU = clock()
    private let oldNotices = Set(NotificationManager.shared.notifications.map(\.id))
    private var turns = 0
    private var steps: [String] = []
    private var last = ""

    init(file: String, windows: [EditorServices]) {
        self.file = file
        self.windows = windows
    }

    /// True once the window has the file. Notes each change on the way.
    func follow(in window: EditorServices) -> Bool {
        turns += 1
        let isOpen = window.documents.all[file] != nil
        note(isOpen ? "the file opened" : whereItIs)
        return isOpen
    }

    private var whereItIs: String {
        if let index = windows.firstIndex(where: { $0.conversation.pendingSystemIntegrationAction != nil }) {
            let conversation = windows[index].conversation
            return "window \(index + 1) holds it until its project is open (still opening: "
                + "\(conversation.openingWorkspace != nil), project: \(conversation.projectRoot), "
                + "chats: \(conversation.chatHistory.listState))"
        }
        let notices = NotificationManager.shared.notifications.filter { !oldNotices.contains($0.id) }
        if let notice = notices.last(where: { $0.message.hasPrefix("Could not open") }) {
            return "opening failed: \(notice.message), \(notice.detail ?? "")"
        }
        return "no window has the request, and the file is not open"
    }

    func note(_ step: String) {
        guard step != last else { return }
        last = step
        let cpu = Double(clock() - startCPU) / Double(CLOCKS_PER_SEC)
        steps.append(String(format: "after %.1f s, %.1f s of CPU and %d turns: ", -start.timeIntervalSinceNow, cpu, turns) + step)
    }

    var report: String {
        note("the end")
        return steps.joined(separator: "; ")
    }
}

extension CrashCopies {
    /// The files below `folder` a crash would leave a copy of now.
    static func files(in folder: URL) -> [String] {
        shared.finish()
        let copies = URL(fileURLWithPath: BurinPlatformPaths.burinFile("recovery/unsaved"))
        let all = (try? FileManager.default.contentsOfDirectory(at: copies, includingPropertiesForKeys: nil)) ?? []
        return all.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let copy = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = copy["path"] as? String, path.hasPrefix(folder.path) else { return nil }
            return URL(fileURLWithPath: path).lastPathComponent
        }.sorted()
    }
}

/// Holds a project while it opens, until the test lets it go on.
final class OpeningGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waits = false
    private var isOpen = false
    private var returned = false
    var isWaiting: Bool { lock.withLock { waits } }
    var hasReturned: Bool { lock.withLock { returned } }
    func letGo() { lock.withLock { isOpen = true } }
    func pass() {
        lock.withLock { waits = true }
        while !lock.withLock({ isOpen }) { usleep(5000) }
        lock.withLock { returned = true }
    }
}
