import Foundation

enum HarnPythonEnvironmentStartup {
    private static let unavailableNotice = "Burin could not check access to the project's Python environment. Commands using it may fail."
    private struct Report: Decodable {
        let schema: String
        let state: String
        let notice: String?
    }

    static func notice(
        launcher: HarnRuntimeLauncher?,
        projectRoot: String,
        mode: String,
        environment: [String: String]
    ) async -> String? {
        guard let launcher, launcher.kind == .burin,
              FileManager.default.fileExists(atPath: (projectRoot as NSString)
                .appendingPathComponent(".venv/pyvenv.cfg")) else { return nil }
        let output = await Task.detached(priority: .utility) {
            HarnCLIProcess.run(
                binaryPath: launcher.binaryPath,
                arguments: ["headless", "--project", projectRoot, "--print-json", "sandbox", "probe", "--python-environment", "--mode", mode],
                projectRoot: projectRoot,
                environment: environment,
                timeoutSeconds: 15
            )
        }.value
        guard output.exitCode == 0,
              let data = output.stdout.data(using: .utf8),
              let report = try? JSONDecoder().decode(Report.self, from: data),
              report.schema == "burin.python_environment_startup.v1",
              ["observed", "unmeasured", "not_present"].contains(report.state) else {
            return unavailableNotice
        }
        if report.state == "unmeasured" && report.notice?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return unavailableNotice
        }
        return report.notice
    }
}
