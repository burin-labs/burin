import BurinCore
import Combine
import Foundation

/// Notices when Burin's record of trusted folders changes. The terminal app
/// writes it too, so a folder can lose its trust while a reply is running here.
///
/// It ends the programs that came from a folder without trust, and says that
/// something changed. What a folder may do is for `WorkspaceTrustStore` to decide.
final class FolderTrustWatcher: @unchecked Sendable {
    static let shared = FolderTrustWatcher(file: URL(fileURLWithPath: WorkspaceTrustStore.shared.path))

    /// Sent on the main thread.
    let changes = PassthroughSubject<Void, Never>()

    private let file: URL
    private let programs: RunningProjectPrograms
    private let queue = DispatchQueue(label: "burin.folder-trust", qos: .userInitiated)
    // Everything below is used only on `queue`.
    private var sources: [DispatchSourceFileSystemObject] = []
    private var last: Data?
    private var isLookPlanned = false

    init(file: URL, programs: RunningProjectPrograms = .shared) {
        self.file = file
        self.programs = programs
        queue.sync {
            watch()
            last = try? Data(contentsOf: file)
        }
    }

    deinit { sources.forEach { $0.cancel() } }

    /// Burin replaces the file instead of writing into it, so the folder has to
    /// be watched as well, or the nearest one above it that exists.
    private func watch() {
        sources.forEach { $0.cancel() }
        var folder = file.deletingLastPathComponent()
        while folder.path != "/", !FileManager.default.fileExists(atPath: folder.path) { folder.deleteLastPathComponent() }
        sources = [file, folder].compactMap { url in
            let descriptor = open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete], queue: queue
            )
            source.setEventHandler { [weak self] in self?.planLook() }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            return source
        }
    }

    /// One look for a burst of events.
    private func planLook() {
        guard !isLookPlanned else { return }
        isLookPlanned = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.isLookPlanned = false
            self?.look()
        }
    }

    private func look(again: Bool = false) {
        // Before reading, so that no change falls in between.
        watch()
        let now = try? Data(contentsOf: file)
        if !again, !Self.isWhole(now), FileManager.default.fileExists(atPath: file.path) {
            // Perhaps half written. If it stays like this, no folder is trusted.
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.look(again: true) }
            return
        }
        guard now != last else { return }
        last = now
        programs.endWhereTrustIsGone()
        DispatchQueue.main.async { [changes] in changes.send() }
    }

    private static func isWhole(_ data: Data?) -> Bool {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) } is [String: Any]
    }
}
