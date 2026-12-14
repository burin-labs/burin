//
//  PrivateFileTransaction.swift
//  BurinCore
//
//  Crash-releasing, cross-process serialization for local files.
//  SQLite supplies the same lock contract on Swift platforms and in the Rust
//  TUI host without putting resource values in the coordinator.
//

import CSQLite
import Foundation

enum FileTransactionPermissions: Sendable, Equatable {
    case ownerOnly
    case inherited
}

final class FileTransaction: @unchecked Sendable {
    static let lockSuffix = ".lock.sqlite3"

    let url: URL
    private let permissions: FileTransactionPermissions
    private let waitMilliseconds: Int32

    init(
        resourceURL: URL,
        permissions: FileTransactionPermissions,
        waitMilliseconds: Int32
    ) {
        self.url = URL(fileURLWithPath: resourceURL.path + Self.lockSuffix)
        self.permissions = permissions
        self.waitMilliseconds = waitMilliseconds
    }

    convenience init(privateResourceURL resourceURL: URL) {
        self.init(resourceURL: resourceURL, permissions: .ownerOnly, waitMilliseconds: 120_000)
    }

    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try prepareCoordinator()
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            defer { if let database { sqlite3_close(database) } }
            throw failure(database)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, waitMilliseconds)
        try execute(database, "PRAGMA journal_mode=DELETE;")
        try execute(database, "BEGIN IMMEDIATE;")
        do {
            let value = try operation()
            try execute(database, "COMMIT;")
            return value
        } catch {
            try? execute(database, "ROLLBACK;")
            throw error
        }
    }

    private func prepareCoordinator() throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #if !os(Windows)
            if permissions == .ownerOnly {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: directory.path
                )
            }
            #endif
            do {
                try Data().write(to: url, options: .withoutOverwriting)
            } catch where FileManager.default.fileExists(atPath: url.path) {
                // A peer won the exclusive create. Both processes now lock the
                // same stable SQLite file below.
            }
            #if !os(Windows)
            if permissions == .ownerOnly {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: url.path
                )
            }
            #endif
        } catch let error as FileTransactionError {
            throw error
        } catch {
            throw FileTransactionError.unavailable(0)
        }
    }
}

enum FileTransactionError: Error {
    case unavailable(Int32)
}

private func execute(_ database: OpaquePointer, _ statement: String) throws {
    guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
        throw failure(database)
    }
}

private func failure(_ database: OpaquePointer?) -> FileTransactionError {
    .unavailable(database.map(sqlite3_extended_errcode) ?? 0)
}
