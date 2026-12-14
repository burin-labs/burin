import Foundation

/// Serves a project's codebase atlas (`burin.atlas.v1`). The `infra/atlas`
/// pipeline owns building, caching, and freshness; this service only runs it
/// and returns the file it wrote. Concurrent requests for one project share a
/// single run, since a cold build indexes the whole project.
public actor ArchitectureAtlasService {
    public static let shared = ArchitectureAtlasService()

    /// Cold builds index the project; burin-code itself takes about a minute.
    static let timeout: TimeInterval = 600

    public enum AtlasError: LocalizedError, Equatable {
        case pipelineUnavailable
        case buildFailed(String)
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case .pipelineUnavailable:
                return "The architecture atlas pipeline did not return a result."
            case .buildFailed(let reason):
                return "The architecture atlas could not be built: \(reason)"
            case .unreadable(let path):
                return "The architecture atlas at \(path) could not be read."
            }
        }
    }

    struct PipelineResult: Decodable {
        let status: String
        let path: String
        let error: String?
    }

    private var inFlight: [String: Task<Data, Error>] = [:]

    public init() {}

    /// The cached atlas JSON for `projectRoot`, rebuilt first when HEAD or the
    /// working tree changed since the last build.
    public func atlas(projectRoot: String) async throws -> Data {
        try await atlas(projectRoot: projectRoot, force: false)
    }

    /// Like `atlas(projectRoot:)`; `force` rebuilds even when the cache is fresh.
    public func atlas(projectRoot: String, force: Bool) async throws -> Data {
        if let running = inFlight[projectRoot] {
            return try await running.value
        }
        let task = Task.detached(priority: .utility) {
            try await Self.build(projectRoot: projectRoot, force: force)
        }
        inFlight[projectRoot] = task
        defer { inFlight[projectRoot] = nil }
        return try await task.value
    }

    private static func build(projectRoot: String, force: Bool) async throws -> Data {
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        guard let output = try? await runner.run(
            pipeline: "infra/atlas",
            input: .dict(["force": .bool(force)]),
            timeout: timeout
        ) else {
            throw AtlasError.pipelineUnavailable
        }
        let result = try decodeResult(output)
        guard let data = FileManager.default.contents(atPath: result.path) else {
            throw AtlasError.unreadable(result.path)
        }
        return data
    }

    static func decodeResult(_ output: String) throws -> PipelineResult {
        guard let data = output.data(using: .utf8),
              let result = try? JSONDecoder().decode(PipelineResult.self, from: data) else {
            throw AtlasError.buildFailed("unrecognized pipeline result")
        }
        guard ["fresh", "recaptioned", "built"].contains(result.status) else {
            throw AtlasError.buildFailed(result.error ?? result.status)
        }
        return result
    }
}
