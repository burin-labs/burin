//
//  HarnpackTrustStore.swift
//  BurinCore
//
//  Per-user trust store for `.harnpack` signature key ids.
//  Persisted at
//  `~/.burin/harnpack-trust.json` with 0600 permissions — matching
//  the credential-store threat model in
//  `Sources/BurinCore/Services/FileCredentialStore.swift`.
//
//  Shared between the IDE and the TUI: both surfaces write to the
//  same path so a user who trusts a key in one place doesn't re-
//  prompt in the other. The Rust TUI mirrors this store and uses the
//  identical on-disk schema.
//
//  Schema (version 1):
//
//      {
//        "version": 1,
//        "entries": [
//          {
//            "keyId":         "ed25519:...",
//            "fingerprint":   "sha256:..." | null,
//            "firstSeenAt":   "<ISO-8601>",
//            "lastUsedAt":    "<ISO-8601>",
//            "allowUnsigned": false,
//            "bundleId":      "<id>" | null
//          }
//        ]
//      }
//

import Foundation

public struct HarnpackTrustEntry: Codable, Sendable, Equatable {
    public let keyId: String
    public let fingerprint: String?
    public let firstSeenAt: String
    public var lastUsedAt: String
    public var allowUnsigned: Bool
    public var bundleId: String?
    /// Publisher identity bound to this signer (e.g. "burin-labs" for the
    /// first party, or a publisher display id for third parties). Unifies the
    /// signer record with extension provenance so a single trust registry backs
    /// both `.harnpack` import and the extension marketplace. Optional →
    /// backward-compatible with trust files written before this field existed.
    public var publisherId: String?

    public init(
        keyId: String,
        fingerprint: String?,
        firstSeenAt: String,
        lastUsedAt: String,
        allowUnsigned: Bool,
        bundleId: String?,
        publisherId: String? = nil
    ) {
        self.keyId = keyId
        self.fingerprint = fingerprint
        self.firstSeenAt = firstSeenAt
        self.lastUsedAt = lastUsedAt
        self.allowUnsigned = allowUnsigned
        self.bundleId = bundleId
        self.publisherId = publisherId
    }
}

private struct HarnpackTrustFile: Codable {
    let version: Int
    var entries: [HarnpackTrustEntry]
}

public final class HarnpackTrustStore: @unchecked Sendable {
    public typealias DateProvider = @Sendable () -> Date

    /// Prefix for synthetic key ids that record a per-bundle "allow
    /// unsigned bundles" override. The bundle id is appended after the
    /// prefix so each pack carries its own decision. The legacy global
    /// `__unsigned__` entry (no bundle id) was deliberately removed: a
    /// single click would otherwise approve every unsigned bundle the
    /// user ever sees (F8).
    public static let unsignedKeyIdPrefix = "__unsigned__:"

    /// Default location: `<Burin user state>/harnpack-trust.json`; the file's
    /// POSIX bits are clamped to 0600.
    public static func defaultFilePath() -> String {
        BurinPlatformPaths.burinFile("harnpack-trust.json")
    }

    private let filePath: String
    private let directory: String
    private let now: DateProvider
    private let lock = NSLock()
    private let logger: BurinLogger

    public init(
        filePath: String? = nil,
        logger: BurinLogger? = nil,
        now: @escaping DateProvider = Date.init
    ) {
        let resolved = filePath ?? Self.defaultFilePath()
        self.filePath = resolved
        self.directory = (resolved as NSString).deletingLastPathComponent
        self.now = now
        self.logger = logger ?? BurinLogger(subsystem: "burincode", category: "harnpack-trust")
    }

    public var path: String { filePath }

    public func get(keyId: String) -> HarnpackTrustEntry? {
        lock.lock()
        defer { lock.unlock() }
        return loadAll().entries.first(where: { $0.keyId == keyId })
    }

    /// F8 mitigation: scope the unsigned-bundle override per-bundle-id.
    /// The previous implementation returned true whenever ANY
    /// `__unsigned__` entry existed, which meant clicking "Allow and
    /// remember" once on bundle A silently approved every future
    /// unsigned bundle. With per-bundle keys, every new bundle id must
    /// be confirmed once on its own.
    public func isUnsignedAllowed(bundleId: String?) -> Bool {
        guard let bundleId = Self.normalizedBundleId(bundleId) else {
            return false
        }
        return get(keyId: Self.unsignedKeyId(forBundleId: bundleId))?.allowUnsigned == true
    }

    /// Build the synthetic key id for a per-bundle unsigned override.
    public static func unsignedKeyId(forBundleId bundleId: String) -> String {
        "\(unsignedKeyIdPrefix)\(bundleId)"
    }

