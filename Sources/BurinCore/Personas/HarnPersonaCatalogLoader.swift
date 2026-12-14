import Foundation

public protocol PersonaPackageLoading: Sendable {
    func loadPackagePersonas(projectRoot: String?) -> [PersonaManifest]
}

public final class HarnPersonaCatalogLoader: PersonaPackageLoading, @unchecked Sendable {
    private let fileManager: FileManager
    private let environment: @Sendable () -> [String: String]
    private let binaryResolver: @Sendable () -> String?
    private let launchArgumentsPrefix: [String]

    public init(
        fileManager: FileManager = .default,
        environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        binaryResolver: @escaping @Sendable () -> String? = {
            HarnVMBridge.findHarnBinary(config: HarnVMConfig())
        },
        launchArgumentsPrefix: [String] = []
    ) {
        self.fileManager = fileManager
        self.environment = environment
        self.binaryResolver = binaryResolver
        self.launchArgumentsPrefix = launchArgumentsPrefix
    }

    public func loadPackagePersonas(projectRoot: String?) -> [PersonaManifest] {
        guard let binaryPath = binaryResolver() else {
            return []
        }
        let manifests = personaManifestPaths(projectRoot: projectRoot)
        var personas: [PersonaManifest] = []
        var seenPersonaIDs = Set<String>()
        for manifest in manifests {
            let listed = runPersonaList(binaryPath: binaryPath, manifestPath: manifest)
            guard listed.exitCode == 0,
                  let names = personaNames(fromListOutput: listed.output) else {
                continue
            }
            for name in names {
                let inspected = runPersonaInspect(
                    binaryPath: binaryPath,
                    manifestPath: manifest,
                    personaName: name
                )
                guard inspected.exitCode == 0,
                      var persona = decodePersona(fromObjectOutput: inspected.output) else {
                    continue
                }
                guard seenPersonaIDs.insert(persona.id).inserted else {
                    continue
                }
                persona.source = .package
                personas.append(persona)
            }
        }
        return personas.sorted {
            if $0.source != $1.source { return $0.source.rawValue < $1.source.rawValue }
            return $0.id < $1.id
        }
    }

    private func personaManifestPaths(projectRoot: String?) -> [String] {
        PersonaManifestDiscovery.manifestCandidatePaths(
            projectRoot: projectRoot,
            environment: environment(),
            fileManager: fileManager
        )
    }

    private func runPersonaList(
        binaryPath: String,
        manifestPath: String
    ) -> (exitCode: Int32, output: String) {
        runHarnPersona(
            binaryPath: binaryPath,
            manifestPath: manifestPath,
            arguments: ["list", "--json"]
        )
    }

    private func runPersonaInspect(
        binaryPath: String,
        manifestPath: String,
        personaName: String
    ) -> (exitCode: Int32, output: String) {
        runHarnPersona(
            binaryPath: binaryPath,
            manifestPath: manifestPath,
            arguments: ["inspect", personaName, "--json"]
        )
    }

    private func runHarnPersona(
        binaryPath: String,
        manifestPath: String,
        arguments: [String]
    ) -> (exitCode: Int32, output: String) {
        let commandArguments = launchArgumentsPrefix
            + ["persona", "--manifest", manifestPath]
            + arguments
        do {
            let result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: commandArguments,
                currentDirectory: URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path,
                environment: HarnVMBridge.harnProcessEnvironment(extra: [:]),
                timeout: 20,
                drainQueueLabel: "burin.persona.catalog.drain"
            )
            return (
                result.exitCode,
                result.combinedOutput
            )
        } catch SubprocessDrainError.timedOut(_, let command) {
            return (-1, "Timed out running \(command)")
        } catch {
            return (-1, String(describing: error))
        }
    }

    private func personaNames(fromListOutput output: String) -> [String]? {
        struct PersonaListEntry: Decodable {
            let name: String
        }
        guard let list = try? HarnJsonEnvelopeDecoder.decode([PersonaListEntry].self, from: output) else {
            return nil
        }
        return list.map(\.name)
    }

    private func decodePersona(fromObjectOutput output: String) -> PersonaManifest? {
        try? HarnJsonEnvelopeDecoder.decode(
            PersonaManifest.self,
            from: output,
            decoder: PersonaCatalog.decoder
        )
    }
}

public struct StaticPersonaPackageLoader: PersonaPackageLoading {
    private let personas: [PersonaManifest]

    public init(_ personas: [PersonaManifest]) {
        self.personas = personas
    }

    public func loadPackagePersonas(projectRoot: String?) -> [PersonaManifest] {
        personas
    }
}
