//
//  FirstRunLaunchOptions.swift
//  BurinApp
//

import Foundation

struct FirstRunLaunchOptions: Equatable {
    static let current = FirstRunLaunchOptions(arguments: CommandLine.arguments)

    let demoRequested: Bool
    /// Whether someone who hasn't set Burin up yet gets the welcome sheet.
    let welcomesNewUsers: Bool

    init(arguments: [String], welcomesNewUsers: Bool = true) {
        self.demoRequested = arguments.contains("--demo")
        self.welcomesNewUsers = welcomesNewUsers
    }
}