    private static func normalizedBundleId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func listAll() -> [HarnpackTrustEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadAll().entries
    }

    /// Persist or refresh a trust entry. Preserves `firstSeenAt` when
    /// the key already exists; updates `lastUsedAt`, `fingerprint`,
    /// and `bundleId` from the supplied values.
    @discardableResult
    public func trust(
        keyId: String,
        fingerprint: String?,
        bundleId: String?,
        allowUnsigned: Bool? = nil
    ) -> HarnpackTrustEntry {
        lock.lock()
        defer { lock.unlock() }
        var file = loadAll()
        let now = isoNow()
        if let index = file.entries.firstIndex(where: { $0.keyId == keyId }) {
            var existing = file.entries[index]
            existing.lastUsedAt = now
            if let fingerprint { existing = HarnpackTrustEntry(
                keyId: existing.keyId,
                fingerprint: fingerprint,
                firstSeenAt: existing.firstSeenAt,
                lastUsedAt: now,
                allowUnsigned: allowUnsigned ?? existing.allowUnsigned,
                bundleId: bundleId ?? existing.bundleId
            ) } else {
                existing = HarnpackTrustEntry(
                    keyId: existing.keyId,
                    fingerprint: existing.fingerprint,
                    firstSeenAt: existing.firstSeenAt,
                    lastUsedAt: now,
                    allowUnsigned: allowUnsigned ?? existing.allowUnsigned,
                    bundleId: bundleId ?? existing.bundleId
                )
            }
            file.entries[index] = existing
            writeAll(file)
            return existing
        }
        let entry = HarnpackTrustEntry(
            keyId: keyId,
            fingerprint: fingerprint,
            firstSeenAt: now,
            lastUsedAt: now,
            allowUnsigned: allowUnsigned ?? false,
            bundleId: bundleId
        )
        file.entries.append(entry)
        writeAll(file)
        return entry
    }

    /// One-shot "the user explicitly OK'd THIS unsigned bundle"
    /// override. Scoped per-bundle-id so approving one pack never
    /// auto-approves another (F8). Returns nil if the bundle id is
    /// missing/empty — without a stable bundle id we can't safely
    /// remember the decision.
    @discardableResult
    public func trustUnsigned(bundleId: String?) -> HarnpackTrustEntry? {
        guard let bundleId = Self.normalizedBundleId(bundleId) else {
            logger.error("Refusing to remember unsigned override without a bundle id")
            return nil
        }
        return trust(
            keyId: Self.unsignedKeyId(forBundleId: bundleId),
            fingerprint: nil,
            bundleId: bundleId,
            allowUnsigned: true
        )
    }

    @discardableResult
    public func forget(keyId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var file = loadAll()
        let count = file.entries.count
        file.entries.removeAll(where: { $0.keyId == keyId })
        if file.entries.count == count {
            return false
        }
        writeAll(file)
        return true
    }

    // MARK: - Disk I/O

    private func loadAll() -> HarnpackTrustFile {
        guard FileManager.default.fileExists(atPath: filePath) else {
            return HarnpackTrustFile(version: 1, entries: [])
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) else {
            return HarnpackTrustFile(version: 1, entries: [])
        }
        do {
            return try JSONDecoder().decode(HarnpackTrustFile.self, from: data)
        } catch {
            logger.error("Failed to decode harnpack-trust file at \(self.filePath); treating as empty")
            return HarnpackTrustFile(version: 1, entries: [])
        }
    }

    private func writeAll(_ file: HarnpackTrustFile) {
        do {
            try ensureDirectoryExists()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let data = try encoder.encode(file)
            // Create the file owner-only from the start. `Data.write(.atomic)`
            // stages its temp with the 0644 umask default and only chmods after
            // the rename, leaving a window where the trust file is
            // group/world-readable; `createFile` applies 0600 up front.
            guard FileManager.default.createFile(
                atPath: filePath,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            ) else {
                logger.error("Failed to write harnpack-trust file at \(self.filePath)")
                return
            }
            applySecurePermissions()
        } catch {
            logger.error("Failed to write harnpack-trust file at \(self.filePath): \(error.localizedDescription)")
        }
    }

    private func ensureDirectoryExists() throws {
        try SecureDirectory.ensure(at: directory)
    }

    private func applySecurePermissions() {
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: filePath
            )
        } catch {
            logger.error("Failed to chmod harnpack-trust file at \(self.filePath): \(error.localizedDescription)")
        }
    }

    private func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: now())
    }
}
