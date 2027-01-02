import Foundation
import Crypto

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ExternalHarnRuntimeError: Error, LocalizedError {
    case launchFailed(String)
    case healthProbeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let detail):
            return "failed to launch external harn serve: \(detail)"
        case .healthProbeFailed(let detail):
            return "external harn serve did not become ready: \(detail)"
        }
    }
}

/// How `ProjectSessionServer` starts `harn serve api` and sees that it answers.
public enum ExternalHarnRuntime {
    /// Asks `/health`. Returns `(ok, version)`.
    typealias HealthProbe = @Sendable (URL, String?) async -> (ok: Bool, version: String?)

    /// Probes whether `host:port` accepts TCP connections. The server
    /// binds, so "available" here means "nothing currently bound".
    public static func isPortAvailable(host: String, port: Int) -> Bool {
        // Glibc declares `SOCK_STREAM` as an `__socket_type` enum, while
        // Darwin exposes it as an Int32. Normalize so both platforms
        // accept the literal.
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #elseif canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        return false
        #endif
        let sock = socket(AF_INET, sockType, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        var addrCopy = addr
        let bound = withUnsafePointer(to: &addrCopy) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                #if canImport(Darwin)
                return Darwin.bind(sock, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.bind(sock, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                return -1
                #endif
            }
        }
        return bound == 0
    }

    public static func workspaceHash(_ workspaceRoot: String) -> String {
        let normalized = (workspaceRoot as NSString).standardizingPath
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(6).hexEncodedString()
    }

    /// Workspace anchor and state folders come from `HarnVMBridge.runtimeEnvironment`,
    /// so the server finds the same `.harn` paths as a running chat.
    static func harnLaunchEnvironment(
        workspaceRoot: String, apiKey: String, privacyProfile: PrivacyProfile
    ) -> [String: String] {
        var env = HarnVMBridge.runtimeEnvironment(projectRoot: workspaceRoot, baseEnvironment: [:])
        // A server outlives the choice between prepared answers and a model.
        env[HarnVMBridge.modelCallsDisabledKey] = nil
        env["HARN_PROJECT_ROOT"] = workspaceRoot
        env[PrivacyProfile.hostBoundaryEnvironmentKey] = privacyProfile.hostBoundaryJSON
        env["HARN_SERVE_API_KEY"] = apiKey
        return env
    }

    static let defaultHealthProbe: HealthProbe = { baseURL, apiKey in
        var request = URLRequest(
            url: baseURL.appendingPathComponent("health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 2
        )
        if let key = apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return (false, nil)
            }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let ok = (object?["ok"] as? Bool) ?? true
            let version = object?["version"] as? String
            return (ok, version)
        } catch {
            return (false, nil)
        }
    }
}
