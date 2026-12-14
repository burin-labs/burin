---
name: swift-package
description: Swift Package Manager library with test targets, ready to publish or use as a local dependency.
when-to-use: User wants to scaffold a Swift Package Manager library with XCTest tests.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Library
icon: shippingbox.fill
estimated-minutes: 1
tags: [swift, library, spm]
suggested-open-file: Sources/{{projectName}}/{{projectName}}.swift
prerequisites:
  - name: Xcode command-line tools
    check-command: xcode-select -p
    install-hint: xcode-select --install
    install-command: xcode-select --install
    docs-url: https://developer.apple.com/xcode/
    optional: false
---

# Swift package scaffolder

Scaffold a Swift package library using Swift Package Manager. Use `swift package init --type library` to create the initial structure. The generated project should include:

- `Package.swift` with the library name, platforms set to macOS 14+ and iOS 17+, Swift tools version 5.9+.
- `Sources/{projectName}/` with a main source file containing a public struct and a sample public method.
- `Tests/{projectName}Tests/` with a test file containing at least one XCTest case.
- `.gitignore` for Swift projects (ignoring `.build/`, `.swiftpm/`, `xcuserdata/`).

After scaffolding, verify the package builds with `swift build` and tests pass with `swift test`. Keep the initial code minimal but ensure it demonstrates a public API with documentation comments.

## Agent notes

`swift package init` creates the directory structure, `Package.swift`, and starter source/test files automatically. The agent should update `Package.swift` to add platform constraints and update the generated source file with a more useful public API example. Swift 5.9 is the minimum tools version for modern concurrency features.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
