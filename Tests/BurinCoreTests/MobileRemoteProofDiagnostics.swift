import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import BurinCore

/// Observe the production transport without recording headers, queries or bodies.
struct MobileRemoteProofHTTPClient: HarnAgentsHTTPClient {
    enum Client: String, Encodable, Sendable { case unauthenticated, desktop, mobile }
    private enum Phase: String, Encodable { case begin, response, transportFailure }
    private struct Receipt: Encodable {
        let client: Client
        let requestID: String
        let method: String
        let path: String
        var phase: Phase
        var status: Int?
        var elapsedMS: UInt64?
        var errorDomain: String?
        var errorCode: Int?
    }

    private let client: Client
    private let transport = URLSessionHarnAgentsHTTPClient()

    init(client: Client) { self.client = client }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let started = DispatchTime.now().uptimeNanoseconds
        var receipt = Receipt(
            client: client, requestID: UUID().uuidString,
            method: request.httpMethod ?? "GET", path: request.url?.path ?? "", phase: .begin
        )
        MobileRemoteProofDiagnostics.emit("MOBILE_REMOTE_REQUEST", receipt)
        do {
            let response = try await transport.data(for: request)
            receipt.phase = .response
            receipt.status = (response.1 as? HTTPURLResponse)?.statusCode
            receipt.elapsedMS = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            MobileRemoteProofDiagnostics.emit("MOBILE_REMOTE_REQUEST", receipt)
            return response
        } catch {
            let cause = error as NSError
            receipt.phase = .transportFailure
            receipt.errorDomain = cause.domain
            receipt.errorCode = cause.code
            receipt.elapsedMS = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            MobileRemoteProofDiagnostics.emit("MOBILE_REMOTE_REQUEST", receipt)
            throw error
        }
    }
}

enum MobileRemoteProofDiagnostics {
    static func emit<T: Encodable>(_ kind: String, _ receipt: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(receipt) else { return }
        try? FileHandle.standardOutput.write(contentsOf: Data("\(kind) ".utf8) + data + Data("\n".utf8))
    }

    /// Keep private evidence before fixture cleanup; never replace the test error.
    static func retainServerLog(_ source: URL, pid: Int32) {
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("burin-mobile-proof-diagnostics-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let retained = directory.appendingPathComponent("serve.log")
            try FileManager.default.copyItem(at: source, to: retained)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: retained.path)
            struct Retained: Encodable {
                let state = "retained"
                let serverPID: Int32
                let serverLog: String
            }
            emit("MOBILE_REMOTE_DIAGNOSTICS", Retained(serverPID: pid, serverLog: retained.path))
        } catch {
            struct Unmeasured: Encodable {
                let state = "unmeasured"
                let errorDomain: String
                let errorCode: Int
            }
            let cause = error as NSError
            emit("MOBILE_REMOTE_DIAGNOSTICS", Unmeasured(errorDomain: cause.domain, errorCode: cause.code))
        }
    }
}
