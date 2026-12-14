import Foundation

extension HarnVMBridge {
    struct PendingResponse {
        let method: String
        let continuation: CheckedContinuation<ACPValue, Error>

        func processExit(code: Int32, diagnostic: String) -> HarnVMError {
            .processExitedWithError(
                exitCode: code,
                stderr: "Harn VM exited while awaiting \(method): \(diagnostic)"
            )
        }
    }
}
