#if os(macOS)
import Darwin
import Foundation
import XCTest

final class HostCoreLibraryPublicationTests: XCTestCase {
    func testRealPublisherPreservesLoadedMappingAndSkipsUnchangedLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HostCorePublication-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let publisher = repository.appendingPathComponent("scripts/host-core/publish-library.sh")
        let source = root.appendingPathComponent("probe.c")
        let built = root.appendingPathComponent("built.dylib")
        let linked = root.appendingPathComponent("linked.dylib")
        try "int probe(void) { return 73; }".write(to: source, atomically: true, encoding: .utf8)
        try run("/usr/bin/clang", ["-dynamiclib", source.path, "-o", built.path])
        try run("/bin/bash", [publisher.path, built.path, linked.path])
        let inode = try FileManager.default.attributesOfItem(atPath: linked.path)[.systemFileNumber] as? NSNumber
        let handle = try XCTUnwrap(dlopen(linked.path, RTLD_NOW | RTLD_LOCAL))
        defer { dlclose(handle) }
        let symbol = try XCTUnwrap(dlsym(handle, "probe"))
        let probe = unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
        XCTAssertEqual(probe(), 73, "a real nonzero call calibrates the loaded mapping")
        try run("/bin/bash", [publisher.path, built.path, linked.path])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: linked.path)[.systemFileNumber] as? NSNumber, inode)
        try "int probe(void) { return 91; }".write(to: source, atomically: true, encoding: .utf8)
        try run("/usr/bin/clang", ["-dynamiclib", source.path, "-o", built.path])
        try run("/bin/bash", [publisher.path, built.path, linked.path])
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: linked.path)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(probe(), 73, "publication must leave the already loaded artifact callable")
        let reader = root.appendingPathComponent("reader")
        try "#include <dlfcn.h>\nint main(int argc, char **argv) { void *h = dlopen(argv[1], RTLD_NOW); if (!h) return 2; int (*p)(void) = dlsym(h, \"probe\"); return !p || p() != 91; }".write(to: source, atomically: true, encoding: .utf8)
        try run("/usr/bin/clang", [source.path, "-o", reader.path])
        try run(reader.path, [linked.path])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".publish.") })
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "owning publication command must finish successfully")
        guard process.terminationStatus == 0 else { throw CocoaError(.executableRuntimeMismatch) }
    }
}
#endif
