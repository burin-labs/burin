import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class ConversationManagerSkillCatalogCacheTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ConversationManagerSkillCatalogCacheTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testProjectSkillCatalogSnapshotDoesNotMutateSharedCache() throws {
        SkillCatalog.shared.refresh()
        let cachedNames = SkillCatalog.shared.all().map(\.name)

        let root = try makeTemporaryDirectory("skills-snapshot")
        let skillName = "snapshot-\(UUID().uuidString.prefix(8).lowercased())"
        try writeProjectSkill(
            root: root,
            name: skillName,
            description: "Project-only skill",
            body: "This project skill should be visible through snapshots only."
        )

        let manager = ConversationManager(
            defaults: defaults,
            workspaceTrustResolver: ConversationManagerTrustTestSupport.resolver(trustedRoots: [root])
        )
        let entries = manager.skillCatalogEntries(for: root)
        let names = entries.compactMap { entry -> String? in
            guard case .dict(let object) = entry,
                  case .string(let name) = object["name"]
            else {
                return nil
            }
            return name
        }

        XCTAssertTrue(names.contains(skillName))
        XCTAssertEqual(SkillCatalog.shared.all().map(\.name), cachedNames)
    }

    private func makeTemporaryDirectory(_ name: String) throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ConversationManagerSkillCatalogCacheTests-\(UUID().uuidString)-\(name)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return (path as NSString).standardizingPath
    }

    private func writeProjectSkill(
        root: String,
        name: String,
        description: String,
        body: String
    ) throws {
        let dir = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent(".burin/skills/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        ---
        name: \(name)
        description: \(description)
        ---

        \(body)
        """.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }
}
