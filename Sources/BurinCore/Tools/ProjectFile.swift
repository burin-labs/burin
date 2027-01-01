//
//  ProjectFile.swift
//  BurinCore
//
//  The one place that writes the files of a project. The lint rule
//  `project_file_writes` keeps other code from doing it by itself.
//

import CBurinConfigFile
import Foundation

public enum ProjectFile {
    public enum Writer: Sendable {
        /// Someone saving their own file. Links are followed, wherever they lead.
        case person(replacingReadOnly: Bool = false)
        /// A tool call, which was judged by the path it named. It may not reach
        /// another file through a link: it is told the real path, and using that
        /// one is judged like any other call.
        case assistant(roots: [String])
    }

    public enum Failure: LocalizedError, Equatable, Sendable {
        case readOnly(String)
        case locked(String)
        case link(String, target: String)
        case outside(String)
        case notAFile(String)
        case changed(String)
        case keptCopy(String, copy: String)
        case system(String, code: Int32)

        public var errorDescription: String? {
            switch self {
            case .readOnly(let path): "\(path) is read-only. Nothing was written."
            case .locked(let path): "\(path) is locked. Nothing was written."
            case .link(let path, let target):
                "Nothing was changed: \(path) goes through a link, and the real path is \(target). "
                    + "Repeat the call with the path \(target)."
            case .outside(let message): message
            case .notAFile(let path): "\(path) is not a file. Nothing was written."
            case .changed(let path): "\(path) was replaced while it was being saved. Nothing was written. Try again."
            case .keptCopy(let path, let copy): "\(path) could not be written. Its earlier text is in \(copy)."
            case .system(let path, let code): "\(path): \(String(cString: strerror(code)))"
            }
        }
    }

    public struct Outcome: Equatable, Sendable {
        /// The old file had another name as well, which still has the old text.
        public var leftOtherName = false
        /// Ends the tool's result, so that the old text elsewhere is no surprise.
        var note: String {
            leftOtherName ? ". This file also had another name (a hard link), which still has the old text" : ""
        }
    }

    /// Lets a test act, or fail, between two steps of a write.
    enum Step: Sendable { case willOpenFolder, willReplace, isHalfWritten }
    @TaskLocal static var onStep: (@Sendable (Step) throws -> Void)?

    @discardableResult
    public static func write(_ text: String, to path: String, by writer: Writer) throws -> Outcome {
        try write(Data(text.utf8), to: path, by: writer)
    }

    /// Afterwards the file is whole: the new text, or after an error the old.
    @discardableResult
    public static func write(_ data: Data, to path: String, by writer: Writer) throws -> Outcome {
        #if os(Windows)
        if case .assistant(let roots) = writer, let message = CoreToolExecutor.validateResolvedPath(path, roots: roots) {
            throw Failure.outside(message)
        }
        let target = realPath(path) ?? path
        let folder = (target as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: target), options: .atomic)
        return Outcome()
        #else
        let folder: Folder, name: String
        var label = path
        switch writer {
        case .person:
            guard let target = realPath(path) else { throw Failure.system(path, code: ELOOP) }
            let parent = (target as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            try onStep?(.willOpenFolder)
            folder = try Folder(path: parent)
            name = (target as NSString).lastPathComponent
        case .assistant(let roots):
            folder = try openFolder((path as NSString).deletingLastPathComponent, roots: roots, for: path)
            name = (path as NSString).lastPathComponent
            label = shown(path, roots: roots)
        }
        return try folder.write(data, name: name, path: label, by: writer)
        #endif
    }

    /// Creates a folder for a tool call, with any missing above it.
    static func createFolder(_ path: String, roots: [String]) throws {
        #if os(Windows)
        if let message = CoreToolExecutor.validateResolvedPath(path, roots: roots) { throw Failure.outside(message) }
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        #else
        _ = try openFolder(path, roots: roots)
        #endif
    }

    /// Refuses a tool call whose path reaches its place through a link. The last
    /// name may be a link itself: moving or deleting one leaves its target alone.
    static func refuseLinkedParent(of path: String, roots: [String]) throws {
        let parent = (path as NSString).deletingLastPathComponent
        guard let place = place(of: parent, roots: roots) else { throw linkFailure(path, roots: roots) }
        var folder = place.root
        for name in place.names {
            folder = (folder as NSString).appendingPathComponent(name)
            if isLink(folder) { throw linkFailure(path, roots: roots) }
        }
    }

