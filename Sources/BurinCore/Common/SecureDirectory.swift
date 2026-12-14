// SecureDirectory.swift
//
// Shared helper for creating owner-only (0700) directories used by the local
// trust stores. Previously copy-pasted verbatim into each store.

import Foundation

public enum SecureDirectory {
    /// Ensures `directory` exists with owner-only (0700) permissions. Creates
    /// it (with intermediate directories) when missing, and re-tightens the
    /// permissions on a pre-existing directory so a loosely-permissioned path
    /// from another tool is secured.
    public static func ensure(at directory: String) throws {
        if !FileManager.default.fileExists(atPath: directory) {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory
            )
        }
    }
}
