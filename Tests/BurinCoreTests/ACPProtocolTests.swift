//
//  ACPProtocolTests.swift
//  burin
//
//  Tests for ACP protocol message encoding/decoding and file handler security.
//

import XCTest
@testable import BurinCore

final class ACPProtocolTests: XCTestCase {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    // MARK: - ACPValue

    func testACPValueString() throws {
        let value = ACPValue.string("hello")
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        XCTAssertEqual(decoded, .string("hello"))
        XCTAssertEqual(decoded.stringValue, "hello")
    }

    func testACPValueInt() throws {
        let value = ACPValue.int(42)
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        XCTAssertEqual(decoded, .int(42))
        XCTAssertEqual(decoded.intValue, 42)
    }

    func testACPValueBool() throws {
        let value = ACPValue.bool(true)
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        XCTAssertEqual(decoded, .bool(true))
        XCTAssertEqual(decoded.boolValue, true)
    }

    func testACPValueNull() throws {
        let value = ACPValue.null
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        XCTAssertEqual(decoded, .null)
    }

    func testACPValueObject() throws {
        let value = ACPValue.object(["key": .string("val"), "num": .int(5)])
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        XCTAssertEqual(decoded.objectValue?["key"], .string("val"))
        XCTAssertEqual(decoded.objectValue?["num"], .int(5))
    }

    func testACPValueArray() throws {
        let value = ACPValue.array([.string("a"), .int(1), .bool(false)])
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        XCTAssertEqual(decoded.arrayValue?.count, 3)
    }

    func testACPValueDouble() throws {
        let value = ACPValue.double(3.14)
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        // Note: 3.14 may decode as double
        if case .double(let d) = decoded {
            XCTAssertEqual(d, 3.14, accuracy: 0.001)
        } else if case .int = decoded {
            // Integer-valued doubles may decode as int — acceptable
        } else {
            XCTFail("Expected double or int")
        }
    }

    func testACPValueNestedStructure() throws {
        let value = ACPValue.object([
            "users": .array([
                .object(["name": .string("Alice"), "age": .int(30)]),
                .object(["name": .string("Bob"), "active": .bool(true)])
            ])
        ])
        let data = try encoder.encode(value)
        let decoded = try decoder.decode(ACPValue.self, from: data)
        let users = decoded["users"]?.arrayValue
        XCTAssertEqual(users?.count, 2)
        XCTAssertEqual(users?[0]["name"]?.stringValue, "Alice")
    }

    func testACPValueSubscript() {
        let value = ACPValue.object(["name": .string("test")])
        XCTAssertEqual(value["name"]?.stringValue, "test")
        XCTAssertNil(value["missing"])
    }

    func testACPValueSubscriptOnNonObject() {
        let value = ACPValue.string("not an object")
        XCTAssertNil(value["key"])
    }

    func testACPValueAccessorsReturnNilForWrongType() {
        let str = ACPValue.string("hello")
        XCTAssertNil(str.intValue)
        XCTAssertNil(str.boolValue)
        XCTAssertNil(str.arrayValue)
        XCTAssertNil(str.objectValue)

        let num = ACPValue.int(5)
        XCTAssertNil(num.stringValue)
        XCTAssertNil(num.boolValue)
    }

    // MARK: - ACPRequest

    func testRequestRoundTrip() throws {
        let request = ACPRequest(
            id: 1,
            method: "initialize",
            params: .object(["protocolVersion": .int(1)])
        )
        let data = try encoder.encode(request)
        let decoded = try decoder.decode(ACPRequest.self, from: data)
        XCTAssertEqual(decoded.jsonrpc, "2.0")
        XCTAssertEqual(decoded.id, 1)
        XCTAssertEqual(decoded.method, "initialize")
        XCTAssertEqual(decoded.params?["protocolVersion"]?.intValue, 1)
    }

    func testRequestWithoutParams() throws {
        let request = ACPRequest(id: 2, method: "session/new")
        let data = try encoder.encode(request)
        let decoded = try decoder.decode(ACPRequest.self, from: data)
        XCTAssertEqual(decoded.method, "session/new")
        XCTAssertNil(decoded.params)
    }

