//
//  CodebaseFingerprint.swift
//  BurinCore
//
//  Product-owned persistence adapter for the Harn hostlib scanner's
//  deterministic fingerprint projection. Synthesis belongs to harn-hostlib.
//

import Foundation

public enum CodebaseFingerprint {
    public static func save(_ fingerprint: String, projectRoot: String) {
        try? ProjectHousekeeping.write(Data(fingerprint.utf8), to: ".burin/fingerprint.md", in: projectRoot)
    }

    public static func load(projectRoot: String) -> String? {
        let path = (projectRoot as NSString).appendingPathComponent(".burin/fingerprint.md")
        return try? String(contentsOfFile: path, encoding: .utf8)
    }
}
