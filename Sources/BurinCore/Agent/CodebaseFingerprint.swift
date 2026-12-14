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
        let burinDir = (try? BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot))
            ?? BurinGitignoreManager.projectBurinDirectory(projectRoot: projectRoot)
        let path = (burinDir as NSString).appendingPathComponent("fingerprint.md")
        try? fingerprint.write(toFile: path, atomically: true, encoding: .utf8)
    }

    public static func load(projectRoot: String) -> String? {
        let path = (projectRoot as NSString).appendingPathComponent(".burin/fingerprint.md")
        return try? String(contentsOfFile: path, encoding: .utf8)
    }
}
