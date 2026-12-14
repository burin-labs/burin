//
//  FileTreePath.swift
//  burin
//
//  Path arithmetic and the node type for the file tree.
//

import Foundation

enum FileTreePath {
    static func relative(_ path: String, to root: String) -> String? {
        guard !root.isEmpty else { return nil }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    static func isWithin(_ path: String, root: String) -> Bool {
        path == root || relative(path, to: root) != nil
    }

    static func rootSpellings(for root: String) -> [String] {
        let normalizedRoot = (root as NSString).standardizingPath
        var spellings = [normalizedRoot]
        let resolvedLinkRoot = URL(fileURLWithPath: normalizedRoot).resolvingSymlinksInPath().path
        if resolvedLinkRoot != normalizedRoot { spellings.append(resolvedLinkRoot) }
        if let resolved = realpath(normalizedRoot, nil) {
            let canonicalRoot = String(cString: resolved)
            free(resolved)
            if !spellings.contains(canonicalRoot) { spellings.append(canonicalRoot) }
        }
        return spellings
    }
}

struct FileNode: Identifiable, Equatable {
    let id: String  // Use path as stable identity
    let name: String
    let path: String
    let isDirectory: Bool
    var children: [FileNode]?
    var isExpanded: Bool = false
    var isLoadingChildren: Bool = false
}
