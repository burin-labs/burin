//
//  HarnGuidanceResolution.swift
//  BurinCore
//
//  The guidance files a context-assembly receipt reports, decoded from a
//  typed checkpoint for the session-open notice.
//

import Foundation

/// Ordered guidance from the prompt assembly that actually reached the model.
public struct HarnGuidanceResolution: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        public let path: String
        public let scope: String
        public let delivered: Bool
        public let truncated: Bool
    }

    public let found: Int
    public let files: [File]

    public var loaded: Int { files.filter(\.delivered).count }
    public var omitted: Int { max(0, found - loaded) }

    init?(checkpoint: [String: ACPValue]) {
        guard checkpoint["schema"]?.stringValue == "burin.context_assembly_receipt.v1",
              let found = checkpoint["guidance_files_found"]?.intValue,
              found >= 0,
              let rawFiles = checkpoint["guidance_files"]?.arrayValue
        else { return nil }
        let files = rawFiles.compactMap { value -> File? in
            guard let row = value.objectValue,
                  let path = row["path"]?.stringValue,
                  let delivered = row["delivered"]?.boolValue,
                  let truncated = row["truncated"]?.boolValue
            else { return nil }
            return File(
                path: path,
                scope: row["scope"]?.stringValue ?? "workspace",
                delivered: delivered,
                truncated: truncated
            )
        }
        guard files.count == rawFiles.count, found == files.count else { return nil }
        self.found = found
        self.files = files
    }
}
