import Foundation

/// A coding key whose wire name is the snake_case form of its case name.
///
/// Declare `enum CodingKeys: String, SnakeCaseCodingKey { case sessionID, baseURL }`
/// and the synthesized `Codable` conformance reads and writes `session_id` and
/// `base_url`. The mapping lives on the key, not on a decoder strategy, so it holds
/// for every `JSONDecoder`, nested decode, and encoder the type passes through.
/// Stock `.convertFromSnakeCase` cannot round-trip acronyms (`projection_id`
/// decodes to `projectionId`, not `projectionID`) and silently misses keys whose
/// raw values are already snake_case; this protocol has neither failure.
///
/// A case that needs a name outside this rule keeps a hand-written `CodingKeys`.
public protocol SnakeCaseCodingKey: CodingKey, CaseIterable, RawRepresentable where RawValue == String {}

public extension SnakeCaseCodingKey {
    var stringValue: String { Self.snakeCase(rawValue) }

    init?(stringValue: String) {
        guard let key = Self.allCases.first(where: { $0.stringValue == stringValue }) else { return nil }
        self = key
    }

    var intValue: Int? { nil }

    init?(intValue: Int) { nil }

    /// Splits before an uppercase letter that follows a lowercase letter or digit,
    /// and before the last capital of an acronym run that starts a new word. A lone
    /// trailing `s` stays with its acronym as a plural, which Foundation's
    /// `.convertToSnakeCase` splits (`run_i_ds`):
    /// `sessionID` -> `session_id`, `URLString` -> `url_string`, `runIDs` -> `run_ids`,
    /// `sha256Hash` -> `sha256_hash`.
    /// Swift identifiers used as keys are ASCII; the byte scan keeps per-lookup cost near a literal's.
    static func snakeCase(_ name: String) -> String {
        guard name.utf8.contains(where: isUpper) else { return name }
        var name = name
        return name.withUTF8 { bytes in
            String(unsafeUninitializedCapacity: bytes.count * 2) { out in
                var count = 0
                for index in bytes.indices {
                    let byte = bytes[index]
                    if isUpper(byte), index > 0 {
                        let previous = bytes[index - 1]
                        let nextIsLower = index + 1 < bytes.count && isLower(bytes[index + 1])
                        let pluralAcronym = nextIsLower && bytes[index + 1] == UInt8(ascii: "s")
                            && (index + 2 == bytes.count || !isLower(bytes[index + 2]))
                        let newWordAfterAcronym = isUpper(previous) && nextIsLower && !pluralAcronym
                        if isLower(previous) || isDigit(previous) || newWordAfterAcronym {
                            out[count] = UInt8(ascii: "_")
                            count += 1
                        }
                    }
                    out[count] = isUpper(byte) ? byte + 32 : byte
                    count += 1
                }
                return count
            }
        }
    }
}

private func isUpper(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") }
private func isLower(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z") }
private func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
