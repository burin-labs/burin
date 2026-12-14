//
//  HarnHostServer+EditPrimitives.swift
//  BurinCore
//
//  Workspace validation, append-only JSONL logging and cache invalidation.
//

import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

extension HarnHostServer {

    func handleWorkspaceValidateStructured(params: ACPValue) -> ACPValue {
        let args = params.objectValue ?? [:]
        let content = args["content"]?.stringValue ?? ""
        let kind = (args["kind"]?.stringValue ?? "").lowercased()
        guard !content.isEmpty else {
            return .object(["valid": .bool(true)])
        }
        guard let data = content.data(using: .utf8) else {
            return .object(["valid": .bool(false), "error": .string("Content is not valid UTF-8")])
        }

        switch kind {
        case "json", "jsonc":
            do {
                _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                return .object(["valid": .bool(true)])
            } catch {
                return .object(["valid": .bool(false), "message": .string(error.localizedDescription)])
            }
        case "plist":
            do {
                _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                return .object(["valid": .bool(true)])
            } catch {
                return .object(["valid": .bool(false), "message": .string(error.localizedDescription)])
            }
        case "xml":
            let parser = XMLParser(data: data)
            if parser.parse() {
                return .object(["valid": .bool(true)])
            }
            let description = parser.parserError?.localizedDescription ?? "XML parse failed"
            return .object(["valid": .bool(false), "message": .string(description)])
        case "yaml", "yml":
            for (index, line) in content.components(separatedBy: "\n").enumerated() {
                let indent = line.prefix { $0 == " " || $0 == "\t" }
                if indent.contains("\t") {
                    return .object([
                        "valid": .bool(false),
                        "message": .string("YAML: tab indentation at line \(index + 1)")
                    ])
                }
            }
            return .object(["valid": .bool(true)])
        default:
            return .object([
                "valid": .bool(false),
                "message": .string("unsupported structured kind: \(kind)")
            ])
        }
    }

    // MARK: - workspace.append_jsonl

    /// Append a single JSON-serializable record as a line to `path`. Used
    /// by the patch-diff learnings logger; failure to write is signalled
    /// via `success: false` but never throws, matching the opportunistic
    /// semantics the caller expects.
    func handleWorkspaceAppendJSONL(params: ACPValue) -> ACPValue {
        let rawPath = params.objectValue?["path"]?.stringValue ?? ""
        let record = params.objectValue?["record"] ?? params.objectValue?["data"] ?? .null
        guard !rawPath.isEmpty, case .object = record else {
            return .object(["success": .bool(false), "message": .string("missing path or record")])
        }
        let fullPath = Self.expandTildePath(rawPath, root: environment.projectRoot)
        let directory = (fullPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true
        )
        guard let jsonObject = record.jsonObject,
              let data = try? JSONSerialization.data(
            withJSONObject: jsonObject, options: [.sortedKeys]
        ), let jsonLine = String(data: data, encoding: .utf8) else {
            return .object(["success": .bool(false), "message": .string("failed to encode record")])
        }
        let line = jsonLine + "\n"
        let fileURL = URL(fileURLWithPath: fullPath)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            return .object(["success": .bool(true)])
        }
        do {
            try line.write(toFile: fullPath, atomically: true, encoding: .utf8)
            return .object(["success": .bool(true)])
        } catch {
            return .object([
                "success": .bool(false),
                "message": .string(error.localizedDescription)
            ])
        }
    }

    // MARK: - workspace.invalidate_caches

    /// Drop Swift-side read caches for `path` so a subsequent `read_text`
    /// reflects an out-of-band write. Harn's own caches are invalidated
    /// separately at the pipeline layer.
    func handleWorkspaceInvalidateCaches(params: ACPValue) -> ACPValue {
        guard let path = params.objectValue?["path"]?.stringValue,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .object([
                "success": .bool(false),
                "is_error": .bool(true),
                "message": .string("missing path")
            ])
        }
        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        InvalidationCascade.invalidateCaches(
            path: fullPath, projectRoot: environment.projectRoot
        )
        if let toolExec = environment.toolExecutor {
            toolExec.fileReadCache = toolExec.fileReadCache.filter {
                !$0.key.hasPrefix(fullPath)
            }
        }
        environment.notifyFilesChanged([fullPath])
        return .object(["success": .bool(true)])
    }

    // MARK: - helpers

    /// Expand a leading `~` to the user's home directory and resolve any
    /// other path relative to the project root. JSONL callers use `~`
    /// paths for learnings logs stored outside the workspace.
    static func expandTildePath(_ path: String, root: String) -> String {
        guard !path.isEmpty else { return root }
        if path.hasPrefix("~") {
            return (path as NSString).expandingTildeInPath
        }
        if path.hasPrefix("/") {
            return path
        }
        return resolvePath(path, root: root)
    }
}
