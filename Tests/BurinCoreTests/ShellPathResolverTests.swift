import XCTest
@testable import BurinCore

final class ShellPathResolverTests: XCTestCase {

    func testPreferredShellUsesConfiguredExecutableBeforeEnvironment() throws {
        let configured = try makeExecutableShell(named: "configured-shell")
        let envShell = try makeExecutableShell(named: "env-shell")

        XCTAssertEqual(
            ShellPathResolver.preferredShell(
                configured: configured.path,
                environment: ["SHELL": envShell.path]
            ),
            configured.path
        )
    }

    func testPreferredShellFallsBackToEnvironmentWhenConfiguredMissing() throws {
        let envShell = try makeExecutableShell(named: "env-shell")

        XCTAssertEqual(
            ShellPathResolver.preferredShell(
                configured: "/tmp/does-not-exist-shell",
                environment: ["SHELL": envShell.path]
            ),
            envShell.path
        )
    }

    func testAvailableShellsDeduplicatesConfiguredAndEnvironmentEntries() throws {
        let shell = try makeExecutableShell(named: "shared-shell")

        let shells = ShellPathResolver.availableShells(
            configured: shell.path,
            environment: ["SHELL": shell.path]
        )

        XCTAssertEqual(shells.first, shell.path)
        XCTAssertEqual(shells.filter { $0 == shell.path }.count, 1)
    }

    func testAvailableShellDescriptorsExposeHarnShape() throws {
        #if !os(Windows)
        let shell = try makeExecutableShell(named: "zsh")

        let descriptors = ShellPathResolver.availableShellDescriptors(
            configured: shell.path,
            environment: [:]
        )

        let descriptor = try XCTUnwrap(descriptors.first)
        XCTAssertEqual(descriptor.id, "zsh")
        XCTAssertEqual(descriptor.label, "zsh")
        XCTAssertEqual(descriptor.path, shell.path)
        XCTAssertEqual(descriptor.available, true)
        XCTAssertEqual(descriptor.supportsLogin, true)
        XCTAssertEqual(descriptor.supportsInteractive, true)
        XCTAssertEqual(descriptor.defaultArgs, ["-c"])
        XCTAssertEqual(descriptor.loginArgs, ["-l", "-c"])
        XCTAssertEqual(descriptor.source, "configured")
        XCTAssertFalse(descriptor.platform.isEmpty)
        #endif
    }

    func testShellCatalogSurfacesInvalidConfiguredShellAndFallsBack() throws {
        let envShell = try makeExecutableShell(named: "env-shell")
        let missing = envShell.deletingLastPathComponent().appendingPathComponent("missing-shell").path

        let catalog = ShellPathResolver.shellCatalog(
            configured: missing,
            environment: ["SHELL": envShell.path]
        )

        XCTAssertEqual(catalog.shells.first?.path, envShell.path)
        XCTAssertEqual(catalog.defaultShellID, catalog.shells.first?.id)
        XCTAssertEqual(catalog.unavailableConfiguredShell?.path, missing)
        XCTAssertEqual(catalog.unavailableConfiguredShell?.available, false)
    }

    func testInvocationUsesUnixShellArguments() throws {
        #if !os(Windows)
        let shell = try makeExecutableShell(named: "configured-shell")

        let invocation = ShellPathResolver.invocation(
            for: "echo ok",
            configured: shell.path,
            environment: [:]
        )

        XCTAssertEqual(invocation.executablePath, shell.path)
        XCTAssertEqual(invocation.arguments, ["-c", "echo ok"])
        XCTAssertEqual(invocation.commandArgumentIndex, 1)
        #endif
    }

    func testLoginInvocationUsesLoginShellOnUnix() throws {
        #if !os(Windows)
        let shell = try makeExecutableShell(named: "configured-shell")

        let invocation = ShellPathResolver.invocation(
            for: "echo ok",
            login: true,
            configured: shell.path,
            environment: [:]
        )

        XCTAssertEqual(invocation.arguments, ["-l", "-c", "echo ok"])
        #endif
    }

    func testInvocationCanUseExplicitDescriptor() throws {
        #if !os(Windows)
        let shell = try makeExecutableShell(named: "fish")
        let descriptor = ShellPathResolver.descriptor(for: shell.path, source: "configured")

        let invocation = ShellPathResolver.invocation(
            for: "echo ok",
            shell: descriptor,
            interactive: true
        )

        XCTAssertEqual(invocation.executablePath, shell.path)
        XCTAssertEqual(invocation.arguments, ["-i", "-c", "echo ok"])
        XCTAssertEqual(invocation.shell.id, "fish")
        #endif
    }

    private func makeExecutableShell(named name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("shell-path-resolver-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let shellURL = directory.appendingPathComponent(name)
        let script = "#!/bin/sh\nexit 0\n"
        try script.write(to: shellURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: shellURL.path
        )
        return shellURL
    }
}
