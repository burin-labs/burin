import BurinHostCoreBindings

public extension HarnACPInferenceSpeedUpdateMetaHarn {
    /// The speed chip's words, shared with the terminal app through host-core.
    /// `nil` while the call has no rate to show.
    var label: InferenceSpeedLabel? {
        inferenceSpeedLabel(facts: InferenceSpeedFacts(
            phase: phase,
            isFinal: isFinal,
            timeToFirstTokenMs: timeToFirstTokenMs.map { UInt64(max(0, $0)) },
            outputTokens: UInt64(max(0, outputTokens)),
            outputTokensPerSecond: outputTokensPerSecond,
            tokenSource: tokenSource
        ))
    }
}
