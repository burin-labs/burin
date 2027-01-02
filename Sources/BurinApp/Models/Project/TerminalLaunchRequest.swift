//
//  TerminalLaunchRequest.swift
//  burin
//
//  Shared launch payload for opening IDE terminal tabs from run profiles.
//

import Foundation

struct TerminalLaunchRequest: Equatable {
    var title: String
    var command: String
    var workingDirectory: String
    var environment: [String: String]
    /// The project whose code the command runs.
    var projectRoot: String?

    init(
        title: String,
        command: String,
        workingDirectory: String,
        environment: [String: String] = [:],
        projectRoot: String? = nil
    ) {
        self.title = title
        self.command = command
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.projectRoot = projectRoot
    }

    init(configuration: RunConfiguration, projectRoot: String?) {
        self.init(
            title: configuration.name,
            command: configuration.launchCommand,
            workingDirectory: configuration.resolvedWorkingDirectory(projectRoot: projectRoot),
            environment: configuration.environmentVariables,
            projectRoot: projectRoot
        )
    }
}
