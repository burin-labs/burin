//
//  MainActorDelivery.swift
//  BurinApp
//
//  Combine stores a subscriber's handler as a plain, non-`Sendable`
//  `(Input) -> Void`. A closure literal written inside main-actor code is
//  inferred main-actor-isolated, so handing it straight to `sink` erases the
//  isolation at the call boundary and leaves correctness to a dynamic executor
//  check performed on whatever context the scheduler happens to deliver on.
//  When that check runs against a stale executor reference it faults inside
//  `SerialExecutor.isMainExecutor` rather than failing cleanly (bc#6608).
//
//  `sinkOnMainActor` keeps the upstream closure non-isolated and hops
//  explicitly, so delivery is main-actor-owned by construction instead of by
//  runtime assertion.
//

import Combine
import Foundation

extension Publisher where Failure == Never, Output: Sendable {
    /// Subscribe, and run `receiveValue` on the main actor.
    ///
    /// Values arrive on the next main-actor turn, not synchronously with the
    /// upstream send. For a `@Published` property that is the useful ordering
    /// anyway: `@Published` fires in `willSet`, so a synchronous handler that
    /// reads other state off the same owner would mix the incoming value with
    /// the owner's pre-mutation state.
    func sinkOnMainActor(
        receiveValue: @escaping @Sendable @MainActor (Output) -> Void
    ) -> AnyCancellable {
        sink { @Sendable value in
            Task { @MainActor in
                receiveValue(value)
            }
        }
    }
}
