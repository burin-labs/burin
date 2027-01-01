//
//  DebugLaunchView.swift
//  burin
//
//  Popover/sheet to configure and start a debug session.
//  Auto-detects project type from common project indicators.
//

import SwiftUI
import BurinCore
import LSPClient
import os

private let debugLaunchLogger = Logger(subsystem: "com.burin.code", category: "DebugLaunch")

struct DebugLaunchView: View {
    @ObservedObject var debugManager: DebugManager
    let projectRoot: String
    @Binding var isPresented: Bool

    @Environment(\.projectWindowServices) private var window
    @State private var debugType: DebugType = .python
    @State private var program = ""
    @State private var arguments = ""
    @State private var stopOnEntry = false
    @State private var errorMessage: String?

    enum DebugType: String, CaseIterable {
        case python = "Python"
        case node = "Node.js"
        case harn = "Harn"

        var icon: String {
            switch self {
            case .python: return "p.circle"
            case .node: return "n.circle"
            case .harn: return "wand.and.stars"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Image(systemName: "ant")
                    .font(.burin(BurinFontSize.headline))
                    .foregroundColor(BurinColors.accent)
                Text(L10n.DebugLaunch.title)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                Spacer()
                                Button(action: { isPresented = false }, label: {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
            }

            Divider()

            // Debug type picker
            HStack {
                Text(L10n.DebugLaunch.type)
                    .font(.burin(BurinFontSize.body))
                    .frame(width: 70, alignment: .trailing)

                Picker("", selection: $debugType) {
                    ForEach(DebugType.allCases, id: \.self) { type in
                        Label(type.rawValue, systemImage: type.icon).tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
            }

            // Program
            HStack {
                Text(L10n.DebugLaunch.program)
                    .font(.burin(BurinFontSize.body))
                    .frame(width: 70, alignment: .trailing)

                TextField(
                    debugType == .python ? L10n.DebugLaunch.pythonPlaceholder : debugType == .harn ? L10n.DebugLaunch.harnPlaceholder : L10n.DebugLaunch.nodePlaceholder,
                    text: $program
                )
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
            }

            // Arguments
            HStack {
                Text(L10n.DebugLaunch.arguments)
                    .font(.burin(BurinFontSize.body))
                    .frame(width: 70, alignment: .trailing)

                TextField(L10n.DebugLaunch.argumentsPlaceholder, text: $arguments)
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
            }

            // Stop on entry
            HStack {
                Text("")
                    .frame(width: 70)

                Toggle(L10n.DebugLaunch.stopOnEntry, isOn: $stopOnEntry)
                    .font(.burin(BurinFontSize.body))
                    .toggleStyle(.burinCheckbox)
            }

            if let error = errorMessage {
                Text(error)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.red)
                    .padding(.leading, 74)
            }

            Divider()

            // Actions
            HStack {
                Spacer()

                Button(L10n.DebugLaunch.cancel) {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.DebugLaunch.startDebugging) {
                    Task { await startDebugging() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(program.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 400)
        .onAppear {
            autoDetect()
        }
    }

    private func autoDetect() {
        let fm = FileManager.default
        if fm.fileExists(atPath: "\(projectRoot)/package.json") {
            debugType = .node
            let packageJSONPath = "\(projectRoot)/package.json"
            if let data = fm.contents(atPath: packageJSONPath) {
                do {
                    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    if let main = json?["main"] as? String {
                        program = main
                    }
                } catch {
                    debugLaunchLogger.error("Failed to parse package.json for debug auto-detection at \(packageJSONPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        } else if hasPythonEntrypoint(in: projectRoot, fileManager: fm) {
            debugType = .python
        } else if fm.fileExists(atPath: "\(projectRoot)/harn.toml") {
            debugType = .harn
        } else {
            do {
                let entries = try fm.contentsOfDirectory(atPath: projectRoot)
                if entries.contains(where: { $0.hasSuffix(".harn") }) {
                    debugType = .harn
                }
            } catch {
                debugLaunchLogger.error("Failed to enumerate project root for debug auto-detection in \(projectRoot, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func hasPythonEntrypoint(in root: String, fileManager: FileManager) -> Bool {
        let commonEntrypoints = ["main.py", "app.py", "manage.py"]
        for entrypoint in commonEntrypoints where fileManager.fileExists(atPath: "\(root)/\(entrypoint)") {
            return true
        }

        let candidateDirs = ["src", "tests"]
        for dir in candidateDirs {
            let fullPath = "\(root)/\(dir)"
            guard let entries = try? fileManager.contentsOfDirectory(atPath: fullPath) else { continue }
            if entries.contains(where: { $0.hasSuffix(".py") }) {
                return true
            }
        }

        guard let rootEntries = try? fileManager.contentsOfDirectory(atPath: root) else {
            return false
        }
        return rootEntries.contains(where: { $0.hasSuffix(".py") })
    }

    private func startDebugging() async {
        let config: DebugAdapterConfig
        let launchConfig: DebugLaunchConfig

        let args = arguments.split(separator: " ").map(String.init)

        switch debugType {
        case .python:
            let pythonPath = findPython()
            guard let python = pythonPath else {
                errorMessage = L10n.DebugLaunch.pythonMissing
                return
            }

            config = DebugAdapterConfig(
                adapterPath: python,
                adapterArgs: ["-m", "debugpy.adapter"],
                type: "debugpy"
            )

            launchConfig = DebugLaunchConfig(
                program: resolvePath(program),
                args: args,
                cwd: projectRoot,
                env: [:],
                stopOnEntry: stopOnEntry,
                type: "python",
                pythonPath: python,
                runtimeArgs: nil
            )

        case .node:
            let nodePath = findNode()
            guard let node = nodePath else {
                errorMessage = L10n.DebugLaunch.nodeMissing
                return
            }

            config = DebugAdapterConfig(
                adapterPath: node,
                adapterArgs: [findJSDebugAdapter() ?? ""],
                type: "pwa-node"
            )

            launchConfig = DebugLaunchConfig(
                program: resolvePath(program),
                args: args,
                cwd: projectRoot,
                env: [:],
                stopOnEntry: stopOnEntry,
                type: "node",
                pythonPath: nil,
                runtimeArgs: nil
            )

        case .harn:
            guard let harnDap = HarnDebugAdapterLocator.locate() else {
                errorMessage = L10n.DebugLaunch.harnDAPMissing
                return
            }

            let harnEnv = await HarnVMBridge.runtimeEnvironment(
                projectRoot: projectRoot,
                baseEnvironment: HarnLLMEnvironment.build()
            )

            config = DebugAdapterConfig(
                adapterPath: harnDap,
                adapterArgs: [],
                type: "harn",
                extraEnvironment: harnEnv
            )

            launchConfig = DebugLaunchConfig(
                program: resolvePath(program),
                args: args,
                cwd: projectRoot,
                env: harnEnv,
                stopOnEntry: stopOnEntry,
                type: "harn",
                pythonPath: nil,
                runtimeArgs: nil
            )
        }

        isPresented = false

        Task {
            await debugManager.startSession(
                config: config,
                projectRoot: projectRoot,
                launchArgs: launchConfig,
                in: window
            )
        }
    }

    private func resolvePath(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        return "\(projectRoot)/\(path)"
    }

    private func findPython() -> String? {
        let venvPython = "\(projectRoot)/.venv/bin/python"
        if FileManager.default.fileExists(atPath: venvPython) { return venvPython }

        let venvPython3 = "\(projectRoot)/.venv/bin/python3"
        if FileManager.default.fileExists(atPath: venvPython3) { return venvPython3 }

        for path in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            where FileManager.default.fileExists(atPath: path) { return path }

        return nil
    }

    private func findNode() -> String? {
        for path in ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
            where FileManager.default.fileExists(atPath: path) { return path }

        let home = NSHomeDirectory()
        let nvmDir = "\(home)/.nvm/versions/node"
        do {
            let dirs = try FileManager.default.contentsOfDirectory(atPath: nvmDir)
            if let latest = dirs.max() {
                let nodePath = "\(nvmDir)/\(latest)/bin/node"
                if FileManager.default.fileExists(atPath: nodePath) { return nodePath }
            }
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                debugLaunchLogger.error("Failed to inspect nvm directory \(nvmDir, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return nil
    }

    private func findJSDebugAdapter() -> String? {
        // Look for @vscode/js-debug or similar installed adapters
        // Placeholder - real implementation would search node_modules or extensions
        return nil
    }

}
