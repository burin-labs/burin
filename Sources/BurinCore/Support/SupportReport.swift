// SupportReport.swift
// The IDE's one owner for "Report a problem": build the report and write it
// to a local file the person attaches to a GitHub issue. Nothing is sent.
//
// The report shape and limits come from `spec/support-report.json` through
// `SupportReportContract`. The TUI writes the same file to the same directory.

import Foundation

// MARK: - File shape

/// The report file's JSON shape, the same body `spec/support-report.json`
/// declares. Optional fields are omitted when absent, never written as `null`.
public struct SupportReportEnvelope: Codable, Equatable, Sendable {
    public struct Attachment: Codable, Equatable, Sendable {
        public let kind: SupportReportContract.AttachmentKind
        public let contentBase64: String

        public init(kind: SupportReportContract.AttachmentKind, contentBase64: String) {
            self.kind = kind
            self.contentBase64 = contentBase64
        }
    }

    public let schemaVersion: Int
    public let id: String
    public let surface: String
    public let appVersion: String
    public let build: String?
    public let os: String
    public let createdAt: String
    public let message: String
    public let replyEmail: String?
    public let sessionId: String?
    public let attachments: [Attachment]

    /// The exact bytes written to the report file.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

// MARK: - Inputs

/// What the person wrote and chose to attach.
public struct SupportReportDraft: Sendable {
    public var message: String
    public var sessionId: String?
    /// Already-redacted conversation text, or nil when not attached.
    public var transcript: String?
    /// PNG bytes, or nil when not attached.
    public var screenshotPNG: Data?

    public init(
        message: String,
        sessionId: String? = nil,
        transcript: String? = nil,
        screenshotPNG: Data? = nil
    ) {
        self.message = message
        self.sessionId = sessionId
        self.transcript = transcript
        self.screenshotPNG = screenshotPNG
    }
}

/// Facts the host knows about itself.
public struct SupportReportHostFacts: Sendable {
    public var surface: String
    public var appVersion: String
    public var build: String?
    public var os: String

    public init(surface: String, appVersion: String, build: String?, os: String) {
        self.surface = surface
        self.appVersion = appVersion
        self.build = build
        self.os = os
    }

    /// "macOS 26.5 (arm64)" on a Mac; the same shape elsewhere.
    public static func currentOperatingSystem() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let name = "macOS"
        #elseif os(Linux)
        let name = "Linux"
        #elseif os(Windows)
        let name = "Windows"
        #else
        let name = "Unknown OS"
        #endif
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        var number = "\(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion > 0 { number += ".\(version.patchVersion)" }
        return "\(name) \(number) (\(arch))"
    }
}

/// A report refused before anything was written.
public struct SupportReportValidationError: Error, Equatable, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Writing

/// `~/.burin/support-reports/`: one `<id>.json` per saved report.
public enum SupportReport {
    public static let truncationMarker = "[earlier transcript truncated]\n"

    public static func defaultDirectory() -> URL {
        URL(fileURLWithPath: BurinPlatformPaths.burinFile(SupportReportContract.reportsDirectory))
    }

    /// Validates `draft`, writes the report, and returns the file it wrote.
    /// The directory is private (0700) and the file is 0600: a transcript
    /// can carry project text the person has not yet chosen to share.
    public static func write(
        _ draft: SupportReportDraft,
        host: SupportReportHostFacts,
        to directory: URL = defaultDirectory()
    ) throws -> URL {
        let envelope = try envelope(for: draft, host: host)
        try SecureDirectory.ensure(at: directory.path)
        let url = directory.appendingPathComponent("\(envelope.id).json")
        try envelope.encoded().write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// Validates `draft` and builds the envelope that will be written. Throws a
    /// plain-language error instead of building a report outside the contract.
    public static func envelope(
        for draft: SupportReportDraft,
        host: SupportReportHostFacts,
        id: UUID = UUID(),
        now: Date = Date()
    ) throws -> SupportReportEnvelope {
        let message = draft.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            throw SupportReportValidationError("Describe the problem before saving.")
        }
        // The contract counts UTF-16 code units.
        guard message.utf16.count <= SupportReportContract.messageMaxChars else {
            throw SupportReportValidationError(
                "The description is too long. Keep it under \(SupportReportContract.messageMaxChars) characters."
            )
        }
        // A session id is a reference, so a clipped one would point at the
        // wrong session: drop an oversized one instead.
        let sessionId = nonEmpty(draft.sessionId).flatMap {
            $0.utf16.count <= SupportReportContract.sessionIdMaxChars ? $0 : nil
        }

        var attachments: [SupportReportEnvelope.Attachment] = []
        var screenshotBytes = 0
        if let png = draft.screenshotPNG {
            guard png.count <= SupportReportContract.attachmentMaxBytes else {
                throw SupportReportValidationError(
                    "The screenshot is too large to include. Turn off the screenshot and try again."
                )
            }
            screenshotBytes = png.count
            attachments.append(.init(kind: .screenshot, contentBase64: png.base64EncodedString()))
        }
        if let transcript = draft.transcript, !transcript.isEmpty {
            guard let fitted = fittedTranscript(transcript, screenshotBytes: screenshotBytes) else {
                throw SupportReportValidationError(
                    "The screenshot leaves no room for the transcript. Turn one of them off and try again."
                )
            }
            attachments.insert(
                .init(kind: .transcript, contentBase64: Data(fitted.utf8).base64EncodedString()),
                at: 0
            )
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return SupportReportEnvelope(
            schemaVersion: SupportReportContract.schemaVersion,
            id: id.uuidString.lowercased(),
            surface: host.surface,
            appVersion: clipped(host.appVersion, SupportReportContract.appVersionMaxChars) ?? "unknown",
            build: clipped(host.build, SupportReportContract.buildMaxChars),
            os: clipped(host.os, SupportReportContract.osMaxChars) ?? "unknown",
            createdAt: formatter.string(from: now),
            message: message,
            replyEmail: nil,
            sessionId: sessionId,
            attachments: attachments
        )
    }

    /// The transcript exactly as it will be attached: unchanged when it fits,
    /// otherwise its tail under a first line saying earlier text was cut.
    /// Nil when the screenshot leaves too little room to be useful.
    public static func fittedTranscript(_ transcript: String, screenshotBytes: Int = 0) -> String? {
        let budget = min(
            SupportReportContract.attachmentMaxBytes,
            SupportReportContract.attachmentsMaxTotalBytes - screenshotBytes
        )
        let bytes = Array(transcript.utf8)
        if bytes.count <= budget { return transcript }
        let marker = Array(truncationMarker.utf8)
        let tailBudget = budget - marker.count
        guard tailBudget >= 1024 else { return nil }
        var start = bytes.count - tailBudget
        // Never start inside a multi-byte character.
        while start < bytes.count, bytes[start] & 0b1100_0000 == 0b1000_0000 { start += 1 }
        guard let tail = String(bytes: bytes[start...], encoding: .utf8) else { return nil }
        return truncationMarker + tail
    }

    // MARK: Helpers

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func clipped(_ value: String?, _ maxUTF16: Int) -> String? {
        guard let trimmed = nonEmpty(value) else { return nil }
        guard trimmed.utf16.count > maxUTF16 else { return trimmed }
        var result = ""
        for character in trimmed {
            if result.utf16.count + String(character).utf16.count > maxUTF16 { break }
            result.append(character)
        }
        return result
    }
}
