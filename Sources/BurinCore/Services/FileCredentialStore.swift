//
//  FileCredentialStore.swift
//  BurinCore
//
//  File credential store backing selected on Linux and Windows. Stores
//  entries as a flat JSON dictionary (account → value) at
//  $XDG_CONFIG_HOME/burin/credentials.json, falling back to
//  ~/.config/burin/credentials.json. The file is created with 0600
//  permissions — owner read/write only — matching the Keychain's
//  "user-scoped, process-independent" threat model.
//
//  This is deliberately minimal: no D-Bus, no libsecret, no GNOME
//  Keyring, no `pass` shell-out. Headless servers, containers, and CI
//  runners all work without additional dependencies, and env vars take
//  precedence via `CredentialService.effectiveValue` anyway — the file
//  is only ever touched when a credential is explicitly set at runtime.
//

import Foundation

internal final class FileCredentialStore: CredentialStoreBackend, @unchecked Sendable {

    private let filePath: String
    private let directory: String
    private let lock = NSLock()
    private let logger: BurinLogger
    private let transaction: FileTransaction

    init(logger: BurinLogger) {
        let base = BurinPlatformPaths.userConfigDirectory
        self.directory = base
        self.filePath = (base as NSString).appendingPathComponent("credentials.json")
        self.logger = logger
        self.transaction = FileTransaction(privateResourceURL: URL(fileURLWithPath: filePath))
    }

    init(fileURL: URL, logger: BurinLogger) {
        self.directory = fileURL.deletingLastPathComponent().path
        self.filePath = fileURL.path
        self.logger = logger
        self.transaction = FileTransaction(privateResourceURL: fileURL)
    }

    // MARK: - Public API

    func get(_ account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try transaction.withLock { try loadAll()[account] }
        } catch {
            logger.error("Failed to lock the credential store for reading")
            return nil
        }
    }

    func set(_ account: String, value: String) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try transaction.withLock {
                var all = try loadAll()
                all[account] = value
                try writeAll(all)
            }
        } catch {
            logger.error("Failed to update the credential store")
        }
    }

    func delete(_ account: String) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try transaction.withLock {
                var all = try loadAll()
                all.removeValue(forKey: account)
                try writeAll(all)
            }
        } catch {
            logger.error("Failed to update the credential store")
        }
    }

    func listAccounts() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try transaction.withLock { try loadAll().keys.sorted() }
        } catch {
            logger.error("Failed to lock the credential store for listing")
            return []
        }
    }

    // MARK: - Disk I/O

    private func loadAll() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: filePath) else { return [:] }
        let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            logger.error("Failed to decode the credential store; refusing to overwrite it")
            throw FileCredentialStoreError.invalidDocument
        }
    }

    private func writeAll(_ values: [String: String]) throws {
        try ensureDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(values)
        // The 0700 directory prevents access to the atomic staging file. The
        // completed replacement is tightened to 0600 before the transaction
        // lock is released, so readers observe either complete version.
        try data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
        try applySecurePermissions()
    }

    private func ensureDirectoryExists() throws {
        if !FileManager.default.fileExists(atPath: directory) {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        // Re-tighten to owner-only on every write so a pre-existing loose
        // directory (created before this store, or by another tool) is
        // secured, not just freshly created ones. Best-effort: a chmod hiccup
        // on an unusual filesystem must not fail the credential write.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory
        )
    }

    private func applySecurePermissions() throws {
        // Enforce owner-only read/write where POSIX permissions exist. On
        // Windows the credentials file remains inside the user's private
        // profile directory and the Rust projection uses the same boundary.
        #if !os(Windows)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: filePath
        )
        #endif
    }
}

private enum FileCredentialStoreError: Error {
    case invalidDocument
}
