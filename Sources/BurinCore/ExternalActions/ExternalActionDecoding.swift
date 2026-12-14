//
//  ExternalActionDecoding.swift
//  BurinCore
//
//  Strict decoding shared by consequential-action policy and receipt seams.
//

import Foundation

private struct ExternalActionInputKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private extension CodingUserInfoKey {
    static let externalActionSubtreeKey = CodingUserInfoKey(
        rawValue: "burin.externalActionSubtreeKey"
    )!
}

private struct ExternalActionSubtree<Value: Decodable>: Decodable {
    let value: Value

    init(from decoder: Decoder) throws {
        guard let name = decoder.userInfo[.externalActionSubtreeKey] as? String,
              let key = ExternalActionInputKey(stringValue: name) else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "missing external-action subtree key"
                )
            )
        }
        let container = try decoder.container(keyedBy: ExternalActionInputKey.self)
        value = try container.decode(Value.self, forKey: key)
    }
}

func decodeExternalActionSubtree<Value: Decodable>(
    _ type: Value.Type,
    key: String,
    from url: URL,
    acceptRoot: Bool = false
) -> Value? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let decoder = JSONDecoder()
    decoder.userInfo[.externalActionSubtreeKey] = key
    if let subtree = try? decoder.decode(ExternalActionSubtree<Value>.self, from: data) {
        return subtree.value
    }
    return acceptRoot ? try? JSONDecoder().decode(type, from: data) : nil
}

func rejectUnknownExternalActionKeys(
    _ decoder: Decoder,
    allowed: Set<String>
) throws {
    let container = try decoder.container(keyedBy: ExternalActionInputKey.self)
    let unknown = container.allKeys.map(\.stringValue).filter { !allowed.contains($0) }.sorted()
    guard unknown.isEmpty else {
        throw DecodingError.dataCorrupted(
            .init(
                codingPath: decoder.codingPath,
                debugDescription: "unknown external-action field(s): \(unknown.joined(separator: ", "))"
            )
        )
    }
}