    /// Where a path leads once every link in it is followed, as the system does
    /// it. What does not exist yet is kept as written. Nil for a loop.
    public static func realPath(_ path: String) -> String? {
        #if os(Windows)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        var pending = Array(path.split(separator: "/").map(String.init).reversed())
        var current = "/"
        var links = 0
        while let name = pending.popLast() {
            if name == "." { continue }
            if name == ".." {
                current = (current as NSString).deletingLastPathComponent
                continue
            }
            let next = (current as NSString).appendingPathComponent(name)
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else {
                current = next
                continue
            }
            links += 1
            guard links <= 40 else { return nil }
            if target.hasPrefix("/") { current = "/" }
            pending.append(contentsOf: target.split(separator: "/").map(String.init).reversed())
        }
        return current
        #endif
    }

    private static func isLink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    private static func linkFailure(_ path: String, roots: [String]) -> Failure {
        guard let real = realPath(path) else { return .system(path, code: ELOOP) }
        return .link(shown(path, roots: roots), target: shown(real, roots: roots))
    }

    private static func shown(_ path: String, roots: [String]) -> String {
        for root in roots.prefix(1).flatMap({ [$0, realPath($0) ?? $0] }) where path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return path
    }

    /// Splits a path into the project folder it starts in, and the names below.
    private static func place(of path: String, roots: [String]) -> (root: String, names: [String])? {
        func identity(_ path: String) -> [AnyHashable]? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: realPath(path) ?? path),
                  let volume = attributes[.systemNumber] as? Int,
                  let file = attributes[.systemFileNumber] as? Int else { return nil }
            return [volume, file]
        }
        let identities = Set(roots.compactMap(identity))
        var names: [String] = []
        for name in path.split(separator: "/").map(String.init) where name != "." {
            if name == ".." { _ = names.popLast() } else { names.append(name) }
        }
        // The outermost one, so that a link further down is seen as a link.
        for count in 0...names.count {
            let prefix = "/" + names.prefix(count).joined(separator: "/")
            if let found = identity(prefix), identities.contains(found) {
                return (prefix, Array(names.dropFirst(count)))
            }
        }
        return nil
    }
}

#if !os(Windows)
extension ProjectFile {
    /// Goes down from the project folder one name at a time, holding each folder
    /// open and following no link. What was checked is then what is written to,
    /// whatever anyone swaps meanwhile.
    private static func openFolder(_ path: String, roots: [String], for file: String? = nil) throws -> Folder {
        let named = file ?? path
        if let message = CoreToolExecutor.validateResolvedPath(named, roots: roots) { throw Failure.outside(message) }
        guard let place = place(of: path, roots: roots) else { throw linkFailure(named, roots: roots) }
        try onStep?(.willOpenFolder)
        var folder = try Folder(path: place.root)
        var reached = place.root
        for name in place.names {
            reached = (reached as NSString).appendingPathComponent(name)
            do {
                folder = try folder.open(name, creating: true)
            } catch let Failure.system(_, code) where [ELOOP, ENOTDIR].contains(code) {
                if isLink(reached) { throw linkFailure(named, roots: roots) }
                throw BlockingPathComponentError(
                    action: "write", displayPath: shown(named, roots: roots), component: shown(reached, roots: roots)
                )
            }
        }
        return folder
    }

    /// A folder held open, so that a name in it means the same thing throughout.
    private final class Folder {
        let descriptor: Int32

        init(path: String) throws {
            descriptor = Foundation.open(path, Self.flags)
            guard descriptor >= 0 else { throw Failure.system(path, code: errno) }
        }

        private init(descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }

        #if canImport(Darwin)
        private static let flags = O_SEARCH | O_DIRECTORY | O_CLOEXEC
        #else
        private static let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        #endif

        func open(_ name: String, creating: Bool) throws -> Folder {
            var next = openat(descriptor, name, Self.flags | O_NOFOLLOW)
            if next < 0, errno == ENOENT, creating {
                guard mkdirat(descriptor, name, 0o777) == 0 || errno == EEXIST else {
                    throw Failure.system(name, code: errno)
                }
                next = openat(descriptor, name, Self.flags | O_NOFOLLOW)
            }
            guard next >= 0 else { throw Failure.system(name, code: errno) }
            return Folder(descriptor: next)
        }

        private func look(at name: String) throws -> stat? {
            var found = stat()
            if fstatat(descriptor, name, &found, AT_SYMLINK_NOFOLLOW) == 0 { return found }
            guard errno == ENOENT else { throw Failure.system(name, code: errno) }
            return nil
        }

