import Foundation

extension HarnHostServer {
    func handleProcessListShells() -> ACPValue {
        let catalog = ShellPathResolver.shellCatalog()
        var result: [String: ACPValue] = [
            "shells": .array(catalog.shells.map(shellDescriptorToACPValue)),
            "default_shell_id": catalog.defaultShellID.map(ACPValue.string) ?? .null
        ]
        if let unavailable = catalog.unavailableConfiguredShell {
            result["configured_shell"] = shellDescriptorToACPValue(unavailable)
            result["warnings"] = .array([
                .string("Configured shell \(unavailable.path) is unavailable; using \(ShellPathResolver.preferredShell()).")
            ])
        }
        return .object(result)
    }

    func handleProcessGetDefaultShell() -> ACPValue {
        let catalog = ShellPathResolver.shellCatalog()
        guard let defaultShellID = catalog.defaultShellID,
              let descriptor = catalog.shells.first(where: { $0.id == defaultShellID }) else {
            return .null
        }
        return shellDescriptorToACPValue(descriptor)
    }

    func handleProcessSetDefaultShell(params: ACPValue) -> ACPValue {
        let shellID = params.objectValue?["shell_id"]?.stringValue
            ?? params.objectValue?["id"]?.stringValue
            ?? ""
        guard !shellID.isEmpty else {
            return .object([
                "success": .bool(false),
                "message": .string("missing shell_id")
            ])
        }
        guard let descriptor = ShellPathResolver.persistDefaultShell(shellID: shellID) else {
            return .object([
                "success": .bool(false),
                "message": .string("unknown or unavailable shell id \(shellID)")
            ])
        }
        return shellDescriptorToACPValue(descriptor)
    }

    func handleProcessShellInvocation(params: ACPValue) -> ACPValue {
        let obj = params.objectValue ?? [:]
        guard let descriptor = shellDescriptor(obj) else {
            return .object([
                "success": .bool(false),
                "message": .string("shell mode requires shell_id or shell")
            ])
        }
        let command = obj["command"]?.stringValue ?? "{command}"
        let login = obj["login"]?.boolValue ?? false
        let interactive = obj["interactive"]?.boolValue ?? false
        let invocation = ShellPathResolver.invocation(
            for: command,
            shell: descriptor,
            login: login,
            interactive: interactive
        )
        return .object([
            "program": .string(invocation.executablePath),
            "args": .array(invocation.arguments.map(ACPValue.string)),
            "command_arg_index": .int(invocation.commandArgumentIndex),
            "shell": shellDescriptorToACPValue(invocation.shell)
        ])
    }

    private func shellDescriptor(_ obj: [String: ACPValue]) -> ShellPathResolver.ShellDescriptor? {
        if let shellObject = obj["shell"]?.objectValue {
            if let path = shellObject["path"]?.stringValue, !path.isEmpty {
                let inferred = ShellPathResolver.descriptor(
                    for: path,
                    source: shellObject["source"]?.stringValue ?? "host"
                )
                return ShellPathResolver.ShellDescriptor(
                    id: shellObject["id"]?.stringValue ?? inferred.id,
                    label: shellObject["label"]?.stringValue ?? inferred.label,
                    path: inferred.path,
                    platform: shellObject["platform"]?.stringValue ?? inferred.platform,
                    available: shellObject["available"]?.boolValue ?? inferred.available,
                    supportsLogin: shellObject["supports_login"]?.boolValue ?? inferred.supportsLogin,
                    supportsInteractive: shellObject["supports_interactive"]?.boolValue ?? inferred.supportsInteractive,
                    defaultArgs: shellObject["default_args"]?.arrayValue?.compactMap(\.stringValue) ?? inferred.defaultArgs,
                    loginArgs: shellObject["login_args"]?.arrayValue?.compactMap(\.stringValue) ?? inferred.loginArgs,
                    source: shellObject["source"]?.stringValue ?? inferred.source
                )
            }
            if let shellID = shellObject["id"]?.stringValue, !shellID.isEmpty {
                return ShellPathResolver.descriptor(matchingID: shellID)
            }
        }
        if let shellID = obj["shell_id"]?.stringValue, !shellID.isEmpty {
            return ShellPathResolver.descriptor(matchingID: shellID)
        }
        return nil
    }

    private func shellDescriptorToACPValue(_ shell: ShellPathResolver.ShellDescriptor) -> ACPValue {
        .object([
            "id": .string(shell.id),
            "label": .string(shell.label),
            "path": .string(shell.path),
            "platform": .string(shell.platform),
            "available": .bool(shell.available),
            "supports_login": .bool(shell.supportsLogin),
            "supports_interactive": .bool(shell.supportsInteractive),
            "default_args": .array(shell.defaultArgs.map { .string($0) }),
            "login_args": .array(shell.loginArgs.map { .string($0) }),
            "source": .string(shell.source)
        ])
    }
}
