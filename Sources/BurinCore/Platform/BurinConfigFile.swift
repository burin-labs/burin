//
//  BurinConfigFile.swift
//  BurinCore
//
//  Cross-process transaction boundary for the shared ~/.burin/config.json.
//

import Foundation
import CBurinConfigFile

public enum BurinConfigFileError: Error, LocalizedError {
    case createDirectory(path: String, detail: String)
    case acquireLock(path: String, code: UInt32)
    case readRoot(path: String, detail: String)
    case invalidRoot(path: String, detail: String)
    case invalidSubtree(path: String, detail: String)
    case encode(path: String, detail: String)
    case writeTemp(path: String, detail: String)
    case replace(path: String, code: UInt32)

    public var errorDescription: String? {
        switch self {
        case .createDirectory(let path, let detail):
            return "could not create config directory for \(path): \(detail)"
        case .acquireLock(let path, let code):
            return "could not acquire config lock \(path) (OS error \(code))"
        case .readRoot(let path, let detail):
            return "could not read config \(path): \(detail)"
        case .invalidRoot(let path, let detail):
            return "invalid config root \(path): \(detail)"
        case .invalidSubtree(let path, let detail):
            return "invalid config subtree in \(path): \(detail)"
        case .encode(let path, let detail):
            return "could not encode config \(path): \(detail)"
        case .writeTemp(let path, let detail):
            return "could not write config temp \(path): \(detail)"
        case .replace(let path, let code):
            return "could not atomically replace config \(path) (OS error \(code))"
        }
    }
}

enum BurinConfigFile {
    typealias AtomicReplace = (_ source: String, _ destination: String) throws -> Void

    static func read<Value: Decodable>(
        path: String,
        keyPath: [String],
        defaultValue: @autoclosure () -> Value
    ) throws -> Value {
        guard !keyPath.isEmpty else {
            throw BurinConfigFileError.invalidSubtree(path: path, detail: "config subtree path must not be empty")
        }
        let root = try readRoot(path: path)
        guard let stored = try subtree(in: root, keyPath: keyPath, path: path) else { return defaultValue() }
        return try decode(stored, as: Value.self, path: path)
    }

    static func lockPath(for path: String) -> String {
        path + ".lock"
    }

    static func update<Value: Codable>(
        path: String,
        keyPath: [String],
        defaultValue: @autoclosure () -> Value,
        atomicReplace: AtomicReplace = replaceAtomically,
        _ mutate: (inout Value) -> Void
    ) throws -> Value {
        guard !keyPath.isEmpty else {
            throw BurinConfigFileError.invalidSubtree(
                path: path,
                detail: "config subtree path must not be empty"
            )
        }
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw BurinConfigFileError.createDirectory(
                path: path,
                detail: error.localizedDescription
            )
        }

        let lockPath = lockPath(for: path)
        var lockError: UInt32 = 0
        let lock = lockPath.withCString { pointer in
            burin_config_file_lock_acquire(pointer, &lockError)
        }
        guard let lock else {
            throw BurinConfigFileError.acquireLock(path: lockPath, code: lockError)
        }
        defer { burin_config_file_lock_release(lock) }

        var root = try readRoot(path: path)
        let stored = try subtree(in: root, keyPath: keyPath, path: path)
        var value: Value
        if let stored {
            value = try decode(stored, as: Value.self, path: path)
        } else {
            value = defaultValue()
        }
        let before = try encodeJSONObject(value, path: path)
        mutate(&value)
        let after = try encodeJSONObject(value, path: path)
        let merged = applyingTypedDelta(
            to: stored ?? emptyContainer(like: before),
            before: before,
            after: after
        )
        root = try inserting(merged, in: root, keyPath: ArraySlice(keyPath), path: path)