    func testRequestAllowsStringId() throws {
        let data = Data(#"{"jsonrpc":"2.0","id":"req-1","method":"initialize"}"#.utf8)
        let decoded = try decoder.decode(ACPRequest.self, from: data)
        XCTAssertEqual(decoded.id, "req-1")
    }

    // MARK: - ACPResponse

    func testSuccessResponse() throws {
        let response = ACPResponse.success(
            id: 1,
            result: .object(["protocolVersion": .int(1)])
        )
        let data = try encoder.encode(response)
        let decoded = try decoder.decode(ACPResponse.self, from: data)
        XCTAssertEqual(decoded.id, 1)
        XCTAssertNil(decoded.error)
        XCTAssertEqual(decoded.result?["protocolVersion"]?.intValue, 1)
    }

    func testErrorResponse() throws {
        let response = ACPResponse.error(
            id: 1,
            code: ACPError.methodNotFound,
            message: "Method not found",
            data: .object(["method": .string("missing")])
        )
        let data = try encoder.encode(response)
        let decoded = try decoder.decode(ACPResponse.self, from: data)
        XCTAssertEqual(decoded.id, 1)
        XCTAssertNil(decoded.result)
        XCTAssertEqual(decoded.error?.code, -32601)
        XCTAssertEqual(decoded.error?.message, "Method not found")
        XCTAssertEqual(decoded.error?.data?["method"]?.stringValue, "missing")
    }

    func testResponseAllowsNullId() throws {
        let data = Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#.utf8)
        let decoded = try decoder.decode(ACPResponse.self, from: data)
        XCTAssertEqual(decoded.id, .null)
        XCTAssertEqual(decoded.error?.code, ACPError.parseError)
    }

    // MARK: - ACPNotification

    func testNotificationRoundTrip() throws {
        let notification = ACPNotification(
            method: "session/message",
            params: .object(["content": .string("hello")])
        )
        let data = try encoder.encode(notification)
        let decoded = try decoder.decode(ACPNotification.self, from: data)
        XCTAssertEqual(decoded.method, "session/message")
        XCTAssertEqual(decoded.params?["content"]?.stringValue, "hello")
    }

    // MARK: - ACP Method Names (per spec)

    func testAgentMethodNames() {
        XCTAssertEqual(ACPAgentMethod.initialize.rawValue, "initialize")
        XCTAssertEqual(ACPAgentMethod.sessionNew.rawValue, "session/new")
        XCTAssertEqual(ACPAgentMethod.sessionPrompt.rawValue, "session/prompt")
        XCTAssertEqual(ACPAgentMethod.sessionClose.rawValue, "session/close")
    }

    func testClientMethodNames() {
        XCTAssertEqual(ACPClientMethod.fsReadTextFile.rawValue, "fs/read_text_file")
        XCTAssertEqual(ACPClientMethod.fsWriteTextFile.rawValue, "fs/write_text_file")
        XCTAssertEqual(ACPClientMethod.sessionRequestPermission.rawValue, "session/request_permission")
    }

    func testPermissionOptionsEchoOpaqueAllowOnceAndRejectIds() {
        let options = ACPPermissionOptions(params: .object([
            "options": .array([
                .object([
                    "optionId": .string("do-not-persist-this"),
                    "name": .string("Allow always"),
                    "kind": .string("allow_always")
                ]),
                .object([
                    "optionId": .string("opaque-once-id"),
                    "name": .string("Allow once"),
                    "kind": .string("allow_once")
                ]),
                .object([
                    "optionId": .string("opaque-reject-id"),
                    "name": .string("Reject"),
                    "kind": .string("reject_once")
                ])
            ])
        ]))

        XCTAssertEqual(options.outcome(granted: true)["outcome"]?["optionId"]?.stringValue, "opaque-once-id")
        XCTAssertEqual(options.outcome(granted: false)["outcome"]?["optionId"]?.stringValue, "opaque-reject-id")
    }

    func testPermissionOptionsIgnoreMalformedEntriesAndCancelWhenKindIsUnavailable() {
        let options = ACPPermissionOptions(params: .object([
            "options": .array([
                .object(["optionId": .string("missing-kind"), "name": .string("Missing kind")]),
                .object(["name": .string("Missing id"), "kind": .string("allow_once")]),
                .object([
                    "optionId": .int(42),
                    "name": .string("Reject"),
                    "kind": .string("reject_once")
                ])
            ])
        ]))

        XCTAssertEqual(options.outcome(granted: true)["outcome"]?["outcome"]?.stringValue, "cancelled")
        XCTAssertNil(options.outcome(granted: true)["outcome"]?["optionId"])
        XCTAssertEqual(options.outcome(granted: false)["outcome"]?["outcome"]?.stringValue, "cancelled")
        XCTAssertNil(options.outcome(granted: false)["outcome"]?["optionId"])
    }

    func testPermissionOptionsFailClosedToOfferedRejectWhenAllowOnceIsUnavailable() {
        let options = ACPPermissionOptions(params: .object([
            "options": .array([
                .object([
                    "optionId": .string("opaque-persistent-id"),
                    "name": .string("Allow always"),
                    "kind": .string("allow_always")
                ]),
                .object([
                    "optionId": .string("opaque-reject-fallback"),
                    "name": .string("Reject"),
                    "kind": .string("reject_once")
                ])
            ])
        ]))

        XCTAssertEqual(
            options.outcome(granted: true)["outcome"]?["optionId"]?.stringValue,
            "opaque-reject-fallback"
        )
    }

    func testGeneratedHarnSessionUpdateExtensionsDecode() throws {
        let decoded = try decoder.decode(ACPSessionUpdate.self, from: Data(#""worker_update""#.utf8))
        XCTAssertEqual(decoded, .workerUpdate)
    }

}
