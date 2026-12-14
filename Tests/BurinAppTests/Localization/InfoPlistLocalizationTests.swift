import Foundation
import XCTest

final class InfoPlistLocalizationTests: XCTestCase {
    private var appSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BurinApp")
    }

    func testSystemDisplayTablesCoverSourcePlistAndRenderEveryShippedLocale() throws {
        let info = try dictionary(at: appSource.appendingPathComponent("Info.plist"))
        let purposes = info.filter { $0.key.hasSuffix("UsageDescription") }
        XCTAssertEqual(purposes.count, 2, "Measure the real permission-purpose inventory")
        var expectedInfo = try XCTUnwrap(purposes as? [String: String])
        let documents = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
        XCTAssertEqual(documents.count, 8)
        for document in documents {
            let name = try XCTUnwrap(document["CFBundleTypeName"] as? String)
            // NSDocumentController uses the document type name as the InfoPlist table key.
            expectedInfo[name] = name
        }
        XCTAssertEqual(expectedInfo.count, 10)
        let services = try XCTUnwrap(info["NSServices"] as? [[String: Any]])
        XCTAssertEqual(services.count, 2)
        var expectedServices: [String: String] = [:]
        for service in services {
            let menu = try XCTUnwrap(service["NSMenuItem"] as? [String: String])
            let name = try XCTUnwrap(menu["default"])
            expectedServices[name] = name
        }
        XCTAssertEqual(expectedServices.count, 2)

        let root = appSource.appendingPathComponent("Resources/Localization")
        let locales = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "lproj" }
        XCTAssertEqual(locales.count, 10)
        for locale in locales {
            let bundle = try XCTUnwrap(Bundle(url: locale))
            for (table, expected) in [("InfoPlist", expectedInfo), ("ServicesMenu", expectedServices)] {
                let values = try XCTUnwrap(dictionary(at: locale.appendingPathComponent("\(table).strings")) as? [String: String])
                XCTAssertEqual(Set(values.keys), Set(expected.keys), "\(locale.lastPathComponent)/\(table)")
                for (key, source) in expected {
                    let value = try XCTUnwrap(values[key])
                    XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    XCTAssertEqual(bundle.localizedString(forKey: key, value: "MISSING-TABLE-OR-KEY", table: table), value)
                    if locale.lastPathComponent == "en.lproj" {
                        XCTAssertEqual(value, source, "English must match the owning plist")
                    }
                    if source.contains("Burin") {
                        XCTAssertTrue(value.contains("Burin"))
                    }
                }
                XCTAssertEqual(bundle.localizedString(forKey: "UNDECLARED-SYSTEM-COPY", value: "MISSING-KEY", table: table), "MISSING-KEY")
                XCTAssertEqual(bundle.localizedString(forKey: try XCTUnwrap(expected.keys.first), value: "MISSING-TABLE", table: "AbsentSystemTable"), "MISSING-TABLE")
            }
            let values = try dictionary(at: locale.appendingPathComponent("InfoPlist.strings"))
            for name in ["CSS", "HTML", "Markdown"] {
                XCTAssertEqual(values[name] as? String, name)
            }
            for name in ["Swift Source", "TypeScript Source"] {
                let value = try XCTUnwrap(values[name] as? String)
                XCTAssertTrue(value.contains(name.components(separatedBy: " ")[0]))
            }
            if locale.lastPathComponent != "en.lproj" {
                XCTAssertNotEqual(values["NSMicrophoneUsageDescription"] as? String, expectedInfo["NSMicrophoneUsageDescription"])
                XCTAssertNotEqual(values["NSSpeechRecognitionUsageDescription"] as? String, expectedInfo["NSSpeechRecognitionUsageDescription"])
            }
        }
    }

    private func dictionary(at url: URL) throws -> [String: Any] {
        let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try XCTUnwrap(value as? [String: Any], url.path)
    }
}
