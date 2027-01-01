//
//  ContextDigestManifest+Freshness.swift
//  BurinCore
//
//  The one rule for whether a folder summary still describes its folder.
//  Turns and the summary lookup both ask it.
//

import Foundation

extension ContextDigestManifest.Artifact {
    /// False once a file the summary draws on is newer than the summary.
    ///
    /// Any file counts in the folders the summary describes. A folder above them
    /// only lends its build facts and conventions, so there only manifests and
    /// source files in the summary's language count.
    func isFresh(projectRoot: String) -> Bool {
        guard freshness == "fresh" || freshness == "ready" else { return false }
        let folders = Set(sourceMetadataDirectories + [pathScope])
        return folders.allSatisfy { folder in
            let isAbove = folders.contains { $0 != folder && (folder == "." || $0.hasPrefix(folder + "/")) }
            return isUnchanged(folder: folder, isAbove: isAbove, projectRoot: projectRoot)
        }
    }

    private func isUnchanged(folder: String, isAbove: Bool, projectRoot: String) -> Bool {
        let root = URL(fileURLWithPath: projectRoot, isDirectory: true)
        let url = folder == "." ? root : root.appendingPathComponent(folder, isDirectory: true)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: .skipsHiddenFiles
        ) else {
            return isAbove
        }
        // A removed or renamed file shows only in the folder's own date. The
        // project root is left out: tools create their own folders there.
        if !isAbove, folder != ".",
           let changed = try? url.resourceValues(forKeys: keys).contentModificationDate,
           isNewer(changed) {
            return false
        }
        return files.allSatisfy { file in
            if isAbove, file.pathExtension != language,
               !IncrementalContextMaintenanceCoordinator.isManifestPath(file.lastPathComponent) {
                return true
            }
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let changed = values.contentModificationDate else {
                return true
            }
            return !isNewer(changed)
        }
    }

    /// The manifest stores whole seconds, so compare whole seconds.
    private func isNewer(_ changed: Date) -> Bool {
        changed.timeIntervalSince1970.rounded(.down) > generatedAt.timeIntervalSince1970.rounded(.down)
    }
}
