// ContentHasher.swift
//
// Stable 64-bit FNV-1a hash used by the daemon to derive socket paths and
// cache keys from path strings. Lives here (rather than in the deleted
// BurinCodeIndex module) so the daemon and Harn host bridge can share it
// without depending on hostlib for trivial hashing.

import Foundation

public enum ContentHasher {
    public static func hash(_ data: Data) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in data {
            h ^= UInt64(byte)
            h &*= 0x100000001b3
        }
        return h
    }

    public static func hash(_ string: String) -> UInt64 {
        hash(Data(string.utf8))
    }
}
