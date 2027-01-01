//
//  ToolPath.swift
//  BurinCore
//
//  The path of one tool call, resolved once.
//

import Foundation

/// Where a tool call acts: the folder, held open, and the name in it.
///
/// Everything the call does uses this: the check, the comparison, the change and
/// the message. No link is followed on the way, so what was checked is what is
/// changed, whatever anyone swaps meanwhile. A path that needs a link is refused
/// with the real path in the message.
public final class ToolPath {
    /// The path without `.`, `..` and a trailing slash.
    public let full: String
    /// The same for a message, relative to the project.
    let shown: String
    private let name: String
    private let roots: [String]
    private let action: String
    private var folder: ProjectFolder
    /// Folders that do not exist yet, from `folder` down to the name.
    private var missing: [String] = []

    /// - Parameter action: what is attempted, for a message: "write", "move a.txt to".
    public init(_ path: String, roots: [String], action: String = "write") throws {
        try ProjectFile.checkName(path)
        // An empty one would be the whole disk.
        let roots = roots.filter { !$0.isEmpty }
        let raw = path.hasPrefix("/") ? path : (roots.first ?? "") + "/" + path
        // Here too, because the way to a project folder may go through a link.
        if let refusal = CoreToolExecutor.ownFolderRefusal(raw, roots: roots) { throw ProjectFile.Failure.outside(refusal) }
        guard let names = Self.names(of: raw) else { throw Self.linkFailure(raw, roots: roots) }
        full = "/" + names.joined(separator: "/")
        // Found from the top down, so a path that is in no project folder, or
        // only by way of a link, ends here.
        guard let place = Self.place(of: names, roots: roots) else { throw Self.outside(full, roots: roots) }
        shown = Self.shown(full, roots: roots)
        name = place.below.last ?? ""
        self.roots = roots
        self.action = action

        try ProjectFile.onStep?(.willOpenFolder)
        folder = try ProjectFolder(path: place.root)
        // The path was followed again to open it.
        guard try folder.identity == place.identity else { throw ProjectFile.Failure.changed(shown) }
        let parents = Array(place.below.dropLast())
        for (index, parent) in parents.enumerated() {
            do {
                folder = try folder.open(parent)
            } catch ProjectFile.Failure.system(_, ENOENT) {
                missing = Array(parents[index...])
                return
            } catch {
                throw blocked(at: place.root + "/" + parents[...index].joined(separator: "/"), error)
            }
        }
    }

    // MARK: - What is there

    private func entry() throws -> ProjectFolder.Entry? {
        guard !name.isEmpty else { throw ProjectFile.Failure.projectFolder }
        return missing.isEmpty ? try folder.entry(name) : nil
    }

    public var exists: Bool { get throws { try entry() != nil } }

    /// Nil when there is no file yet. A link is refused, not read through.
    public func read() throws -> Data? {
        switch try entry()?.kind {
        case nil: return nil
        case .file: return try folder.read(name)
        case .link: throw Self.linkFailure(full, roots: roots)
        case .folder, .other: throw ProjectFile.Failure.notAFile(shown)
        }
    }

    // MARK: - Changes

    @discardableResult
    public func write(_ data: Data) throws -> ProjectFile.Outcome {
        if try entry()?.kind == .link { throw Self.linkFailure(full, roots: roots) }
        try makeParents()
        // Never in place: the file's other name can be outside the project, and
        // no check of the path would show it.
        return try folder.write(data, name: name, path: shown, replacingReadOnly: false, keepingOtherNames: false)
    }

    /// Creates the folder itself, with any missing above it.
    func createFolder() throws {
        guard !name.isEmpty else { return }
        try makeParents()
        do {
            _ = try folder.open(name, creating: true)
        } catch {
            throw blocked(at: full, error)
        }
    }

    /// Removes it for good. Of a link only the link goes, and a folder is
    /// emptied without following the links in it.
    public func remove() throws {
        guard try entry() != nil else { throw ProjectFile.Failure.system(shown, code: ENOENT) }
        try ProjectFile.onStep?(.willRemove)
        try folder.remove(name)
    }

    func move(to other: ToolPath) throws {
        guard try entry() != nil else { throw ProjectFile.Failure.system(shown, code: ENOENT) }
        guard !other.name.isEmpty else { throw ProjectFile.Failure.projectFolder }
        try other.makeParents()
        try ProjectFile.onStep?(.willRemove)
        try folder.move(name, to: other.folder, as: other.name, path: other.shown)
    }

    /// Moves it into a folder of Burin's own.
    func stash(in path: String, as newName: String) throws {
        guard try entry() != nil else { throw ProjectFile.Failure.system(shown, code: ENOENT) }
        try ProjectFile.onStep?(.willRemove)
        try folder.move(name, to: ProjectFolder(path: path), as: newName, path: shown)
    }