        func write(_ data: Data, name: String, path: String, by writer: Writer) throws -> Outcome {
            guard let found = try look(at: name) else {
                try replace(name, with: data, keeping: nil, path: path)
                return Outcome()
            }
            guard found.st_mode & S_IFMT != S_IFLNK else {
                if case .assistant(let roots) = writer {
                    throw linkFailure(path.hasPrefix("/") ? path : roots[0] + "/" + path, roots: roots)
                }
                throw Failure.changed(path)
            }
            guard found.st_mode & S_IFMT == S_IFREG else { throw Failure.notAFile(path) }
            #if canImport(Darwin)
            guard found.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0 else { throw Failure.locked(path) }
            #endif
            var mayReplaceReadOnly = false
            var isPerson = false
            if case .person(let replacing) = writer { (isPerson, mayReplaceReadOnly) = (true, replacing) }
            if !mayReplaceReadOnly, faccessat(descriptor, name, W_OK, 0) != 0 {
                throw [EACCES, EPERM].contains(errno) ? Failure.readOnly(path) : Failure.system(path, code: errno)
            }
            let old = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard old >= 0 else { throw Failure.system(path, code: errno) }
            defer { close(old) }
            // A tool call never writes in place: the file's other name can be
            // outside the project, and no check of the path would show it.
            if isPerson, found.st_nlink > 1 {
                try overwrite(name, old: old, with: data, mode: found.st_mode, path: path)
                return Outcome()
            }
            try replace(name, with: data, keeping: old, path: path)
            return Outcome(leftOtherName: found.st_nlink > 1)
        }

        /// Puts a complete new file in the old one's place, in one step.
        private func replace(_ name: String, with data: Data, keeping old: Int32?, path: String) throws {
            let temporary = ".burin-\(UUID().uuidString)"
            let new = openat(
                descriptor, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, old == nil ? 0o666 : 0o600
            )
            guard new >= 0 else { throw Failure.system(path, code: errno) }
            defer { close(new) }
            do {
                try Self.put(data, in: new, path: path)
                if let old {
                    let code = burin_copy_file_metadata(old, new)
                    guard code == 0 else { throw Failure.system(path, code: Int32(code)) }
                }
                guard fsync(new) == 0 else { throw Failure.system(path, code: errno) }
                try onStep?(.willReplace)
                guard renameat(descriptor, temporary, descriptor, name) == 0 else {
                    throw Failure.system(path, code: errno)
                }
            } catch {
                // An access list taken from the old file can forbid this.
                burin_clear_file_access_list(new)
                unlinkat(descriptor, temporary, 0)
                throw error
            }
            syncFolder()
        }

        /// Writes into the file itself, which keeps its other names. A copy of
        /// the old text stays beside it until the new one is whole.
        private func overwrite(_ name: String, old: Int32, with data: Data, mode: mode_t, path: String) throws {
            let before = try FileHandle(fileDescriptor: old, closeOnDealloc: false).readToEnd() ?? Data()
            let copy = ".burin-\(UUID().uuidString)"
            try replace(copy, with: before, keeping: nil, path: path)
            var removesCopy = true
            defer { if removesCopy { unlinkat(descriptor, copy, 0) } }

            let isReadOnly = faccessat(descriptor, name, W_OK, 0) != 0
            if isReadOnly { fchmod(old, mode | S_IWUSR) }
            let file = openat(descriptor, name, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            if isReadOnly { fchmod(old, mode) }
            guard file >= 0 else { throw Failure.system(path, code: code) }
            defer { close(file) }
            var opened = stat(), expected = stat()
            guard fstat(file, &opened) == 0, fstat(old, &expected) == 0,
                  opened.st_ino == expected.st_ino, opened.st_dev == expected.st_dev else { throw Failure.changed(path) }
            do {
                try Self.put(data, in: file, path: path)
                guard fsync(file) == 0 else { throw Failure.system(path, code: errno) }
            } catch {
                do {
                    guard lseek(file, 0, SEEK_SET) == 0 else { throw Failure.system(path, code: errno) }
                    try Self.put(before, in: file, path: path, isRestoring: true)
                    guard fsync(file) == 0 else { throw Failure.system(path, code: errno) }
                } catch {
                    removesCopy = false
                    throw Failure.keptCopy(path, copy: copy)
                }
                throw error
            }
        }

        private static func put(_ data: Data, in file: Int32, path: String, isRestoring: Bool = false) throws {
            var written = 0
            while written < data.count {
                // Two parts at least, so that a test can stop between them.
                let part = written == 0 ? max(1, data.count / 2) : data.count - written
                let count = data.withUnsafeBytes { Foundation.write(file, $0.baseAddress! + written, part) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.system(path, code: errno) }
                if written == 0, !isRestoring { try onStep?(.isHalfWritten) }
                written += count
            }
            guard ftruncate(file, off_t(data.count)) == 0 else { throw Failure.system(path, code: errno) }
        }

        private func syncFolder() {
            let readable = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard readable >= 0 else { return }
            fsync(readable)
            close(readable)
        }
    }
}
#endif
