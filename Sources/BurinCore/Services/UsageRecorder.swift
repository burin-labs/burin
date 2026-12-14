//
//  UsageRecorder.swift
//  BurinCore
//
//  Persistent LLM-call telemetry shared between the TUI's `/usage` slash
//  command and the BurinApp Usage view. Append-only SQLite at
//  `~/.burin/usage.sqlite` so cross-session analytics outlive any single
//  TUI process (the Rust TUI's in-memory message store in
//  `crates/burin-tui/state/src/messages.rs` already covers per-session
//  spend).
//
//  We use SQLite through a tiny SwiftPM system-library shim to avoid
//  pulling in a new dependency. The schema is intentionally minimal —
//  one row per LLM call — and we never delete rows.
//

import Foundation
import CSQLite

public struct UsageRecord: Sendable, Equatable, Codable {
    public let id: String
    public let sessionId: String
    public let projectRoot: String
    public let provider: String
    public let model: String
    public let startedAtMs: Int64
    public let completedAtMs: Int64
    public let firstTokenAtMs: Int64?
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let costUsd: Double
    public let traceId: String?

    public init(
        id: String = UUID().uuidString,
        sessionId: String,
        projectRoot: String,
        provider: String,
        model: String,
        startedAtMs: Int64,
        completedAtMs: Int64,
        firstTokenAtMs: Int64?,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int,
        costUsd: Double,
        traceId: String?
    ) {
        self.id = id
        self.sessionId = sessionId
        self.projectRoot = projectRoot
        self.provider = provider
        self.model = model
        self.startedAtMs = startedAtMs
        self.completedAtMs = completedAtMs
        self.firstTokenAtMs = firstTokenAtMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.costUsd = costUsd
        self.traceId = traceId
    }

    public var durationMs: Int64 { max(0, completedAtMs - startedAtMs) }
    public var ttftMs: Int64? {
        guard let first = firstTokenAtMs else {
            return nil
        }
        return max(0, first - startedAtMs)
    }
}

public struct UsageSummaryRow: Sendable, Equatable {
    public let model: String
    public let provider: String
    public let calls: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let costUsd: Double
    public let p50TtftMs: Double?
    public let p95TtftMs: Double?
}

public enum UsageWindow: String, Sendable {
    case last24h = "24h"
    case last7d = "7d"
    case last30d = "30d"
    case all = "all"

    public var lookbackMs: Int64? {
        switch self {
        case .last24h: return 24 * 3_600_000
        case .last7d: return 7 * 24 * 3_600_000
        case .last30d: return 30 * 24 * 3_600_000
        case .all: return nil
        }
    }
}

public enum UsageRecorderError: Error {
    case openFailed(String)
    case execFailed(String)
    case invalidInput(String)
}

public struct FileBlurbBudgetReservation: Sendable {
    public let id: String
    public let projectRoot: String
    public let reservedUSD: Double

    fileprivate init(id: String, projectRoot: String, reservedUSD: Double) {
        self.id = id
        self.projectRoot = projectRoot
        self.reservedUSD = reservedUSD
    }
}

public final class UsageRecorder: @unchecked Sendable {

