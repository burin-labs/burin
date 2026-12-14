---
name: swiftui-ios
description: SwiftUI iOS application with a modern Swift package structure, ready to build and run in the Xcode simulator.
when-to-use: User wants to scaffold a SwiftUI iOS app using Swift Package Manager.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Mobile
icon: iphone
estimated-minutes: 2
tags: [swift, swiftui, ios, mobile]
suggested-open-file: Sources/{{projectName}}/ContentView.swift
prerequisites:
  - name: Xcode command-line tools
    check-command: xcode-select -p
    install-hint: xcode-select --install
    install-command: xcode-select --install
    docs-url: https://developer.apple.com/xcode/
    optional: false
---

# SwiftUI iOS app scaffolder

Scaffold a SwiftUI iOS app using Swift Package Manager. Create the following structure:

- `Package.swift` with `swift-tools-version 5.9`, `platforms: [.iOS(.v17)]`, and a single executable target.
- `Sources/{projectName}/{projectName}App.swift` with the `@main App` struct and a `WindowGroup` containing `ContentView`.
- `Sources/{projectName}/ContentView.swift` with a sample SwiftUI view containing a `NavigationStack`, a title, and a styled button.
- `Sources/{projectName}/Models/` directory with a sample model file.
- `Sources/{projectName}/Views/` directory for additional views.
- `Sources/{projectName}/Assets.xcassets/` with a basic `Contents.json`.
- `.gitignore` for Swift/Xcode projects.

The project should build with `swift build`. Use modern SwiftUI APIs available in iOS 17+ including `NavigationStack` and the Observation framework. Keep the initial app simple but demonstrate good structure with separation of views and models.

## Agent notes

After the setup steps, the agent must create `Package.swift`, the `App` struct, `ContentView`, and sample model files. This uses SPM rather than an Xcode project, so there is no `.xcodeproj`. To open in Xcode, use `open Package.swift`. For iOS-only builds, `swift build` on macOS may require specifying the destination. The Observation framework (`@Observable`) replaces `ObservableObject` in iOS 17+.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
