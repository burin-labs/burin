import Foundation
import XCTest
@testable import BurinCore

final class FileCredentialStoreTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-file-credentials-\(UUID().uuidString)", isDirectory: true)
        fileURL = directory.appendingPathComponent("credentials.json")
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
        fileURL = nil
    }

    func testRoundTripListAndDelete() {
        let store = makeStore()

        store.set("zeta", value: "last")
        store.set("alpha", value: "first")

        XCTAssertEqual(store.get("zeta"), "last")
        XCTAssertEqual(store.get("alpha"), "first")
        XCTAssertEqual(store.listAccounts(), ["alpha", "zeta"])

        store.delete("alpha")
        XCTAssertNil(store.get("alpha"))
        XCTAssertEqual(store.listAccounts(), ["zeta"])
    }

    func testWriteUsesOwnerOnlyPermissions() throws {
        #if os(Windows)
        throw XCTSkip("POSIX permission bits are not available on Windows")
        #else
        let store = makeStore()
        store.set("token", value: "secret")

        let fileAttributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        #endif
    }

    func testConcurrentWritesPreserveEveryAccount() async throws {
        let sharedFileURL = try XCTUnwrap(fileURL)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask {
                    let store = FileCredentialStore(
                        fileURL: sharedFileURL,
                        logger: BurinLogger(
                            subsystem: "com.burin.code.tests",
                            category: "FileCredentialStore"
                        )
                    )
                    store.set("account-\(index)", value: "value-\(index)")
                }
            }
        }

        let store = makeStore()
        XCTAssertEqual(store.listAccounts().count, 64)
        for index in 0..<64 {
            XCTAssertEqual(store.get("account-\(index)"), "value-\(index)")
        }
    }

    func testMalformedFileIsNotSilentlyOverwritten() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{partial".utf8).write(to: fileURL)
        let store = makeStore()

        XCTAssertNil(store.get("missing"))
        store.set("must-not-replace", value: "secret")

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "{partial")
    }

    private func makeStore() -> FileCredentialStore {
        FileCredentialStore(
            fileURL: fileURL,
            logger: BurinLogger(subsystem: "com.burin.code.tests", category: "FileCredentialStore")
        )
    }
}
