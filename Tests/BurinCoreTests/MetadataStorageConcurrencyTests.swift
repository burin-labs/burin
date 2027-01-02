import XCTest
@testable import BurinCore

final class MetadataStorageConcurrencyTests: XCTestCase {

    func testCrossProcessSwiftWriter() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["BURIN_METADATA_INTEROP_ROOT"],
              let ready = environment["BURIN_METADATA_INTEROP_READY"],
              let start = environment["BURIN_METADATA_INTEROP_START"] else {
            throw XCTSkip("Only exercised by scripts/test-cross-process-metadata.sh")
        }
        // The first save in a project prepares its state folder. Done before the two writers meet.
        try ShardedMetadataStorage().save(DirectoryMetadataStore(), to: root)
        for index in 0..<32 {
            try Data().write(to: URL(fileURLWithPath: "\(ready)-\(index)"))
            try waitForFile("\(start)-\(index)")

            var metadata = DirectoryMetadata()
            metadata.set("facts", "writer", .string("swift"))
            var store = DirectoryMetadataStore()
            store.entries["Sources/Swift/\(index)"] = metadata
            try store.save(to: root)
            try Data().write(to: URL(fileURLWithPath: "\(ready)-done-\(index)"))
        }
    }

    func testCrossProcessResultContainsBothWriters() throws {
        guard let root = ProcessInfo.processInfo.environment["BURIN_METADATA_INTEROP_ROOT"] else {
            throw XCTSkip("Only exercised by scripts/test-cross-process-metadata.sh")
        }
        let store = try XCTUnwrap(ShardedMetadataStorage().load(from: root))
        for index in 0..<32 {
            XCTAssertEqual(
                store.entries["Sources/Swift/\(index)"]?.get("facts", "writer"),
                .string("swift")
            )
            XCTAssertEqual(
                store.entries["crates/rust/\(index)"]?.get("facts", "writer"),
                .string("rust")
            )
        }
        let shard = URL(fileURLWithPath: root)
            .appendingPathComponent(".harn/metadata/facts/entries.json")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: shard.path + FileTransaction.lockSuffix
        ))
        #if !os(Windows)
        let namespaceDirectory = shard.deletingLastPathComponent().path
        let attributes = try FileManager.default.attributesOfItem(atPath: namespaceDirectory)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        let coordinatorAttributes = try FileManager.default.attributesOfItem(
            atPath: shard.path + FileTransaction.lockSuffix
        )
        XCTAssertEqual((coordinatorAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o644)
        #endif
    }

    private func waitForFile(_ path: String) throws {
        let deadline = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: path) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for cross-process start gate")
                return
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// Deliberately NOT thread-safe: the `MetadataStorage` coordinator must
    /// serialize every backend call, so a plain dictionary here is correct.
    /// If the coordinator ever lets two threads into a method at once this
    /// backend's mutation will trip the Swift runtime / Thread Sanitizer.
    private final class UnsynchronizedBackend: MetadataStorageBackend {
        private(set) var stores: [String: DirectoryMetadataStore] = [:]

        func save(_ store: DirectoryMetadataStore, to projectRoot: String) throws {
            stores[projectRoot] = store
        }

        func load(from projectRoot: String) -> DirectoryMetadataStore? {
            stores[projectRoot]
        }

        func loadShard(for directory: String, from projectRoot: String) -> DirectoryMetadataStore? {
            stores[projectRoot]
        }

        func invalidate(directory: String, in projectRoot: String) {
            stores.removeValue(forKey: projectRoot)
        }
    }

    override func tearDown() {
        // Restore the process-wide singleton so we don't leak the test backend
        // into other suites that touch MetadataStorage.shared.
        MetadataStorage.shared.setBackend(ShardedMetadataStorage())
        super.tearDown()
    }

    func testConcurrentAccessDoesNotRace() {
        let storage = MetadataStorage.shared
        let backend = UnsynchronizedBackend()
        storage.setBackend(backend)

        // Hammer the coordinator from many threads at once. Before the lock,
        // the concurrent dictionary mutations in save/load/invalidate were a
        // data race; with serialization this completes cleanly.
        DispatchQueue.concurrentPerform(iterations: 500) { index in
            let projectRoot = "/tmp/burin-metadata-race/project-\(index % 8)"
            switch index % 4 {
            case 0:
                try? storage.save(DirectoryMetadataStore(), to: projectRoot)
            case 1:
                _ = storage.load(from: projectRoot)
            case 2:
                storage.invalidate(projectRoot: projectRoot)
            default:
                storage.invalidateCache(for: projectRoot)
            }
        }

        // Sanity: the API is still functional after the storm.
        let root = "/tmp/burin-metadata-race/final"
        XCTAssertNoThrow(try storage.save(DirectoryMetadataStore(), to: root))
        XCTAssertNotNil(storage.load(from: root))
    }
}
