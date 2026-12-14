//
//  HarnAgentsHTTPClient.swift
//  BurinCore
//
//  HTTP seam for clients of a Harn Agents API server.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol HarnAgentsHTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
    func privateInputData(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension HarnAgentsHTTPClient {
    public func privateInputData(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw HarnVMError.sessionInputTransferFailed
    }
}

public struct URLSessionHarnAgentsHTTPClient: HarnAgentsHTTPClient, @unchecked Sendable {
    private let session: URLSession

    public init(_ session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    public func privateInputData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request, delegate: PrivateInputRedirectDelegate())
    }
}
