import Foundation
import XCTest

@testable import BurinCore

/// Shared test harness for schema-backed Swift/Harn contract drift checks.
final class SchemaContractAssertions: XCTestCase {
    private static let sourceExtensionsPath = [
        "properties",
        "source_extensions",
        "items",
        "enum"
    ]

    func testLoadsBundledContractSchema() throws {
        let schema = try Self.loadSchema(named: "source_extensions")
        XCTAssertEqual(schema["type"] as? String, "object")
        XCTAssertFalse(
            try Self.stringEnumValues(inSchema: schema, at: Self.sourceExtensionsPath).isEmpty
        )
    }

    func testEncodableValueMatchesSourceExtensionsSchema() throws {
        let expected = try Self.stringEnumValues(
            inSchemaNamed: "source_extensions",
            at: Self.sourceExtensionsPath
        )
        let payload = SchemaTestSourceExtensionsContract(sourceExtensions: Array(expected).sorted())

        try Self.assertEncodableValue(payload, matchesSchemaNamed: "source_extensions")
        try Self.assertStringSet(
            Set(payload.sourceExtensions),
            equalsStringEnumAt: Self.sourceExtensionsPath,
            inSchemaNamed: "source_extensions"
        )
    }

    func testValidationRejectsValuesOutsideTheSchemaEnum() throws {
        let payload = SchemaTestSourceExtensionsContract(sourceExtensions: ["definitely_not_a_source_extension"])
        let object = try Self.JSONObject(from: payload)
        let schema = try Self.loadSchema(named: "source_extensions")
        let errors = Self.validationErrors(for: object, schema: schema)

        XCTAssertFalse(errors.isEmpty)
    }

    func testValidationPreservesJSONZeroAndOneAsIntegers() throws {
        let data = Data(#"{"zero":0,"one":1,"false":false,"true":true}"#.utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "zero": ["type": "integer"],
                "one": ["type": "integer"],
                "false": ["type": "boolean"],
                "true": ["type": "boolean"]
            ],
            "required": ["zero", "one", "false", "true"]
        ]

        XCTAssertEqual(Self.validationErrors(for: object, schema: schema), [])
    }

    static func loadSchema(named name: String) throws -> [String: Any] {
        guard let url = BurinCoreResources.bundle.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "contracts"
        ) else {
            throw ContractAssertionError("Contract schema not found: contracts/\(name).json")
        }
        let data = try Data(contentsOf: url)
        guard let schema = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ContractAssertionError("Contract schema is not a JSON object: \(url.path)")
        }
        return schema
    }

    static func assertEncodableValue<T: Encodable>(
        _ value: T,
        matchesSchemaNamed schemaName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let object = try JSONObject(from: value)
        let schema = try loadSchema(named: schemaName)
        let errors = validationErrors(for: object, schema: schema)
        XCTAssertTrue(
            errors.isEmpty,
            "Encoded value does not match contracts/\(schemaName).json:\n\(errors.joined(separator: "\n"))",
            file: file,
            line: line
        )
    }

    static func assertStringSet(
        _ actual: Set<String>,
        equalsStringEnumAt path: [String],
        inSchemaNamed schemaName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expected = try stringEnumValues(inSchemaNamed: schemaName, at: path)
        XCTAssertEqual(
            actual,
            expected,
            "String constants differ from contracts/\(schemaName).json at \(path.joined(separator: "."))",
            file: file,
            line: line
        )
    }

    private static func JSONObject<T: Encodable>(from value: T) throws -> Any {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return try JSONSerialization.jsonObject(with: data)
    }

    private static func stringEnumValues(inSchemaNamed name: String, at path: [String]) throws -> Set<String> {
        try stringEnumValues(inSchema: loadSchema(named: name), at: path)
    }

    private static func stringEnumValues(inSchema schema: [String: Any], at path: [String]) throws -> Set<String> {
        var current: Any = schema
        for component in path {
            guard let object = current as? [String: Any], let next = object[component] else {
                throw ContractAssertionError("Schema path not found: \(path.joined(separator: "."))")
            }
            current = next
        }
        guard let values = current as? [String] else {
            throw ContractAssertionError("Schema path is not a string enum: \(path.joined(separator: "."))")
        }
        return Set(values)
    }

    private static func validationErrors(for value: Any, schema: [String: Any]) -> [String] {
        JSONSchemaValidator(schema: schema).validate(value)
    }

}

private struct SchemaTestSourceExtensionsContract: Codable {
    let sourceExtensions: [String]

