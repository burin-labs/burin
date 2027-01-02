//
//  ProjectFolder.swift
//  BurinCore
//
//  A folder held open. A name in it then means the same thing throughout, also
//  when someone moves the folder or puts a link in its place.
//

import CBurinConfigFile
import Foundation

extension ProjectFolder {
    /// Which folder it is, whatever its path.
    struct Identity: Hashable {
        #if os(Windows)
        private let volume: Int
        private let file: Int

        /// Where the path leads now.
        init?(path: String) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: ProjectFile.realPath(path) ?? path),
                  let volume = attributes[.systemNumber] as? Int,
                  let file = attributes[.systemFileNumber] as? Int else { return nil }
            self.volume = volume
            self.file = file
        }
        #else
        private let volume: dev_t
        private let file: ino_t

        fileprivate init(_ status: stat) {
            volume = status.st_dev
            file = status.st_ino
        }

        /// Where the path leads now.
        init?(path: String) {
            var found = stat()
            guard stat(path, &found) == 0 else { return nil }
            self.init(found)
        }
        #endif
    }
}

#if !os(Windows)
final class ProjectFolder {
    enum Kind { case file, folder, link, other }

    struct Entry {
        fileprivate let status: stat

        var kind: Kind {
            switch status.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .folder
            case S_IFLNK: .link
            default: .other
            }
        }

