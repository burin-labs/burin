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

    /// `path` written from `root`, if it lies there. Either can lead through a
    /// link to the other. A file that is a link itself keeps its name.
    static func spelled(_ path: String, from root: String) -> String? {
        let name = (path as NSString).lastPathComponent
        let folders = rootSpellings(for: (path as NSString).deletingLastPathComponent)
        for spelling in rootSpellings(for: root) {
            for folder in folders {
                guard let inside = relative((folder as NSString).appendingPathComponent(name), to: spelling) else { continue }
                return (root as NSString).appendingPathComponent(inside)
            }
        }
        return nil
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
