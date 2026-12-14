import Foundation

enum HarnCLIProcess {
    static func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) -> SubprocessDrainResult {
        switch SubprocessDrain.capture(
            executable: binaryPath,
            arguments: arguments,
            currentDirectory: projectRoot,
            environment: HarnVMBridge.harnProcessEnvironment(extra: environment),
            timeout: timeoutSeconds
        ) {
        case .success(let output):
            return SubprocessDrainResult(
                exitCode: output.exitCode,
                stdout: output.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                stderr: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        case .failure(let failure):
            let message: String
            switch failure.error {
            case .launchFailed(let detail): message = detail
            case .timedOut:
                message = "Timed out while running harn \(arguments.joined(separator: " ")).\n\(failure.output.stderr)"
            default:
                message = failure.error.localizedDescription + "\n" + failure.output.stderr
            }
            return SubprocessDrainResult(exitCode: -1, stdout: failure.output.stdout, stderr: message)
        }
    }
}
