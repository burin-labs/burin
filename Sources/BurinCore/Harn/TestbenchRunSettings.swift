import Foundation
import os

public enum TestbenchAgentRunMode: String, Codable, Sendable {
    case live
    case mock
}

/// How a project's turns are answered, kept in the project.
public struct TestbenchRunSettings: Codable, Equatable, Sendable {
    public static let file = ".burin/testbench-settings.json"

    public var mode: TestbenchAgentRunMode = .live
    public var mockFixturePath: String = ""

    public init() {}

    public static func saved(in projectRoot: String) -> TestbenchRunSettings {
        let url = URL(fileURLWithPath: projectRoot).appendingPathComponent(file, isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return TestbenchRunSettings() }
        do {
            return try JSONDecoder().decode(TestbenchRunSettings.self, from: Data(contentsOf: url))
        } catch {
            Logger(subsystem: "com.burin.code", category: "TestbenchRunSettings").error(
                "Failed to load testbench settings: \(error.localizedDescription, privacy: .public)"
            )
            return TestbenchRunSettings()
        }
    }
}
