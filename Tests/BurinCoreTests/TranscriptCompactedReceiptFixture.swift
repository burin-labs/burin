import Foundation
@testable import BurinCore

/// The canonical `transcript_compacted` receipt, shared byte for byte with the
/// Rust suites.
///
/// WHY ONE FILE AND NOT A LITERAL PER CASE. Every payload in these tests used
/// to name only the keys its own assertion reads, and each fell short of
/// Harn's required set differently. Nothing on either surface could see it:
/// the pinned bindings model most of those keys as optional, so a frame the
/// candidate runtime refuses still decodes and passes here. The candidate that
/// took `_meta.harn` from three required keys to nineteen refuses the short
/// ones, and the first build to say so was a repin rehearsal — which does not
/// compile Swift at all, so this surface would have found out on main.
///
/// `crates/burin-tui/protocol/tests/typed_session_updates.rs` holds this same
/// file to Harn's vendored candidate contract key by key, so a candidate that
/// requires a twentieth key reds on an ordinary pull request. Reading the file
/// here rather than copying it is what makes that check cover Swift too.
enum TranscriptCompactedReceiptFixture {
    static let path = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // BurinCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("test-fixtures")
        .appendingPathComponent("transcript-compacted-receipt.canonical.json")

    /// The receipt's `_meta.harn` body, with keys replaced or removed.
    ///
    /// `removing` is for a case whose whole point is an absent key. It throws
    /// rather than ignoring a name the receipt does not carry, so a renamed
    /// key cannot leave a negative control quietly asserting nothing.
    static func body(
        overriding overrides: [String: ACPValue] = [:],
        removing removed: [String] = []
    ) throws -> [String: ACPValue] {
        let data = try Data(contentsOf: path)
        guard case .object(var body) = try JSONDecoder().decode(ACPValue.self, from: data) else {
            throw FixtureError.notAnObject
        }
        for key in removed {
            guard body.removeValue(forKey: key) != nil else {
                throw FixtureError.noSuchKey(key)
            }
        }
        for (key, value) in overrides {
            guard body[key] != nil else { throw FixtureError.noSuchKey(key) }
            body[key] = value
        }
        return body
    }

    /// The whole `session/update` envelope the router and the host server read.
    static func envelope(
        overriding overrides: [String: ACPValue] = [:],
        removing removed: [String] = []
    ) throws -> [String: ACPValue] {
        [
            "sessionUpdate": .string("transcript_compacted"),
            "_meta": .object(["harn": .object(try body(overriding: overrides, removing: removed))])
        ]
    }

    /// The `_meta.harn` body as JSON text, for a case that decodes the
    /// generated struct directly.
    static func bodyJSON(
        overriding overrides: [String: ACPValue] = [:],
        removing removed: [String] = []
    ) throws -> String {
        let encoder = JSONEncoder()
        let data = try encoder.encode(ACPValue.object(try body(overriding: overrides, removing: removed)))
        guard let text = String(data: data, encoding: .utf8) else { throw FixtureError.notAnObject }
        return text
    }

    enum FixtureError: Error, CustomStringConvertible {
        case notAnObject
        case noSuchKey(String)

        var description: String {
            switch self {
            case .notAnObject:
                return "the canonical transcript_compacted receipt is not a JSON object"
            case .noSuchKey(let key):
                return "the canonical receipt carries no `\(key)`, so naming it here asserts nothing"
            }
        }
    }
}
