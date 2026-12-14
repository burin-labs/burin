//
//  HarnVMBridge+IncomingFrame.swift
//  BurinCore
//

import Foundation

extension HarnVMBridge {

    enum IncomingFrameKind: Equatable {
        case request
        case notification
        case response
        case invalid(String)
    }

    static func incomingFrameKind(for lineData: Data) -> IncomingFrameKind {
        guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return .invalid("not a JSON object")
        }

        let hasMethod = json["method"] != nil
        let hasID = json["id"] != nil
        let hasResult = json["result"] != nil
        let hasError = json["error"] != nil

        if hasMethod {
            if hasResult || hasError {
                return .invalid("JSON-RPC method frame also included response fields")
            }
            return hasID ? .request : .notification
        }

        if hasID, hasResult || hasError {
            if hasResult && hasError {
                return .invalid("JSON-RPC response included both result and error")
            }
            return .response
        }

        return .invalid("unrecognized JSON-RPC frame shape")
    }
}
