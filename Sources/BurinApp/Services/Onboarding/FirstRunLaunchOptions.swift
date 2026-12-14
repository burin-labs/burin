//
//  FirstRunLaunchOptions.swift
//  BurinApp
//

import Foundation

struct FirstRunLaunchOptions: Equatable {
    static let current = FirstRunLaunchOptions(arguments: CommandLine.arguments)

    let demoRequested: Bool

    init(arguments: [String]) {
        self.demoRequested = arguments.contains("--demo")
    }
}
