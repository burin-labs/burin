// HexEncoding.swift
//
// One lowercase-hex encoder for byte sequences.
//
// Digests, `[UInt8]`, `Data`, and the slices produced by `.prefix(n)` all
// satisfy `Sequence<UInt8>`, so every caller that used to spell the encoding
// out inline with `String(format: "%02x", ...)` goes through this instead.
// The extension is on the sequence rather than on a specific digest type so it
// covers both `Crypto` and `CryptoKit` digests without either module being
// named here.

import Foundation

extension Sequence<UInt8> {
    /// Lowercase, two digits per byte.
    ///
    /// Byte-for-byte identical to the `String(format: "%02x", $0)` spelling it
    /// replaces, so digests already persisted in trust stores, cache keys, and
    /// checkpoint blobs stay comparable.
    public func hexEncodedString() -> String {
        var encoded = ""
        encoded.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            encoded.append(hexDigits[Int(byte >> 4)])
            encoded.append(hexDigits[Int(byte & 0x0F)])
        }
        return encoded
    }
}

private let hexDigits: [Character] = Array("0123456789abcdef")
