import BurinCompanionKit
import BurinCore
import Foundation

/// Watches the followed project's prototype folder, where the agent writes
/// the HTML prototypes companion devices ask for, and reports what changed.
/// The device only ever sees prototypes through this folder, so a prototype
/// edited in the IDE by hand reaches it the same way.
@MainActor
final class CompanionPrototypes {
    /// Called with the full list, then every prototype that is new or changed
    /// since the last report.
    var onChange: ((PrototypeList, [PrototypeArtifact]) -> Void)?

    private var projectRoot: String?
    private var watcher: FileSystemWatcher?
    /// Builds the folder watcher. Tests substitute a watcher over
    /// `ManualFileSystemEvents` so they do not wait on the OS event service.
    var makeWatcher: (String) -> FileSystemWatcher = { path in
        FileSystemWatcher(path: path, excludedDirs: [], debounceInterval: 0.3)
    }
    /// Modification date of each prototype last reported, by id.
    private var reported: [String: Date] = [:]
    private var current = PrototypeList(projectID: nil, prototypes: [])
    private var scanning = false
    private var rescanRequested = false

    /// Follows `projectRoot`'s prototypes, reporting them all once.
    func watch(projectRoot: String) {
        let root = projectRoot.isEmpty ? nil : projectRoot
        guard root != self.projectRoot else { return }
        watcher?.stop()
        watcher = nil
        self.projectRoot = root
        reported = [:]
        current = PrototypeList(projectID: root, prototypes: [])
        // Devices drop the last project's prototypes now; the scan below
        // fills in this one's.
        onChange?(current, [])
        // The agent writes here on the first request; watching needs it now.
        guard let root, let directory = try? ProjectHousekeeping.makeFolder(PrototypeRequest.directory, in: root) else { return }
        let watcher = makeWatcher(directory)
        watcher.onChange = { [weak self] _ in
            Task { @MainActor in self?.rescan() }
        }
        watcher.start()
        self.watcher = watcher
        rescan()
    }

    /// Everything a newly connected device needs: the list and each page.
    func snapshot() async -> (PrototypeList, [PrototypeArtifact]) {
        guard let root = projectRoot else { return (current, []) }
        let scan = await Self.scan(projectRoot: root, since: [:])
        return (scan.list, scan.changed)
    }

    /// One scan at a time; changes during a scan schedule one more. The
    /// watcher calls this on every folder change.
    func rescan() {
        guard let root = projectRoot else { return }
        guard !scanning else {
            rescanRequested = true
            return
        }
        scanning = true
        let since = reported
        Task {
            let scan = await Self.scan(projectRoot: root, since: since)
            scanning = false
            // A scan of a project no longer followed reports nothing, but a
            // rescan the new project asked for meanwhile still runs.
            if root == projectRoot, scan.list != current || !scan.changed.isEmpty {
                current = scan.list
                reported = Dictionary(uniqueKeysWithValues: scan.list.prototypes.map { ($0.id, $0.updatedAt) })
                onChange?(scan.list, scan.changed)
            }
            if rescanRequested {
                rescanRequested = false
                rescan()
            }
        }
    }

    private struct Scan: Sendable {
        var list: PrototypeList
        var changed: [PrototypeArtifact]
    }

    /// Reads the folder off the main actor. Files over the size cap, or not
    /// UTF-8, are left out rather than sent truncated.
    private nonisolated static func scan(projectRoot: String, since: [String: Date]) async -> Scan {
        await Task.detached {
            let directory = URL(fileURLWithPath: projectRoot).appendingPathComponent(PrototypeRequest.directory)
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            let isLinked = ProjectHousekeeping.link(on: PrototypeRequest.directory, in: projectRoot) != nil
            let files = isLinked ? [] : (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
            var entries: [(url: URL, modified: Date)] = files.compactMap { url in
                guard url.pathExtension == "html",
                      let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true,
                      (values.fileSize ?? 0) <= PrototypeArtifact.maxBytes else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }
            entries.sort { $0.modified > $1.modified }
            var summaries: [PrototypeSummary] = []
            var changed: [PrototypeArtifact] = []
            for entry in entries {
                guard let data = try? Data(contentsOf: entry.url), let html = String(data: data, encoding: .utf8) else { continue }
                let id = entry.url.deletingPathExtension().lastPathComponent
                let title = PrototypeArtifact.title(fromHTML: html)
                summaries.append(PrototypeSummary(id: id, title: title, updatedAt: entry.modified))
                if since[id] != entry.modified {
                    changed.append(PrototypeArtifact(projectID: projectRoot, id: id, title: title, html: html, updatedAt: entry.modified))
                }
            }
            return Scan(list: PrototypeList(projectID: projectRoot, prototypes: summaries), changed: changed)
        }.value
    }
}
