import BurinCore
import Foundation

/// The `.env` files at a list of paths, read once and again only after one changes.
///
/// Posts `didChange` on the main queue after a file is written, replaced,
/// created or deleted. A path whose folder does not exist is not watched.
final class WatchedEnvFile: @unchecked Sendable {
    static let didChange = Notification.Name("BurinWatchedEnvFileDidChange")

    /// Enough to notice a write, a replacement and a deletion.
    private struct Stamp: Equatable {
        let inode: UInt64
        let size: Int64
        let modified: Date
    }

    private let paths: [String]
    private let queue = DispatchQueue(label: "com.burin.code.env-file-watch", qos: .utility)
    private let cached = MutexBox<[String: String]?>(initialState: nil)
    // Touched only on `queue`, and in `init` before anything else can run.
    private var stamps: [Stamp?] = []
    private var fileSources: [DispatchSourceFileSystemObject] = []
    private var folderSources: [DispatchSourceFileSystemObject] = []

    init(paths: [String]) {
        self.paths = paths.map { ($0 as NSString).standardizingPath }
        // A folder reports creation and replacement, a file reports edits in place.
        let folders = Set(self.paths.map { ($0 as NSString).deletingLastPathComponent })
        queue.sync {
            folderSources = folders.compactMap { watch($0) }
            rearm()
        }
    }

    deinit {
        for source in fileSources + folderSources { source.cancel() }
    }

    /// The first file that sets anything.
    var values: [String: String] {
        cached.withLock { cached in
            if let cached { return cached }
            let loaded = paths.lazy.map(CredentialPrecedence.loadDotEnv(at:)).first { !$0.isEmpty } ?? [:]
            cached = loaded
            return loaded
        }
    }

    private func rearm() {
        stamps = paths.map(Self.stamp(of:))
        for source in fileSources { source.cancel() }
        fileSources = paths.compactMap { watch($0) }
    }

    private func check() {
        guard paths.map(Self.stamp(of:)) != stamps else { return }
        rearm()
        cached.withLock { $0 = nil }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    private func watch(_ path: String) -> DispatchSourceFileSystemObject? {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete], queue: queue
        )
        source.setEventHandler { [weak self] in self?.check() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private static func stamp(of path: String) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return Stamp(
            inode: (attributes[.systemFileNumber] as? UInt64) ?? 0,
            size: (attributes[.size] as? Int64) ?? 0,
            modified: (attributes[.modificationDate] as? Date) ?? .distantPast
        )
    }
}