        func isSame(as other: Entry) -> Bool {
            Identity(status) == Identity(other.status)
        }
    }

    private typealias Failure = ProjectFile.Failure
    private let descriptor: Int32

    #if canImport(Darwin)
    private static let flags = O_SEARCH | O_DIRECTORY | O_CLOEXEC
    #else
    private static let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
    #endif

    init(path: String) throws {
        descriptor = Foundation.open(path, Self.flags)
        guard descriptor >= 0 else { throw Failure.system(path, code: errno) }
    }

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    var identity: Identity {
        get throws {
            var found = stat()
            guard fstat(descriptor, &found) == 0 else { throw Failure.system("folder", code: errno) }
            return Identity(found)
        }
    }

    /// The folder in it with this name. A link is an error, wherever it leads.
    func open(_ name: String, creating: Bool = false) throws -> ProjectFolder {
        var next = openat(descriptor, name, Self.flags | O_NOFOLLOW)
        if next < 0, errno == ENOENT, creating {
            guard mkdirat(descriptor, name, 0o777) == 0 || errno == EEXIST else {
                throw Failure.system(name, code: errno)
            }
            next = openat(descriptor, name, Self.flags | O_NOFOLLOW)
        }
        guard next >= 0 else { throw Failure.system(name, code: errno) }
        return ProjectFolder(descriptor: next)
    }

    func entry(_ name: String) throws -> Entry? {
        var found = stat()
        if fstatat(descriptor, name, &found, AT_SYMLINK_NOFOLLOW) == 0 { return Entry(status: found) }
        guard errno == ENOENT else { throw Failure.system(name, code: errno) }
        return nil
    }

    func read(_ name: String) throws -> Data {
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw Failure.system(name, code: errno) }
        return try FileHandle(fileDescriptor: file, closeOnDealloc: true).readToEnd() ?? Data()
    }

    #if canImport(Darwin)
    /// Where the folder is now.
    func currentPath() throws -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw Failure.system("folder", code: errno) }
        let bytes = path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:))
        guard let text = String(bytes: bytes, encoding: .utf8) else { throw Failure.system("folder", code: EILSEQ) }
        return text
    }
    #endif

    /// Best effort: a disk without permissions must not stop Burin.
    func restrictToOwner() {
        var found = stat()
        guard fstat(descriptor, &found) == 0, found.st_mode & 0o777 != 0o700 else { return }
        _ = fchmod(descriptor, 0o700)
    }

    // MARK: - Removing and moving

    func remove(_ name: String) throws {
        guard try entry(name)?.kind == .folder else {
            guard unlinkat(descriptor, name, 0) == 0 else { throw Failure.system(name, code: errno) }
            return
        }
        // Out of the way first, so that nobody reaches it while it is emptied.
        let aside = Self.temporaryName()
        guard renameat(descriptor, name, descriptor, aside) == 0 else { throw Failure.system(name, code: errno) }
        var hasRemoved = false
        do {
            try ProjectFile.onStep?(.isSetAside)
            try removeTree(aside, hasRemoved: &hasRemoved)
        } catch {
            let isBack = burin_rename_without_replacing(descriptor, aside, descriptor, name) == 0
            let reason = error.localizedDescription
            if hasRemoved { throw Failure.partlyRemoved(name, rest: isBack ? name : aside, reason: reason) }
            throw isBack ? error : Failure.setAside(name, now: aside, reason: reason)
        }
    }

    private func removeTree(_ name: String, hasRemoved: inout Bool) throws {
        let folder = try open(name)
        for entryName in try folder.names() {
            if try folder.entry(entryName)?.kind == .folder {
                try folder.removeTree(entryName, hasRemoved: &hasRemoved)
            } else if unlinkat(folder.descriptor, entryName, 0) != 0 {
                throw Failure.system(entryName, code: errno)
            }
            hasRemoved = true
        }
        guard unlinkat(descriptor, name, AT_REMOVEDIR) == 0 else { throw Failure.system(name, code: errno) }
    }

    private func names() throws -> [String] {
        let readable = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard readable >= 0 else { throw Failure.system("folder", code: errno) }
        guard let stream = fdopendir(readable) else {
            let code = errno
            close(readable)
            throw Failure.system("folder", code: code)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    /// Never over something that is there.
    func move(_ name: String, to other: ProjectFolder, as newName: String, path: String) throws {
        let code = Int32(burin_rename_without_replacing(descriptor, name, other.descriptor, newName))
        if code == 0 { return }
        // Only the case of the name changes, on a volume that ignores case.
        if code == EEXIST, name != newName, name.lowercased() == newName.lowercased(),
           let old = try entry(name), let new = try other.entry(newName), old.isSame(as: new),
           renameat(descriptor, name, other.descriptor, newName) == 0 { return }
        throw Failure.system(path, code: code)
    }

    // MARK: - Writing

    /// - Parameter keepingOtherNames: a file with more than one name is written
    ///   in place. Otherwise only this name gets the new text.
    func write(
        _ data: Data, name: String, path: String, replacingReadOnly: Bool, keepingOtherNames: Bool
    ) throws -> ProjectFile.Outcome {
        guard let found = try entry(name) else {
            try replace(name, with: data, keeping: nil, path: path)
            return ProjectFile.Outcome()
        }
        guard found.kind != .link else { throw Failure.changed(path) }
        guard found.kind == .file else { throw Failure.notAFile(path) }
        #if canImport(Darwin)
        guard found.status.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0 else { throw Failure.locked(path) }
        #endif
        if !replacingReadOnly, faccessat(descriptor, name, W_OK, 0) != 0 {
            throw [EACCES, EPERM].contains(errno) ? Failure.readOnly(path) : Failure.system(path, code: errno)
        }
        let old = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard old >= 0 else { throw Failure.system(path, code: errno) }
        defer { close(old) }
        let hasOtherName = found.status.st_nlink > 1
        if hasOtherName, keepingOtherNames {
            try overwrite(name, old: old, with: data, mode: found.status.st_mode, path: path)
            return ProjectFile.Outcome()
        }
        try replace(name, with: data, keeping: old, path: path)
        return ProjectFile.Outcome(leftOtherName: hasOtherName)
    }

    func append(_ data: Data, name: String, path: String) throws {
        let flags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let file = openat(descriptor, name, flags, 0o666)
        guard file >= 0 else { throw Failure.system(path, code: errno) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        guard try entry(name)?.kind == .file else { throw Failure.notAFile(path) }
        try handle.write(contentsOf: data)
    }

    private static func temporaryName() -> String { ".burin-\(UUID().uuidString)" }

    /// Puts a complete new file in the old one's place, in one step.
    private func replace(_ name: String, with data: Data, keeping old: Int32?, path: String) throws {
        let temporary = Self.temporaryName()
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
            try ProjectFile.onStep?(.willReplace)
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
        let copy = Self.temporaryName()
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
            if written == 0, !isRestoring { try ProjectFile.onStep?(.isHalfWritten) }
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
#else
/// Windows has no folders held open here: it checks the path and then uses it.
final class ProjectFolder {
    enum Kind { case file, folder, link, other }
    struct Entry { let kind: Kind }

    private let path: String
    init(path: String) { self.path = path }
    func restrictToOwner() {}
    var identity: Identity {
        get throws {
            guard let found = Identity(path: path) else { throw ProjectFile.Failure.system(path, code: ENOENT) }
            return found
        }
    }
    private func full(_ name: String) -> String { (path as NSString).appendingPathComponent(name) }

    func open(_ name: String, creating: Bool = false) throws -> ProjectFolder {
        if creating {
            try FileManager.default.createDirectory(atPath: full(name), withIntermediateDirectories: true)
        }
        switch try entry(name)?.kind {
        case .folder: return ProjectFolder(path: full(name))
        case nil: throw ProjectFile.Failure.system(name, code: ENOENT)
        default: throw ProjectFile.Failure.system(name, code: ENOTDIR)
        }
    }

    func entry(_ name: String) throws -> Entry? {
        guard let type = try? FileManager.default.attributesOfItem(atPath: full(name))[.type] as? FileAttributeType else {
            return nil
        }
        switch type {
        case .typeRegular: return Entry(kind: .file)
        case .typeDirectory: return Entry(kind: .folder)
        case .typeSymbolicLink: return Entry(kind: .link)
        default: return Entry(kind: .other)
        }
    }

    func read(_ name: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: full(name))) }
    func remove(_ name: String) throws { try FileManager.default.removeItem(atPath: full(name)) }

    func move(_ name: String, to other: ProjectFolder, as newName: String, path: String) throws {
        try FileManager.default.moveItem(atPath: full(name), toPath: other.full(newName))
    }

    func write(
        _ data: Data, name: String, path: String, replacingReadOnly: Bool, keepingOtherNames: Bool
    ) throws -> ProjectFile.Outcome {
        try data.write(to: URL(fileURLWithPath: full(name)), options: .atomic)
        return ProjectFile.Outcome()
    }

    func append(_ data: Data, name: String, path: String) throws {
        if try entry(name) == nil { try Data().write(to: URL(fileURLWithPath: full(name))) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: full(name)))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }
}
#endif
