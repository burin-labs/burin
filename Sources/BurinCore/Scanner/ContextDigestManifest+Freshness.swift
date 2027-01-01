//
//  ContextDigestManifest+Freshness.swift
//  BurinCore
//
//  The one rule for whether a folder summary still describes its folder.
//  Turns and the summary lookup both ask it.
//

import Crypto
import Foundation

extension ContextDigestManifest.Artifact {
    /// False once a file the summary draws on was added, removed or changed.
    ///
    /// Any file counts in the folders the summary describes. A folder above them
    /// only lends its build facts and conventions, so there only manifests and
    /// source files in the summary's language count.
    func isFresh(in folders: ContextDigestFolders) -> Bool {
        guard freshness == "fresh" || freshness == "ready" else { return false }
        let directories = Set(sourceMetadataDirectories + [pathScope])
        let described = ContextDigestFolders.described(by: directories)
        guard let fileNamesHash, fileNamesHash == folders.fileNamesHash(describedBy: directories) else {
            return false
        }
        return directories.allSatisfy { directory in
            (folders.files(in: directory) ?? []).allSatisfy { file in
                let counts = described.contains(directory)
                    || (file.name as NSString).pathExtension == language
                    || IncrementalContextMaintenanceCoordinator.isManifestPath(file.name)
                return !counts || !isNewer(file.changedAt)
            }
        }
    }

    /// The manifest stores whole seconds, so compare whole seconds.
    private func isNewer(_ changed: Date) -> Bool {
        changed.timeIntervalSince1970.rounded(.down) > generatedAt.timeIntervalSince1970.rounded(.down)
    }
}

/// The visible files of project folders, each folder read at most once.
/// Use one for a single lookup: it does not notice later changes.
final class ContextDigestFolders {
    struct File {
        let name: String
        let changedAt: Date
    }

    private let root: URL
    private var known: [String: [File]?] = [:]

    init(projectRoot: String) {
        root = URL(fileURLWithPath: projectRoot, isDirectory: true)
    }

    /// The folders a summary describes: those with no other of its folders inside.
    static func described(by directories: Set<String>) -> Set<String> {
        directories.filter { directory in
            !directories.contains { $0 != directory && (directory == "." || $0.hasPrefix(directory + "/")) }
        }
    }

    /// Nil when the folder cannot be read.
    func files(in directory: String) -> [File]? {
        if let files = known[directory] { return files }
        let files = read(directory)
        known.updateValue(files, forKey: directory)
        return files
    }

    /// Shows an added, removed or renamed file. A folder's own date would also
    /// change for hidden files and for folders that tools create.
    /// Nil when one of the folders cannot be read.
    func fileNamesHash(describedBy directories: Set<String>) -> String? {
        var hasher = SHA256()
        for directory in Self.described(by: directories).sorted() {
            guard let files = files(in: directory) else { return nil }
            hasher.update(data: Data((directory + "\0").utf8))
            for name in files.map(\.name).sorted() {
                hasher.update(data: Data((name + "\0").utf8))
            }
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().hexEncodedString()
    }

    private func read(_ directory: String) -> [File]? {
        let url = directory == "." ? root : root.appendingPathComponent(directory, isDirectory: true)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let items = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: .skipsHiddenFiles
        )
        return items?.compactMap { item in
            guard let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return File(name: item.lastPathComponent, changedAt: values.contentModificationDate ?? .distantPast)
        }
    }
}
