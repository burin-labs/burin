//
//  PermissionPolicyHelpers.swift
//  BurinCore
//
//  Shared conversion helpers for the permission-policy module: lift JSON
//  trees into HarnValue and back, plus the small string/HarnValue
//  accessors several files reach for. Internal so each split file in
//  this module can use the same canonical names without duplication.
//

import Foundation

extension HarnValue {
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

func jsonToHarnValue(_ value: Any) -> HarnValue {
    switch value {
    case let string as String:
        return .string(string)
    case let number as NSNumber:
        // JSONSerialization bridges every number through NSNumber. Testing
        // `as Bool` first also accepts the integer 1, which made a persisted
        // `"version": 1` indistinguishable from `true` at the typed policy
        // boundary. The Objective-C type keeps JSON booleans distinct.
        if String(cString: number.objCType) == "c" {
            return .bool(number.boolValue)
        }
        if ["f", "d"].contains(String(cString: number.objCType)) {
            return .float(number.doubleValue)
        }
        return .int(number.intValue)
    case let array as [Any]:
        return .list(array.map(jsonToHarnValue))
    case let dict as [String: Any]:
        return .dict(dict.mapValues(jsonToHarnValue))
    default:
        return .nilValue
    }
}

func harnValueToJSON(_ value: HarnValue) -> Any {
    switch value {
    case .string(let string):
        return string
    case .int(let int):
        return int
    case .float(let double):
        return double
    case .bool(let bool):
        return bool
    case .nilValue:
        return NSNull()
    case .list(let list):
        return list.map(harnValueToJSON)
    case .dict(let dict):
        return dict.reduce(into: [String: Any]()) { result, pair in
            result[pair.key] = harnValueToJSON(pair.value)
        }
    }
}
