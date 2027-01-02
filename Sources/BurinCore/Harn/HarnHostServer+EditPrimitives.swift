//
//  HarnHostServer+EditPrimitives.swift
//  BurinCore
//
//  Workspace validation and cache invalidation.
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

    // MARK: - workspace.keep_for_review

    func handleWorkspaceKeepForReview(params: ACPValue) -> ACPValue {
        guard let path = params.objectValue?["path"]?.stringValue,
              let written = params.objectValue?["written"]?.boolValue else {
            return .object(["success": .bool(false)])
        }
        environment.toolExecutor?.keepForReview(path, written: written)
        return .object(["success": .bool(true)])
    }
}