    #if canImport(AppKit)
    /// The Trash takes a path, not a held folder. It gets the one the folder has
    /// at that moment. If someone moved the folder in between, the item is still
    /// in it afterwards: then what went to the Trash was not meant, and goes back.
    func moveToTrash(with trash: (URL) throws -> URL?) throws {
        guard let item = try entry() else { throw ProjectFile.Failure.system(shown, code: ENOENT) }
        try ProjectFile.onStep?(.willRemove)
        let path = try folder.currentPath() + "/" + name
        let trashed = try trash(URL(fileURLWithPath: path))
        // Another program may have made a new file there since.
        guard let left = try entry(), left.isSame(as: item) else { return }
        do {
            guard let trashed else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.moveItem(atPath: trashed.path, toPath: path)
        } catch {
            throw ProjectFile.Failure.trashedOther(shown, other: path)
        }
        throw ProjectFile.Failure.changed(shown)
    }
    #endif

    private func makeParents() throws {
        while let next = missing.first {
            do {
                folder = try folder.open(next, creating: true)
            } catch {
                throw blocked(at: (full as NSString).deletingLastPathComponent, error)
            }
            missing.removeFirst()
        }
    }

    // MARK: - Reading the path

    /// The names in a path, or nil when `..` follows a link: the system goes up
    /// from where the link leads, and someone reading the path does not.
    private static func names(of path: String) -> [String]? {
        var names: [String] = []
        for name in path.split(separator: "/").map(String.init) where name != "." {
            guard name == ".." else {
                names.append(name)
                continue
            }
            if ProjectFile.isLink("/" + names.joined(separator: "/")) { return nil }
            _ = names.popLast()
        }
        return names
    }

    private struct Place {
        let root: String
        let identity: ProjectFolder.Identity
        let below: [String]
    }

    /// Splits a path into the project folder it starts in, and the names below.
    /// The project itself may be opened through a link.
    private static func place(of names: [String], roots: [String]) -> Place? {
        let identities = Set(roots.compactMap(ProjectFolder.Identity.init(path:)))
        // The outermost one, so that a link further down is seen as a link.
        for count in 0...names.count {
            let prefix = "/" + names.prefix(count).joined(separator: "/")
            if let found = ProjectFolder.Identity(path: prefix), identities.contains(found) {
                return Place(root: prefix, identity: found, below: Array(names.dropFirst(count)))
            }
        }
        return nil
    }

    /// Something other than a folder is in the way. It is never removed.
    private func blocked(at path: String, _ error: Error) -> Error {
        guard case ProjectFile.Failure.system(_, let code) = error, [ELOOP, ENOTDIR, EEXIST].contains(code) else {
            return error
        }
        var isFolder: ObjCBool = false
        let isThere = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
        if ProjectFile.isLink(path), !isThere || isFolder.boolValue { return Self.linkFailure(full, roots: roots) }
        return BlockingPathComponentError(
            action: action, displayPath: shown, component: Self.shown(path, roots: roots)
        )
    }

    private static func linkFailure(_ path: String, roots: [String]) -> ProjectFile.Failure {
        guard let real = ProjectFile.realPath(path) else { return .system(path, code: ELOOP) }
        guard CoreToolExecutor.validateResolvedPath(real, roots: roots) == nil else { return outside(path, roots: roots) }
        return .link(shown(path, roots: roots), target: shown(real, roots: roots))
    }

    private static func outside(_ path: String, roots: [String]) -> ProjectFile.Failure {
        .outside(CoreToolExecutor.outsideMessage(path, roots: roots))
    }

    private static func shown(_ path: String, roots: [String]) -> String {
        for root in roots.prefix(1).flatMap({ [$0, ProjectFile.realPath($0) ?? $0] }) where path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return path
    }
}

/// A change was refused because something that is not a folder sits where a
/// folder is needed. Nothing was changed on disk.
public struct BlockingPathComponentError: LocalizedError, Equatable, Sendable {
    /// What was attempted, phrased for the model: "write", "move a.txt to", ...
    public let action: String
    public let displayPath: String
    /// The blocking component, relative to the project root when inside it.
    public let component: String

    public var errorDescription: String? {
        "Cannot \(action) \(displayPath): \(component) is a file, not a directory. Nothing was changed."
    }

    /// For the model: a refusal reads as it is, another error says what failed.
    static func message(_ error: Error, context: String) -> String {
        switch error {
        case is BlockingPathComponentError, ProjectFile.Failure.outside, ProjectFile.Failure.link:
            error.localizedDescription
        default:
            "\(context): \(error.localizedDescription)"
        }
    }
}
