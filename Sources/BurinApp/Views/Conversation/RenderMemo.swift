//
//  RenderMemo.swift
//  burin
//
//  Remembers the result of turning text into something drawable, so a row that
//  redraws, or scrolls back into view, does not repeat the work.
//

import Foundation

/// A size-bounded cache for a pure function of `Key`.
@MainActor
final class RenderMemo<Key: Hashable, Value> {
    private final class KeyBox: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox)?.key == key }
    }

    private final class ValueBox {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private let cache = NSCache<KeyBox, ValueBox>()

    init(costLimit: Int = 2_000_000) {
        cache.totalCostLimit = costLimit
    }

    /// `cost` is roughly the source text's size in bytes.
    func value(for key: Key, cost: Int, compute: () -> Value) -> Value {
        let box = KeyBox(key)
        if let hit = cache.object(forKey: box) { return hit.value }
        let value = compute()
        cache.setObject(ValueBox(value), forKey: box, cost: cost)
        return value
    }
}
