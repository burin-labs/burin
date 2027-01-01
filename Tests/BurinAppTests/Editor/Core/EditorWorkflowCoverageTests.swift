import XCTest
@testable import BurinApp

final class UntitledFilePlannerTests: XCTestCase {
    private var tempDir: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "BurinUntitledPlannerTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testDefaultBaseDirectoryUsesSelectedFileParent() throws {
        let nested = (tempDir as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        let file = (nested as NSString).appendingPathComponent("main.swift")
        FileManager.default.createFile(atPath: file, contents: nil)

        let base = UntitledFilePlanner.defaultBaseDirectory(
            selectedFilePath: file,
            projectRoot: tempDir
        )

        XCTAssertEqual(base, nested)
    }

    func testNextUntitledPathSkipsExistingAndOpenDocs() {
        let existing = (tempDir as NSString).appendingPathComponent("Untitled")
        let openDoc = (tempDir as NSString).appendingPathComponent("Untitled-1")
        FileManager.default.createFile(atPath: existing, contents: nil)

        let path = UntitledFilePlanner.nextUntitledPath(
            selectedFilePath: nil,
            projectRoot: tempDir,
            openDocumentPaths: [openDoc]
        )

        XCTAssertEqual(path, (tempDir as NSString).appendingPathComponent("Untitled-2"))
    }

    func testNextUntitledPathPreservesPreferredExtension() {
        let path = UntitledFilePlanner.nextUntitledPath(
            selectedFilePath: nil,
            projectRoot: tempDir,
            openDocumentPaths: [],
            preferredExtension: ".swift"
        )

        XCTAssertEqual(path, (tempDir as NSString).appendingPathComponent("Untitled.swift"))
    }

    func testResolvedFirstSavePathUsesDraftDirectoryAndSanitizesName() {
        let draftPath = (tempDir as NSString).appendingPathComponent("Untitled.swift")

        let resolved = UntitledFilePlanner.resolvedFirstSavePath(
            draftPath: draftPath,
            proposedFileName: "  src/FeatureView.swift  "
        )

        XCTAssertEqual(resolved, (tempDir as NSString).appendingPathComponent("FeatureView.swift"))
    }
}

@MainActor
final class DocumentModelDraftTests: XCTestCase {
    private var tempDir: String!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = NSTemporaryDirectory() + "BurinDocumentDraftTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: tempDir)
        try await super.tearDown()
    }

    func testDraftDoesNotCreateFileUntilSave() async {
        let draftPath = (tempDir as NSString).appendingPathComponent("Untitled.swift")
        let savedPath = (tempDir as NSString).appendingPathComponent("FeatureView.swift")
        let document = DocumentModel(filePath: draftPath)

        document.change(to: "struct FeatureView {}", basedOn: document.content)
        document.markAsUnsavedDraft()

        XCTAssertFalse(FileManager.default.fileExists(atPath: draftPath))
        XCTAssertTrue(document.isUntitledDraft)

        document.prepareForFirstSave(at: savedPath)
        await document.save()

        XCTAssertFalse(FileManager.default.fileExists(atPath: draftPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath))
        XCTAssertFalse(document.isUntitledDraft)
    }
}

final class BreadcrumbSegmentIdentityTests: XCTestCase {
    func testFolderSegmentIDIsStable() {
        let first = BreadcrumbSegment(
            kind: .folder,
            label: "routes",
            icon: "folder",
            iconColor: .gray,
            fullPath: "/tmp/project/src/routes"
        )
        let second = BreadcrumbSegment(
            kind: .folder,
            label: "routes",
            icon: "folder",
            iconColor: .gray,
            fullPath: "/tmp/project/src/routes"
        )

        XCTAssertEqual(first.id, second.id)
    }

    func testDifferentKindsProduceDifferentIDs() {
        let folder = BreadcrumbSegment(
            kind: .folder,
            label: "src",
            icon: "folder",
            iconColor: .gray,
            fullPath: "/tmp/project/src"
        )
        let file = BreadcrumbSegment(
            kind: .file,
            label: "src",
            icon: "doc",
            iconColor: .gray,
            fullPath: "/tmp/project/src"
        )

        XCTAssertNotEqual(folder.id, file.id)
    }
}
