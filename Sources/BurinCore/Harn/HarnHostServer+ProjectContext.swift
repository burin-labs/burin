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

    func handleCacheFile(_ args: [ACPValue]) -> ACPValue {
        guard args.count >= 2 else { return .null }
        let path = args[0].stringValue ?? ""
        let content = args[1].stringValue ?? ""
        context.setPreReadFile(path, content: content)
        return .null
    }
}
