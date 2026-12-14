//
//  ACPProtocol.swift
//  BurinCore
//
//  Burin consumes Harn's generated protocol artifact directly. Keep wire
//  vocabulary changes in Harn's `dump-protocol-artifacts` generator, then
//  vendor the regenerated `HarnProtocol.generated.swift` into this directory.
//
public typealias ACPValue = HarnACPValue
public typealias ACPObject = HarnACPObject
public typealias JsonRpcId = HarnJsonRpcId

public typealias ACPRequest = HarnACPRequest
public typealias ACPResponse = HarnACPResponse
public typealias ACPError = HarnACPError
public typealias ACPNotification = HarnACPNotification

public typealias ACPAgentMethod = HarnACPAgentMethod
public typealias ACPClientMethod = HarnACPClientMethod
public typealias ACPAgentNotification = HarnACPAgentNotification
public typealias ACPSessionUpdate = HarnACPSessionUpdate
public typealias ACPToolKind = HarnACPToolKind
public typealias ACPToolCallStatus = HarnACPToolCallStatus
public typealias ACPToolExecutor = HarnACPToolExecutor

public extension ACPError {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
    static let internalError = -32603
    static let toolRejected = -32001
}