        let body: Data
        do {
            body = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys]
            ) + Data("\n".utf8)
        } catch {
            throw BurinConfigFileError.encode(path: path, detail: error.localizedDescription)
        }
        try writeAtomic(body, path: path, atomicReplace: atomicReplace)
        return value
    }

    private static func decode<Value: Decodable>(
        _ stored: Any,
        as type: Value.Type,
        path: String
    ) throws -> Value {
        do {
            let data = try JSONSerialization.data(
                withJSONObject: stored,
                options: [.fragmentsAllowed]
            )
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw BurinConfigFileError.invalidSubtree(
                path: path,
                detail: error.localizedDescription
            )
        }
    }

    private static func encodeJSONObject<Value: Encodable>(
        _ value: Value,
        path: String
    ) throws -> Any {
        do {
            let data = try JSONEncoder().encode(value)
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw BurinConfigFileError.encode(path: path, detail: error.localizedDescription)
        }
    }

    private static func emptyContainer(like value: Any) -> Any {
        if value is [String: Any] { return [String: Any]() }
        if value is [Any] { return [Any]() }
        return value
    }

    /// Overlay every known typed field onto the original raw JSON while
    /// preserving unknown fields owned by newer versions of another client.
    private static func applyingTypedDelta(to raw: Any, before: Any, after: Any) -> Any {
        if let before = before as? [String: Any], let after = after as? [String: Any] {
            var merged = raw as? [String: Any] ?? [:]
            for (key, beforeValue) in before {
                if let afterValue = after[key] {
                    if let rawValue = merged[key] {
                        merged[key] = applyingTypedDelta(
                            to: rawValue,
                            before: beforeValue,
                            after: afterValue
                        )
                    } else {
                        merged[key] = afterValue
                    }
                } else {
                    merged.removeValue(forKey: key)
                }
            }
            for (key, afterValue) in after where before[key] == nil {
                merged[key] = afterValue
            }
            return merged
        }
        if let before = before as? [Any], let after = after as? [Any], var merged = raw as? [Any] {
            guard merged.count == before.count else { return after }
            if before.count == after.count {
                for index in before.indices {
                    merged[index] = applyingTypedDelta(
                        to: merged[index],
                        before: before[index],
                        after: after[index]
                    )
                }
                return merged
            }
            let prefix = commonPrefixLength(before, after)
            let suffix = commonSuffixLength(before, after, excludingPrefix: prefix)
            let changed = Array(after[prefix..<(after.count - suffix)])
            let preservedPrefix = (0..<prefix).map { index in
                applyingTypedDelta(to: merged[index], before: before[index], after: after[index])
            }
            let preservedSuffix = (0..<suffix).reversed().map { offset in
                let beforeIndex = before.count - offset - 1
                let afterIndex = after.count - offset - 1
                return applyingTypedDelta(
                    to: merged[beforeIndex],
                    before: before[beforeIndex],
                    after: after[afterIndex]
                )
            }
            return preservedPrefix + changed + preservedSuffix
        }
        return jsonValuesEqual(before, after) ? raw : after
    }

    private static func commonPrefixLength(_ lhs: [Any], _ rhs: [Any]) -> Int {
        var count = 0
        while count < min(lhs.count, rhs.count), jsonValuesEqual(lhs[count], rhs[count]) {
            count += 1
        }
        return count
    }

    private static func commonSuffixLength(
        _ lhs: [Any],
        _ rhs: [Any],
        excludingPrefix prefix: Int
    ) -> Int {
        var count = 0
        while
            count < lhs.count - prefix,
            count < rhs.count - prefix,
            jsonValuesEqual(lhs[lhs.count - count - 1], rhs[rhs.count - count - 1]) {
            count += 1
        }
        return count
    }

    private static func jsonValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed]
        guard
            let lhs = try? JSONSerialization.data(withJSONObject: lhs, options: options),
            let rhs = try? JSONSerialization.data(withJSONObject: rhs, options: options)
        else { return false }
        return lhs == rhs
    }

    private static func readRoot(path: String) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw BurinConfigFileError.readRoot(path: path, detail: error.localizedDescription)
        }
        do {
            let object = try JSONSerialization.jsonObject(with: data)
            guard let root = object as? [String: Any] else {
                throw BurinConfigFileError.invalidRoot(path: path, detail: "root must be a JSON object")
            }
            return root
        } catch let error as BurinConfigFileError {
            throw error
        } catch {
            throw BurinConfigFileError.invalidRoot(path: path, detail: error.localizedDescription)
        }
    }

    private static func subtree(
        in root: [String: Any],
        keyPath: [String],
        path: String
    ) throws -> Any? {
        var current = root
        for key in keyPath.dropLast() {
            guard let stored = current[key] else { return nil }
            guard let object = stored as? [String: Any] else {
                throw BurinConfigFileError.invalidSubtree(
                    path: path,
                    detail: "intermediate key \(key) must be an object"
                )
            }
            current = object
        }
        return current[keyPath[keyPath.count - 1]]
    }

    private static func inserting(
        _ value: Any,
        in root: [String: Any],
        keyPath: ArraySlice<String>,
        path: String
    ) throws -> [String: Any] {
        var root = root
        let key = keyPath.first!
        if keyPath.count == 1 {
            root[key] = value
            return root
        }
        let child: [String: Any]
        if let stored = root[key] {
            guard let object = stored as? [String: Any] else {
                throw BurinConfigFileError.invalidSubtree(
                    path: path,
                    detail: "intermediate key \(key) must be an object"
                )
            }
            child = object
        } else {
            child = [:]
        }
        root[key] = try inserting(value, in: child, keyPath: keyPath.dropFirst(), path: path)
        return root
    }

    private static func writeAtomic(
        _ body: Data,
        path: String,
        atomicReplace: AtomicReplace
    ) throws {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let tempPath = (directory as NSString).appendingPathComponent(
            ".\(name).tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        )
        #if !os(Windows)
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let permissions = (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        #endif
        var replaced = false
        defer {
            if !replaced {
                try? FileManager.default.removeItem(atPath: tempPath)
            }
        }
        do {
            #if !os(Windows)
            let created = FileManager.default.createFile(
                atPath: tempPath,
                contents: nil,
                attributes: [.posixPermissions: permissions]
            )
            #else
            let created = FileManager.default.createFile(atPath: tempPath, contents: nil)
            #endif
            guard created else {
                throw CocoaError(.fileWriteFileExists)
            }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: tempPath))
            defer { try? handle.close() }
            try handle.write(contentsOf: body)
            try handle.synchronize()
        } catch {
            throw BurinConfigFileError.writeTemp(
                path: tempPath,
                detail: error.localizedDescription
            )
        }
        try atomicReplace(tempPath, path)
        replaced = true
    }

    private static func replaceAtomically(source: String, destination: String) throws {
        let code = source.withCString { sourcePointer in
            destination.withCString { destinationPointer in
                burin_config_file_atomic_replace(sourcePointer, destinationPointer)
            }
        }
        guard code == 0 else {
            throw BurinConfigFileError.replace(path: destination, code: code)
        }
    }
}
