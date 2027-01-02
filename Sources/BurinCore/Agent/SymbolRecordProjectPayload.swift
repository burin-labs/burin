//
//  SymbolRecordProjectPayload.swift
//  BurinCore
//
//  Shared project.* host payload formatting for symbol records.
//

extension SymbolRecord {
    func projectHostPayload() -> ACPValue {
        .object([
            "name": .string(name),
            "kind": .string(kind.rawValue),
            "file_path": .string(filePath),
            "line": .int(line),
            "signature": .string(signature),
            "container": .string(container ?? ""),
            "importance": .double(importanceScore),
            "ref_count": .int(referenceCount)
        ])
    }
}