    public static func defaultBurinHome() -> URL {
        return URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true)
    }

    public static let shared: UsageRecorder = {
        let path = defaultBurinHome().appendingPathComponent("usage.sqlite")
        if let onDisk = try? UsageRecorder(path: path) {
            return onDisk
        }
        // Persistence failed (read-only fs etc.). Fall back to in-memory so
        // callers never crash. `:memory:` open does not realistically fail;
        // if it does the host process can't allocate any SQLite handle and
        // there's nothing meaningful to do but trap.
        guard let inMemory = try? UsageRecorder(path: nil) else {
            fatalError("UsageRecorder: cannot allocate any SQLite handle")
        }
        return inMemory
    }()

    private var db: OpaquePointer?
    private let lock = NSLock()
    private let isPersistent: Bool

    public init(path: URL?) throws {
        isPersistent = path != nil
        let fm = FileManager.default
        if let path = path {
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            let result = sqlite3_open(path.path, &db)
            if result != SQLITE_OK {
                throw UsageRecorderError.openFailed(String(cString: sqlite3_errmsg(db)))
            }
            // Multi-session hardening: this DB lives at the shared
            // ~/.burin/usage.sqlite, so several Burin sessions on one machine
            // write to it concurrently. The `lock` above is process-local and
            // does nothing across processes. Set busy_timeout BEFORE switching
            // to WAL so the journal-mode promotion waits out a transient
            // SQLITE_BUSY from another session instead of failing fast. WAL
            // then lets one writer and many readers proceed concurrently;
            // busy_timeout absorbs the brief writer-vs-writer overlap so a
            // second session's `record()` no longer throws "database is locked"
            // and silently drops the usage row. (`:memory:` skips this — WAL is
            // meaningless there.)
            try exec("PRAGMA busy_timeout=5000;")
            try exec("PRAGMA journal_mode=WAL;")
            try exec("PRAGMA synchronous=NORMAL;")
        } else {
            let result = sqlite3_open(":memory:", &db)
            if result != SQLITE_OK {
                throw UsageRecorderError.openFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
        try exec("""
        CREATE TABLE IF NOT EXISTS llm_calls (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          project_root TEXT NOT NULL,
          provider TEXT NOT NULL,
          model TEXT NOT NULL,
          started_at_ms INTEGER NOT NULL,
          completed_at_ms INTEGER NOT NULL,
          first_token_at_ms INTEGER,
          input_tokens INTEGER NOT NULL,
          output_tokens INTEGER NOT NULL,
          cache_read_tokens INTEGER NOT NULL,
          cache_write_tokens INTEGER NOT NULL,
          cost_usd REAL NOT NULL,
          trace_id TEXT
        );
        """)
        try exec("CREATE INDEX IF NOT EXISTS llm_calls_session ON llm_calls(session_id);")
        try exec("CREATE INDEX IF NOT EXISTS llm_calls_started ON llm_calls(started_at_ms);")
        try exec("""
        CREATE TABLE IF NOT EXISTS file_blurb_budget_reservations (
          id TEXT PRIMARY KEY,
          project_root TEXT NOT NULL,
          day_start_ms INTEGER NOT NULL,
          reserved_usd REAL NOT NULL
        );
        """)
        try exec("CREATE INDEX IF NOT EXISTS file_blurb_budget_day ON file_blurb_budget_reservations(project_root, day_start_ms);")
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    public func record(_ entry: UsageRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT OR REPLACE INTO llm_calls (
          id, session_id, project_root, provider, model,
          started_at_ms, completed_at_ms, first_token_at_ms,
          input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
          cost_usd, trace_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, entry.id, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, entry.sessionId, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, entry.projectRoot, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, entry.provider, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 5, entry.model, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 6, entry.startedAtMs)
        sqlite3_bind_int64(stmt, 7, entry.completedAtMs)
        if let first = entry.firstTokenAtMs {
            sqlite3_bind_int64(stmt, 8, first)
        } else {
            sqlite3_bind_null(stmt, 8)
        }
        // 64-bit binds: the columns are INTEGER (64-bit) and the percentile
        // path already reads them as int64. `Int32(_:)` also *traps* on
        // overflow, so a single call over ~2.1B tokens would crash the writer.
        sqlite3_bind_int64(stmt, 9, Int64(entry.inputTokens))
        sqlite3_bind_int64(stmt, 10, Int64(entry.outputTokens))
        sqlite3_bind_int64(stmt, 11, Int64(entry.cacheReadTokens))
        sqlite3_bind_int64(stmt, 12, Int64(entry.cacheWriteTokens))
        sqlite3_bind_double(stmt, 13, entry.costUsd)
        if let trace = entry.traceId {
            sqlite3_bind_text(stmt, 14, trace, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, 14)
        }
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Atomically reserve today's remaining cloud allowance across IDE processes.
    /// An interrupted or unpriced call keeps its reservation, so absence of a
    /// reliable usage receipt can never read as unused budget.
    public func reserveFileBlurbBudget(
        projectRoot: String,
        dailyCapUSD: Double,
        now: Date = Date()
    ) throws -> FileBlurbBudgetReservation? {
        guard isPersistent else {
            throw UsageRecorderError.openFailed("persistent usage store is unavailable")
        }
        guard dailyCapUSD.isFinite, dailyCapUSD > 0 else { return nil }
        let dayStartMs = Int64(floor(now.timeIntervalSince1970 / 86_400) * 86_400_000)
        lock.lock()
        defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { try? exec("ROLLBACK;") } }

        let spent = try fileBlurbSum(
            "SELECT COALESCE(SUM(cost_usd), 0) FROM llm_calls WHERE session_id = 'file-blurbs' AND project_root = ? AND started_at_ms >= ? AND started_at_ms < ?",
            projectRoot: projectRoot,
            dayStartMs: dayStartMs,
            includeDayEnd: true
        )
        let reserved = try fileBlurbSum(
            "SELECT COALESCE(SUM(reserved_usd), 0) FROM file_blurb_budget_reservations WHERE project_root = ? AND day_start_ms = ?",
            projectRoot: projectRoot,
            dayStartMs: dayStartMs,
            includeDayEnd: false
        )
        let remaining = max(0, dailyCapUSD - spent - reserved)
        guard remaining > 0.000001 else {
            try exec("COMMIT;")
            committed = true
            return nil
        }

        let id = UUID().uuidString
        let sql = "INSERT INTO file_blurb_budget_reservations(id, project_root, day_start_ms, reserved_usd) VALUES (?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, projectRoot, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 3, dayStartMs)
        sqlite3_bind_double(stmt, 4, remaining)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        try exec("COMMIT;")
        committed = true
        return FileBlurbBudgetReservation(id: id, projectRoot: projectRoot, reservedUSD: remaining)
    }

    /// Record actual metered spend in the shared usage surface, then release
    /// the allowance only when Harn priced every provider attempt.
    public func finishFileBlurbBudget(
        _ reservation: FileBlurbBudgetReservation,
        usage: UsageRecord,
        accountingComplete: Bool
    ) throws {
        guard usage.sessionId == "file-blurbs", usage.projectRoot == reservation.projectRoot,
              usage.costUsd.isFinite, usage.costUsd >= 0 else {
            throw UsageRecorderError.invalidInput("file blurb usage does not match its reservation")
        }
        try record(usage)
        guard accountingComplete, usage.costUsd <= reservation.reservedUSD + 0.000001 else { return }
        try releaseFileBlurbBudget(reservation)
    }

    /// Only call when no provider request was dispatched. An uncertain run
    /// keeps the reservation until the next UTC day.
    public func releaseFileBlurbBudget(_ reservation: FileBlurbBudgetReservation) throws {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM file_blurb_budget_reservations WHERE id = ? AND project_root = ?", -1, &stmt, nil) == SQLITE_OK else {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, reservation.id, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, reservation.projectRoot, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func summary(window: UsageWindow = .last7d) throws -> [UsageSummaryRow] {
        lock.lock()
        defer { lock.unlock() }
        var clause = ""
        if let lookback = window.lookbackMs {
            let cutoff = currentEpochMs() - lookback
            clause = "WHERE started_at_ms >= \(cutoff)"
        }
        let sql = """
        SELECT
          model,
          provider,
          COUNT(*) AS calls,
          COALESCE(SUM(input_tokens), 0),
          COALESCE(SUM(output_tokens), 0),
          COALESCE(SUM(cache_read_tokens), 0),
          COALESCE(SUM(cache_write_tokens), 0),
          COALESCE(SUM(cost_usd), 0)
        FROM llm_calls
        \(clause)
        GROUP BY model, provider
        ORDER BY calls DESC;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [UsageSummaryRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let model = String(cString: sqlite3_column_text(stmt, 0))
            let provider = String(cString: sqlite3_column_text(stmt, 1))
            let calls = Int(sqlite3_column_int(stmt, 2))
            // SUM aggregates are 64-bit; `sqlite3_column_int` truncates a sum
            // over 2^31-1 to its low 32 bits. Match the int64 schema + the
            // percentile read path.
            let inputTokens = Int(sqlite3_column_int64(stmt, 3))
            let outputTokens = Int(sqlite3_column_int64(stmt, 4))
            let cacheRead = Int(sqlite3_column_int64(stmt, 5))
            let cacheWrite = Int(sqlite3_column_int64(stmt, 6))
            let cost = sqlite3_column_double(stmt, 7)
            let (p50, p95) = try ttftPercentilesUnlocked(model: model, provider: provider, window: window)
            rows.append(
                UsageSummaryRow(
                    model: model,
                    provider: provider,
                    calls: calls,
                    inputTokens: inputTokens,
                    outputTokens: outputTokens,
                    cacheReadTokens: cacheRead,
                    cacheWriteTokens: cacheWrite,
                    costUsd: cost,
                    p50TtftMs: p50,
                    p95TtftMs: p95
                )
            )
        }
        return rows
    }

    public func totalCost(window: UsageWindow) throws -> Double {
        try summary(window: window).reduce(0.0) { $0 + $1.costUsd }
    }

    // MARK: - Internals

    private func fileBlurbSum(
        _ sql: String,
        projectRoot: String,
        dayStartMs: Int64,
        includeDayEnd: Bool
    ) throws -> Double {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectRoot, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 2, dayStartMs)
        if includeDayEnd { sqlite3_bind_int64(stmt, 3, dayStartMs + 86_400_000) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw UsageRecorderError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_column_double(stmt, 0)
    }

    private func ttftPercentilesUnlocked(
        model: String,
        provider: String,
        window: UsageWindow
    ) throws -> (Double?, Double?) {
        var clause = "model = ? AND provider = ? AND first_token_at_ms IS NOT NULL"
        if let lookback = window.lookbackMs {
            let cutoff = currentEpochMs() - lookback
            clause += " AND started_at_ms >= \(cutoff)"
        }
        let sql = "SELECT (first_token_at_ms - started_at_ms) AS ttft FROM llm_calls WHERE \(clause) ORDER BY ttft ASC;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            return (nil, nil)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, model, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, provider, -1, sqliteTransient)
        var samples: [Double] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            samples.append(Double(sqlite3_column_int64(stmt, 0)))
        }
        guard !samples.isEmpty else {
            return (nil, nil)
        }
        let p50Index = Int(Double(samples.count - 1) * 0.5)
        let p95Index = Int(Double(samples.count - 1) * 0.95)
        return (samples[p50Index], samples[p95Index])
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw UsageRecorderError.execFailed(message)
        }
    }

    private func currentEpochMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

// SQLITE_TRANSIENT is the documented sentinel for "make a copy of this
// bound value because Swift owns the memory". It's declared as a C macro
// so we materialize the right bit pattern by hand.
private let sqliteTransient = unsafeBitCast(
    OpaquePointer(bitPattern: -1),
    to: sqlite3_destructor_type.self
)
