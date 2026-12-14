//
//  HarnHostServer+ExternalActions.swift
//  BurinCore
//
//  Native projection of Burin's governed outside-service action boundary.
//

import Foundation

private struct ExternalActionListRequest: Decodable {
    let limit: Int?

    private enum CodingKeys: String, CodingKey { case limit }

    init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(decoder, allowed: ["limit"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        limit = try values.decodeIfPresent(Int.self, forKey: .limit)
    }
}

private struct ExternalActionSpendRequest: Decodable {
    let sinceMs: Int64?

    enum CodingKeys: String, SnakeCaseCodingKey { case sinceMs }

    init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(decoder, allowed: ["since_ms"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sinceMs = try values.decodeIfPresent(Int64.self, forKey: .sinceMs)
    }
}

extension HarnHostServer {
    func externalActionHostHandlers() -> [String: HostInvokeHandler] {
        [
            "authorize": { params in try self.authorizeExternalAction(params) },
            "record": { params in try self.recordExternalAction(params) },
            "list": { params in try self.listExternalActions(params) },
            "spend_summary": { params in try self.externalActionSpendSummary(params) }
        ]
    }

    private func authorizeExternalAction(_ params: ACPValue) throws -> ACPValue {
        let request = try decodeExternalAction(ExternalActionPolicyRequest.self, from: params)
        return try encodeExternalAction(ExternalActionEffectivePolicy.load().evaluate(request))
    }

    private func recordExternalAction(_ params: ACPValue) throws -> ACPValue {
        guard let object = params.jsonObject else {
            throw ExternalActionLedgerError.invalidInput("external-action input must be an object")
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        let request = try decodeExternalActionRecordRequest(from: data)
        let recorded = try ExternalActionLedger.shared.record(request)
        return .object([
            "recorded": .bool(recorded),
            "activityId": .string(request.activity.id)
        ])
    }

    private func listExternalActions(_ params: ACPValue) throws -> ACPValue {
        let request = try decodeExternalAction(ExternalActionListRequest.self, from: params)
        return try encodeExternalAction(ExternalActionLedger.shared.list(limit: request.limit ?? 50))
    }

    private func externalActionSpendSummary(_ params: ACPValue) throws -> ACPValue {
        let request = try decodeExternalAction(ExternalActionSpendRequest.self, from: params)
        return try encodeExternalAction(
            ExternalActionLedger.shared.spendSummary(sinceMs: request.sinceMs ?? 0)
        )
    }

    private func decodeExternalAction<Value: Decodable>(
        _ type: Value.Type,
        from params: ACPValue
    ) throws -> Value {
        guard let object = params.jsonObject else {
            throw ExternalActionLedgerError.invalidInput("external-action input must be an object")
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(type, from: data)
    }

    private func encodeExternalAction<Value: Encodable>(_ value: Value) throws -> ACPValue {
        let data = try JSONEncoder().encode(value)
        let object = try JSONSerialization.jsonObject(with: data)
        guard let encoded = ACPValue(jsonObject: object) else {
            throw ExternalActionLedgerError.invalidInput("could not encode external-action result")
        }
        return encoded
    }
}
