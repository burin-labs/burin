//
//  HarnHostServer+ProjectContext.swift
//  BurinCore
//
//  Project-context helpers used by typed host capabilities.
//  Enrichment target detection moved to lib/host/enrichment-strategy.harn.
//

import Foundation

extension HarnHostServer {
    func handleGetPrereadFiles() -> ACPValue {
        let files = context.preReadFiles
        return .object(files.mapValues { .string($0) })
    }

    func handleParallelRead(_ args: [ACPValue]) -> ACPValue {
        guard let paths = args.first?.arrayValue else { return .object([:]) }
        let traceBuiltins = ProcessInfo.processInfo.environment["BURIN_TRACE_HARN_BUILTINS"] == "1"
        func trace(_ message: String) {
            if traceBuiltins { writeToStandardError("[parallel_read] \(message)\n") }
        }
        var results: [String: ACPValue] = [:]
        for pathVal in paths {
            guard let path = pathVal.stringValue else { continue }
            let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
            if let error = validateWorkspaceReadPath(fullPath) {
                trace("skip denied path=\(path) error=\(error)")
                continue
            }
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory) else {
                trace("skip missing path=\(path)")
                continue
            }
            if isDirectory.boolValue {
                trace("skip directory path=\(path)")
                continue
            }
            guard
                let attrs = try? FileManager.default.attributesOfItem(atPath: fullPath),
                let itemType = attrs[.type] as? FileAttributeType,
                itemType == .typeRegular
            else {
                trace("skip non-regular path=\(path)")
                continue
            }
            trace("read start path=\(path)")
            if let content = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                trace("read done path=\(path) bytes=\(content.utf8.count)")
                results[path] = .string(content)
                context.setPreReadFile(path, content: content)
            } else {
                trace("skip unreadable utf8 path=\(path)")
            }
        }
        return .object(results)
    }

    func handleCacheFile(_ args: [ACPValue]) -> ACPValue {
        guard args.count >= 2 else { return .null }
        let path = args[0].stringValue ?? ""
        let content = args[1].stringValue ?? ""
        context.setPreReadFile(path, content: content)
        return .null
    }
}
