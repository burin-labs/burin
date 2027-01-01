import Foundation
import BurinHostCoreBindings

private let skillCatalogLogger = BurinLogger(subsystem: "com.burin.code", category: "SkillCatalogService")

public enum SkillSource: String, Sendable, Codable {
    case burinBuiltin = "burin"
    case burinProject = "burin-project"
    case burinUser = "burin-user"
    case claudeProject = "claude-project"
    case claudeUser = "claude-user"
    case codexProject = "codex-project"
    case codexUser = "codex-user"
    case agentsProject = "agents-project"
    case agentsUser = "agents-user"
    case opencodeProject = "opencode-project"
    case opencodeUser = "opencode-user"
}

public struct SkillCatalogEntry: Sendable, Hashable, Codable {
    public let id: String
    public let name: String
    public let source: SkillSource
    public let absolutePath: URL
    public let summary: String
    public let description: String
    public let body: String
    public let license: String?
    public let compatibility: [String]
    public let metadata: [String: JSONValue]
    public let whenToUse: String?
    public let allowedTools: [String]
    public let paths: [String]
    public let mcp: [String]
    public let requiresMCP: [String]
    public let userInvocable: Bool
    public let disableModelInvocation: Bool
    public let frontmatter: [String: JSONValue]

    public init(
        id: String,
        name: String,
        source: SkillSource,
        absolutePath: URL,
        summary: String,
        description: String = "",
        body: String = "",
        license: String? = nil,
        compatibility: [String] = [],
        metadata: [String: JSONValue] = [:],
        whenToUse: String? = nil,
        allowedTools: [String] = [],
        paths: [String] = [],
        mcp: [String] = [],
        requiresMCP: [String] = [],
        userInvocable: Bool = true,
        disableModelInvocation: Bool = false,
        frontmatter: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.absolutePath = absolutePath
        self.summary = summary
        self.description = description
        self.body = body
        self.license = license
        self.compatibility = compatibility
        self.metadata = metadata
        self.whenToUse = whenToUse
        self.allowedTools = allowedTools
        self.paths = paths
        self.mcp = mcp
        self.requiresMCP = requiresMCP
        self.userInvocable = userInvocable
        self.disableModelInvocation = disableModelInvocation
        self.frontmatter = frontmatter
    }
}

public final class SkillCatalogService: @unchecked Sendable {

    public static let shared = SkillCatalogService()

    private let projectRoot: () -> URL
    private let userHome: () -> URL
    private let bundledRoot: () -> URL?
    private let burinUserDirectory: () -> URL

    public init(
        projectRoot: @escaping () -> URL = SkillCatalogService.defaultProjectRoot,
        userHome: @escaping () -> URL = SkillCatalogService.defaultUserHome,
        bundledRoot: @escaping () -> URL? = SkillCatalogService.defaultBundledRoot,
        burinUserDirectory: @escaping () -> URL = SkillCatalogService.defaultBurinUserDirectory
    ) {
        self.projectRoot = projectRoot
        self.userHome = userHome
        self.bundledRoot = bundledRoot
        self.burinUserDirectory = burinUserDirectory
    }

    public static func defaultProjectRoot() -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    public static func defaultUserHome() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    public static func defaultBurinUserDirectory() -> URL {
        URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true)
    }

    public static func defaultBundledRoot() -> URL? {
        BurinCoreResources.bundle.url(forResource: "skills", withExtension: nil)
    }

    public func enumerate() -> [SkillCatalogEntry] {
        discover(
            includeBody: true,
            includeProjectSources: WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot().path)
        )
    }

    func skills(includeBody: Bool, includeProjectSources: Bool) -> [BurinSkill] {
        discover(includeBody: includeBody, includeProjectSources: includeProjectSources).map(BurinSkill.init)
    }

    private func discover(includeBody: Bool, includeProjectSources: Bool) -> [SkillCatalogEntry] {
        do {
            let json = try discoverSkills(
                locations: SkillCatalogLocations(
                    project: includeProjectSources ? projectRoot().path : nil,
                    home: userHome().path,
                    burinHome: burinUserDirectory().path,
                    bundled: bundledRoot()?.path
                ),
                includeBody: includeBody
            )
            return try JSONDecoder().decode([SkillCatalogEntry].self, from: Data(json.utf8))
        } catch {
            skillCatalogLogger.error("Could not read the shared skill catalog: \(error)")
            return []
        }
    }

    public func lookup(id: String) -> SkillCatalogEntry? {
        enumerate().first { $0.id == id }
    }
}
