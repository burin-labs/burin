//
//  SendableJSON.swift
//  LSPClient
//
//  A `Sendable` carrier for decoded-JSON payloads that must cross a client
//  actor's boundary.
//

import Foundation

/// A `Sendable` box for a decoded-JSON value (`Any?` / `[String: Any]`) that
/// has to cross a client actor's isolation boundary — a request result handed
/// back through a `CheckedContinuation`, or reverse-request `arguments` passed
/// into a `@Sendable` handler.
///
/// DAP and LSP frames are JSON, so the wrapped value is a value-type tree in
/// practice (`String`/`Int`/`Double`/`Bool`/`NSNull`/`Array`/`Dictionary`).
/// This is the same calculated `@unchecked Sendable` compromise already
/// documented on `ServerRequestResult`; wrapping confines it to one audited
/// type at the boundary instead of scattering `@unchecked` across every call
/// site. The internal parsing that turns these payloads into the typed
/// `Sendable` model structs stays inside the owning actor.
public struct SendableJSON: @unchecked Sendable {
    public let value: Any?

    public init(_ value: Any?) {
        self.value = value
    }
}
