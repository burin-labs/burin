import Foundation

extension HarnVMBridge {
    struct PendingResponse {
        let method: String
        let continuation: CheckedContinuation<ACPValue, Error>
        /// It waited behind a question to the person, so its limit starts again.
        var isOwedTime = false

        func processExit(code: Int32, diagnostic: String) -> HarnVMError {
            .processExitedWithError(
                exitCode: code,
                stderr: "Harn VM exited while awaiting \(method): \(diagnostic)"
            )
        }
    }

    /// On `serialQueue`. A person answers in their own time, so what waits
    /// behind the question keeps its full limit for after the answer.
    func holdDeadlinesForPerson() {
        isPersonAsked = true
        for id in pendingResponses.keys { pendingResponses[id]?.isOwedTime = true }
    }

    func scheduleExpiry(of id: JsonRpcId, method: String, after seconds: TimeInterval) {
        _ = deadlineClock.schedule(seconds, .request(method)) { [weak self] in
            self?.serialQueue.async { [weak self] in
                self?.expirePendingResponse(id: id, method: method, seconds: seconds)
            }
        }
    }

    private func expirePendingResponse(id: JsonRpcId, method: String, seconds: TimeInterval) {
        guard let pending = pendingResponses[id] else { return }
        if pending.isOwedTime {
            pendingResponses[id]?.isOwedTime = isPersonAsked
            scheduleExpiry(of: id, method: method, after: seconds)
            return
        }
        pendingResponses[id] = nil
        if method == ACPAgentMethod.sessionPrompt.rawValue {
            promptRequestID = nil
        }
        pending.continuation.resume(throwing: HarnVMError.processExitedWithError(
            exitCode: -1,
            stderr: "Timed out waiting \(Int(seconds))s for Harn response to \(method)"
        ))
        DispatchQueue.global().async { [weak self] in
            self?.close()
        }
    }
}
