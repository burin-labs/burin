import Foundation

enum HarnValueJSONCodecError: Error, Equatable {
    case unrepresentable
}

enum HarnValueJSONCodec {
    static func data(
        _ value: HarnValue,
        options: JSONSerialization.WritingOptions = [.sortedKeys]
    ) throws -> Data {
        let object = try foundationObject(value)
        guard JSONSerialization.isValidJSONObject(object) else {
            throw HarnValueJSONCodecError.unrepresentable
        }
        return try JSONSerialization.data(withJSONObject: object, options: options)
    }

    private static func foundationObject(_ value: HarnValue) throws -> Any {
        switch value {
        case .string(let value): value
        case .int(let value): value
        case .float(let value): value
        case .bool(let value): value
        case .nilValue: NSNull()
        case .list(let values): try values.map(foundationObject)
        case .dict(let values): try values.mapValues(foundationObject)
        }
    }
}

public extension HarnValue {
    func jsonString(prettyPrinted: Bool = false) throws -> String {
        var options: JSONSerialization.WritingOptions = [.sortedKeys]
        if prettyPrinted { options.insert(.prettyPrinted) }
        guard let result = String(data: try HarnValueJSONCodec.data(self, options: options), encoding: .utf8) else {
            throw HarnValueJSONCodecError.unrepresentable
        }
        return result
    }
}
