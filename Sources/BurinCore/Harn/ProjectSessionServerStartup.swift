import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// How `ProjectSessionServer` starts `harn serve api` and sees that it answers.
enum ProjectSessionServerStartup {
    enum Failure: Error, LocalizedError {
        case launchFailed(String)
        case notReady(String)

        var errorDescription: String? {
            switch self {
            case .launchFailed(let detail):
                return "failed to launch external harn serve: \(detail)"
            case .notReady(let detail):
                return "external harn serve did not become ready: \(detail)"
            }
        }
    }

    /// Probes whether `host:port` accepts TCP connections. The server
    /// binds, so "available" here means "nothing currently bound".
    static func isPortAvailable(host: String, port: Int) -> Bool {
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

    /// Workspace anchor and state folders come from `HarnVMBridge.runtimeEnvironment`,
    /// so the server finds the same `.harn` paths as a running chat.
    static func environment(
        projectRoot: String, apiKey: String, privacyProfile: PrivacyProfile
    ) -> [String: String] {
        var env = HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot, baseEnvironment: [:])
        // A server outlives the choice between prepared answers and a model.
        env[HarnVMBridge.modelCallsDisabledKey] = nil
        env["HARN_PROJECT_ROOT"] = projectRoot
        env[PrivacyProfile.hostBoundaryEnvironmentKey] = privacyProfile.hostBoundaryJSON
        env["HARN_SERVE_API_KEY"] = apiKey
        return env
    }

    /// Asks the server's `/health`.
    static func isReady(baseURL: URL, apiKey: String) async -> Bool {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 2
        )
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["ok"] as? Bool) ?? true
    }
}
