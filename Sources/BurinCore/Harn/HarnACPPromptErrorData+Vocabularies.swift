import Foundation

// Typed reads of the prompt-error envelope's three Harn-owned vocabularies.
//
// `HarnACPPromptErrorData` is a vendored projection, so its `category`, `kind`,
// and `reason` arrive as the wire strings the generator emits, each documented
// there as "Wire string for `HarnLlmError...`". Burin does not hand-edit that
// file, so the decode belongs here: one Burin-owned seam that turns the three
// strings into their generated types once, so every consumer branches on a
// typed value instead of re-spelling a wire literal.
//
// The generated Swift form is an open `RawRepresentable` struct rather than an
// enum with an `unrecognized` case, so a value this pin was not generated from
// is preserved verbatim in `rawValue` and is recognized by its absence from
// `allCases`. That mirrors `HarnLlmErrorReason::Unrecognized(_)` on the Rust
// side (`crates/burin-tui/protocol/src/prompt_error.rs`), which likewise
// preserves the value and yields no remedy rather than naming it to the user.
//
// `code` is deliberately absent. It is a passthrough of the provider's own
// error body with no closed set, and no host may branch on it.
extension HarnACPPromptErrorData {
    /// The error category as its generated type, or `nil` when Harn sent none.
    public var errorCategory: HarnLlmErrorCategory? {
        category.map(HarnLlmErrorCategory.init(rawValue:))
    }

    /// The error kind as its generated type, or `nil` when Harn sent none.
    /// Only ever `transient` or `terminal`, so it is not a remedy discriminator.
    public var errorKind: HarnLlmErrorKind? {
        kind.map(HarnLlmErrorKind.init(rawValue:))
    }

    /// The error reason as its generated type, or `nil` when Harn sent none.
    public var errorReason: HarnLlmErrorReason? {
        reason.map(HarnLlmErrorReason.init(rawValue:))
    }
}

extension HarnLlmErrorCategory {
    /// True when this value is not one the pinned binding was generated from.
    public var isUnrecognized: Bool { !Self.allCases.contains(self) }
}

extension HarnLlmErrorKind {
    /// True when this value is not one the pinned binding was generated from.
    public var isUnrecognized: Bool { !Self.allCases.contains(self) }
}

extension HarnLlmErrorReason {
    /// True when this value is not one the pinned binding was generated from.
    public var isUnrecognized: Bool { !Self.allCases.contains(self) }
}
