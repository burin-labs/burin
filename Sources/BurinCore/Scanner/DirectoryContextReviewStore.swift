//
//  DirectoryContextReviewStore.swift
//  BurinCore
//
//  Local review state for code-anchored directory-context drift records.
//

import Foundation

public struct DirectoryContextReviewRecord: Codable, Equatable, Sendable {
    public var id: String
    public var disposition: String
    public var optedOut: Bool
    public var updatedAt: Date

    public init(
        id: String,
        disposition: String = "pending",
        optedOut: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.disposition = disposition
        self.optedOut = optedOut
        self.updatedAt = updatedAt
    }
}

public struct DirectoryContextReviewState: Codable, Equatable, Sendable {
    public var records: [DirectoryContextReviewRecord]

    public init(records: [DirectoryContextReviewRecord] = []) {
        self.records = records.sorted { $0.id < $1.id }
    }

    public func record(for id: String) -> DirectoryContextReviewRecord {
        records.first { $0.id == id } ?? DirectoryContextReviewRecord(id: id)
    }
}

public struct DirectoryContextReviewStore {
    public static let fileName = "review-state.json"

    private let projectRoot: String
    private let fileManager: FileManager

    public init(
        projectRoot: String,
        fileManager: FileManager = .default
    ) {
        self.projectRoot = (projectRoot as NSString).standardizingPath
        self.fileManager = fileManager
    }

    public var path: String {
        (projectRoot as NSString)
            .appendingPathComponent(".burin/context-digests/\(Self.fileName)")
    }

    public func load() -> DirectoryContextReviewState {
        guard let data = fileManager.contents(atPath: path) else {
            return DirectoryContextReviewState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(DirectoryContextReviewState.self, from: data)) ?? DirectoryContextReviewState()
    }

    public func save(_ state: DirectoryContextReviewState) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
    }

    public func mark(
        id: String,
        disposition: String,
        now: Date = Date()
    ) throws -> DirectoryContextReviewState {
        try update(id: id, now: now) { record in
            record.disposition = disposition
        }
    }

    public func setOptedOut(
        id: String,
        optedOut: Bool,
        now: Date = Date()
    ) throws -> DirectoryContextReviewState {
        try update(id: id, now: now) { record in
            record.optedOut = optedOut
        }
    }

    private func update(
        id: String,
        now: Date,
        mutate: (inout DirectoryContextReviewRecord) -> Void
    ) throws -> DirectoryContextReviewState {
        var state = load()
        if let index = state.records.firstIndex(where: { $0.id == id }) {
            mutate(&state.records[index])
            state.records[index].updatedAt = now
        } else {
            var record = DirectoryContextReviewRecord(id: id, updatedAt: now)
            mutate(&record)
            state.records.append(record)
        }
        state.records.sort { $0.id < $1.id }
        try save(state)
        return state
    }
}