    enum CodingKeys: String, CodingKey {
        case sourceExtensions = "source_extensions"
    }
}

private struct ContractAssertionError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

struct JSONSchemaValidator {
    let schema: [String: Any]

    func validate(_ value: Any) -> [String] {
        validate(value, against: schema, path: "$")
    }

    private func validate(_ value: Any, against schema: [String: Any], path: String) -> [String] {
        var errors: [String] = []

        if let type = schema["type"] as? String, !matchesType(value, type) {
            errors.append("\(path): expected \(type), got \(typeDescription(value))")
            return errors
        }

        if let allowed = schema["enum"] as? [Any], !allowed.contains(where: { jsonEqual($0, value) }) {
            errors.append("\(path): value \(value) is not in schema enum")
        }

        if let object = value as? [String: Any] {
            errors += validateObject(object, against: schema, path: path)
        }

        if let array = value as? [Any] {
            errors += validateArray(array, against: schema, path: path)
        }

        return errors
    }

    private func validateObject(
        _ object: [String: Any],
        against schema: [String: Any],
        path: String
    ) -> [String] {
        var errors: [String] = []

        if let required = schema["required"] as? [String] {
            for key in required where object[key] == nil {
                errors.append("\(path): missing required property '\(key)'")
            }
        }

        let properties = schema["properties"] as? [String: Any] ?? [:]
        for (key, propertySchema) in properties {
            guard let nestedSchema = propertySchema as? [String: Any], let nestedValue = object[key] else {
                continue
            }
            errors += validate(nestedValue, against: nestedSchema, path: "\(path).\(key)")
        }

        if schema["additionalProperties"] as? Bool == false {
            let known = Set(properties.keys)
            for key in object.keys where !known.contains(key) {
                errors.append("\(path): additional property '\(key)' is not allowed")
            }
        }

        return errors
    }

    private func validateArray(_ array: [Any], against schema: [String: Any], path: String) -> [String] {
        var errors: [String] = []

        if let minItems = schema["minItems"] as? Int, array.count < minItems {
            errors.append("\(path): expected at least \(minItems) items, got \(array.count)")
        }

        if schema["uniqueItems"] as? Bool == true {
            var seen: Set<String> = []
            for item in array {
                let key = canonicalJSON(item)
                if seen.contains(key) {
                    errors.append("\(path): duplicate array item \(item)")
                }
                seen.insert(key)
            }
        }

        if let itemSchema = schema["items"] as? [String: Any] {
            for (index, item) in array.enumerated() {
                errors += validate(item, against: itemSchema, path: "\(path)[\(index)]")
            }
        }

        return errors
    }

    private func matchesType(_ value: Any, _ type: String) -> Bool {
        switch type {
        case "object":
            return value is [String: Any]
        case "array":
            return value is [Any]
        case "string":
            return value is String
        case "boolean":
            return isBool(value)
        case "integer":
            return isNumber(value) { $0.rounded() == $0 }
        case "number":
            return isNumber(value) { _ in true }
        case "null":
            return value is NSNull
        default:
            return true
        }
    }

    private func isNumber(_ value: Any, matching predicate: (Double) -> Bool) -> Bool {
        if isBool(value) {
            return false
        }
        if let number = value as? NSNumber {
            return predicate(number.doubleValue)
        }
        return false
    }

    private func isBool(_ value: Any) -> Bool {
        #if canImport(Darwin)
        guard let number = value as? NSNumber else {
            return false
        }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        guard let number = value as? NSNumber else {
            return false
        }
        let objCType = String(cString: number.objCType)
        return objCType == "c" || objCType == "B"
        #endif
    }

    private func jsonEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        canonicalJSON(lhs) == canonicalJSON(rhs)
    }

    private func canonicalJSON(_ value: Any) -> String {
        if let string = value as? String { return "s:\(string)" }
        if value is NSNull { return "n:null" }
        if isBool(value), let number = value as? NSNumber {
            return "b:\(number.boolValue)"
        }
        if let bool = value as? Bool {
            return "b:\(bool)"
        }
        if let number = value as? NSNumber {
            return "d:\(number)"
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return "j:\(text)"
        }
        return "u:\(String(describing: value))"
    }

    private func typeDescription(_ value: Any) -> String {
        if value is [String: Any] { return "object" }
        if value is [Any] { return "array" }
        if value is String { return "string" }
        if isBool(value) { return "boolean" }
        if value is NSNumber { return "number" }
        if value is NSNull { return "null" }
        return String(describing: Swift.type(of: value))
    }
}
