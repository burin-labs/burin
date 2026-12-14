import XCTest
@testable import BurinCore

final class ConnectorRecoveryTests: XCTestCase {
    func testFixtureStatusRowsCoverRecoveryActions() throws {
        let report = try loadFixture()
        let rows = ConnectorRecoveryRenderer.rows(from: report)

        XCTAssertEqual(rows.count, report.connectors.count)
        let healthy = try XCTUnwrap(rows.first(where: { $0.id == "github" }))
        XCTAssertTrue(healthy.isUsable)
        XCTAssertEqual(healthy.action, .connected)
        let expected: [(String, ConnectorRecoveryAction)] = [
            ("slack", .connect), ("linear", .reauthorizeScopes), ("gitlab", .reauthorize),
            ("render-logs", .retry), ("logging", .install), ("github-private-repo", .grantAccess)
        ]
        for (id, action) in expected {
            let row = try XCTUnwrap(rows.first(where: { $0.id == id }))
            XCTAssertFalse(row.isUsable)
            XCTAssertEqual(row.action, action)
            XCTAssertFalse(row.statusLabel.isEmpty)
            XCTAssertFalse(row.actionLabel.isEmpty)
        }
    }

    func testInlineBlockerMessageUsesGenericRecoveryCopy() throws {
        let report = try loadFixture()
        let message = try XCTUnwrap(ConnectorRecoveryRenderer.inlineBlockerMessage(from: report))

        let blockers = ConnectorRecoveryRenderer.rows(from: report).filter { !$0.isUsable }
        XCTAssertGreaterThanOrEqual(blockers.count, 3)
        for row in blockers.prefix(3) {
            XCTAssertTrue(message.contains(row.id))
            XCTAssertTrue(message.contains(row.actionLabel))
        }
    }

    func testFriendlyManifestNameResolvesWithoutAHostAliasTable() throws {
        let json = """
        {
          "schema_version": 1,
          "connectors": [{
            "id": "google_workspace",
            "service": {"name": "Google", "description": "Calendar and Gmail."},
            "installed": true,
            "usable": false,
            "status": "missing_auth",
            "reason": "Sign in.",
            "required_scopes": [],
            "missing_scopes": [],
            "required_secrets": [],
            "missing_secrets": [],
            "health_checks": [],
            "recovery": {}
          }]
        }
        """
        let report = try JSONDecoder().decode(HarnConnectStatusReport.self, from: Data(json.utf8))

        XCTAssertEqual(ConnectorRecoveryRenderer.connectorID(matching: "Google", in: report), "google_workspace")
        XCTAssertEqual(ConnectorRecoveryRenderer.connectorID(matching: "google_workspace", in: report), "google_workspace")
        XCTAssertNil(ConnectorRecoveryRenderer.connectorID(matching: "Other", in: report))
    }

    func testSetupPlanRendererUsesHarnContract() throws {
        let json = """
        {
          "schema_version": 1,
          "connector": "github",
          "service": {
            "name": "GitHub",
            "description": "Repositories, issues, and pull requests."
          },
          "installed": true,
          "manifest": "harn.toml",
          "auth_type": "oauth",
          "flow": "browser",
          "required_scopes": ["repo", "workflow"],
          "required_secrets": [],
          "setup_command": ["harn", "connect", "setup", "--connector", "github"],
          "validation_command": ["harn", "connect", "status", "--json"],
          "health_checks": [],
          "recovery": {
            "missing_auth": "Open OAuth and approve the requested scopes."
          },
          "steps": [
            {
              "id": "oauth",
              "title": "Open OAuth",
              "command": ["harn", "connect", "setup", "--connector", "github"],
              "body": "Approve repo and workflow scopes."
            }
          ]
        }
        """
        let plan = try JSONDecoder().decode(HarnConnectorSetupPlan.self, from: Data(json.utf8))
        let lines = ConnectorSetupPlanRenderer.lines(from: plan)

        XCTAssertTrue(lines.contains("GitHub: installed"))
        XCTAssertTrue(lines.contains("Repositories, issues, and pull requests."))
        XCTAssertTrue(lines.contains("auth: oauth"))
        XCTAssertTrue(lines.contains("required scopes: repo, workflow"))
        XCTAssertTrue(lines.contains("Open OAuth"))
        XCTAssertTrue(lines.contains("  command: harn connect setup --connector github"))
        XCTAssertTrue(lines.contains("  Approve repo and workflow scopes."))
        XCTAssertTrue(lines.contains("validate: harn connect status --json"))
    }

    func testRecoveryDoesNotExposeInternalSecretNames() {
        let status = HarnConnectorStatus(
            id: "duffel",
            installed: true,
            usable: false,
            status: .missingAuth,
            reason: "Missing credential",
            requiredSecrets: ["duffel/test-access-token"],
            missingSecrets: ["duffel/test-access-token"]
        )

        let row = ConnectorRecoveryRow(status: status)

        XCTAssertFalse(row.detail.isEmpty)
        XCTAssertFalse(row.detail.contains("test-access-token"))
    }

    /// A credential stored with `harn connect api-key` reaches the agent, so
    /// no Burin store may downgrade the row that reports it.
    func testCredentialHarnResolvedStaysConnectedWithNoBurinEntry() throws {
        let report = try Self.decodeReport(status: "healthy", missingSecrets: [])

        let row = try XCTUnwrap(
            ConnectorRecoveryRenderer.rows(from: report, availableCredentialAccounts: []).first
        )

        XCTAssertTrue(row.isUsable)
        XCTAssertEqual(row.detail, report.connectors[0].reason)
        XCTAssertFalse(row.detail.contains("test-access-token"))
    }

    /// The control: with no credential in any store, the setup prompt is the
    /// correct answer and must survive.
    func testConnectorWithNoCredentialAnywhereStillReportsMissingAuth() throws {
        let report = try Self.decodeReport(
            status: "missing_auth",
            missingSecrets: ["duffel/test-access-token"]
        )

        let row = try XCTUnwrap(
            ConnectorRecoveryRenderer.rows(from: report, availableCredentialAccounts: []).first
        )

        XCTAssertFalse(row.isUsable)
        XCTAssertEqual(row.action, .pasteAPIKey)
        XCTAssertFalse(row.actionLabel.isEmpty)
        XCTAssertFalse(row.detail.isEmpty)
        XCTAssertFalse(row.detail.contains("test-access-token"))
    }

    /// The gap Burin does own: a key pasted through Burin's setup flow lands in
    /// Burin's own store, which Harn never reads.
    func testCredentialOnlyBurinCanSeeClearsHarnMissingAuth() throws {
        let report = try Self.decodeReport(
            status: "missing_auth",
            missingSecrets: ["duffel/test-access-token"]
        )

        let row = try XCTUnwrap(
            ConnectorRecoveryRenderer.rows(
                from: report,
                availableCredentialAccounts: ["duffel/test-access-token"]
            ).first
        )

        XCTAssertTrue(row.isUsable)
        XCTAssertFalse(row.detail.isEmpty)
        XCTAssertEqual(
            report.connectors[0].credentialEnvironment.first?.environmentNames,
            ["DUFFEL_TEST_ACCESS_TOKEN"]
        )
        XCTAssertEqual(
            ConnectorRecoveryRenderer.availableCredentialAccounts(
                in: report,
                storedAccounts: [],
                presentEnvironmentNames: ["DUFFEL_TEST_ACCESS_TOKEN"]
            ),
            ["duffel/test-access-token"]
        )
    }

    private static func decodeReport(
        status: String,
        missingSecrets: [String]
    ) throws -> HarnConnectStatusReport {
        let missing = missingSecrets.map { "\"\($0)\"" }.joined(separator: ", ")
        let json = """
        {
          "schema_version": 1,
          "connectors": [{
            "id": "duffel",
            "service": {"name": "Duffel", "description": "Test flight offers and orders."},
            "installed": true,
            "usable": \(status == "healthy"),
            "status": "\(status)",
            "reason": "connector is installed and credentials are present",
            "auth_type": "api_key",
            "required_secrets": ["duffel/test-access-token"],
            "missing_secrets": [\(missing)],
            "recovery": {"missing_auth": "Finish setup to connect this service."},
            "credential_environment": [{
              "secret": "duffel/test-access-token",
              "environment_names": ["DUFFEL_TEST_ACCESS_TOKEN"]
            }]
          }]
        }
        """
        return try JSONDecoder().decode(HarnConnectStatusReport.self, from: Data(json.utf8))
    }

    func testAvailableBurinCredentialDoesNotMaskProviderFailure() {
        let status = HarnConnectorStatus(
            id: "duffel",
            installed: true,
            usable: false,
            status: .revokedCredentials,
            reason: "The provider rejected the credential.",
            requiredSecrets: ["duffel/test-access-token"]
        )

        let row = ConnectorRecoveryRow(
            status: status,
            availableCredentialAccounts: ["duffel/test-access-token"]
        )

        XCTAssertFalse(row.isUsable)
        XCTAssertEqual(row.action, .reauthorize)
        XCTAssertFalse(row.actionLabel.isEmpty)
    }

    func testSetupPlanDoesNotExposeInternalSecretNames() throws {
        let json = """
        {
          "schema_version": 1,
          "connector": "duffel",
          "installed": true,
          "auth_type": "api_key",
          "required_secrets": ["duffel/test-access-token"]
        }
        """
        let plan = try JSONDecoder().decode(HarnConnectorSetupPlan.self, from: Data(json.utf8))

        let lines = ConnectorSetupPlanRenderer.lines(from: plan)

        XCTAssertTrue(lines.contains("credentials: required"))
        XCTAssertFalse(lines.joined(separator: " ").contains("test-access-token"))
    }

    func testBrowserSetupUsesOnlyHarnDerivedSecretFreeLaunchCommand() throws {
        let json = """
        {
          "schema_version": 1,
          "connector": "google_workspace",
          "installed": true,
          "auth_type": "oauth2",
          "configuration_environment": [
            {
              "field": "oauth_client_id",
              "environment_names": ["GOOGLE_OAUTH_CLIENT_ID"]
            }
          ],
          "launch_command": ["harn", "connect", "google_workspace", "--json"],
          "setup_command": ["harn", "connect", "google_workspace", "--client-id", "PLACEHOLDER"],
          "steps": [
            {
              "id": "authorize",
              "title": "Sign in",
              "command": ["harn", "connect", "google_workspace", "--client-id", "PLACEHOLDER"],
              "body": "Review the requested permissions in your browser."
            }
          ]
        }
        """
        let plan = try JSONDecoder().decode(HarnConnectorSetupPlan.self, from: Data(json.utf8))

        XCTAssertEqual(plan.validatedLaunchArguments, ["connect", "google_workspace", "--json"])
        XCTAssertEqual(
            plan.nativeSetupMethod,
            .browser(arguments: ["connect", "google_workspace", "--json"])
        )
        let rendered = ConnectorSetupPlanRenderer.lines(from: plan).joined(separator: "\n")
        XCTAssertTrue(rendered.contains("oauth client id can be read from: GOOGLE_OAUTH_CLIENT_ID"))
        XCTAssertFalse(rendered.contains("PLACEHOLDER"))

        let altered = json.replacingOccurrences(
            of: "[\"harn\", \"connect\", \"google_workspace\", \"--json\"]",
            with: "[\"sh\", \"-c\", \"unsafe\"]"
        )
        let unsafePlan = try JSONDecoder().decode(
            HarnConnectorSetupPlan.self,
            from: Data(altered.utf8)
        )
        XCTAssertNil(unsafePlan.validatedLaunchArguments)
        XCTAssertEqual(unsafePlan.nativeSetupMethod, .instructionsOnly)
    }

    func testSingleAPIKeyPlanUsesValidatedLocalCredentialAccount() throws {
        let json = """
        {
          "schema_version": 1,
          "connector": "duffel",
          "installed": true,
          "auth_type": "api_key",
          "required_secrets": ["duffel/test-access-token"]
        }
        """
        let plan = try JSONDecoder().decode(HarnConnectorSetupPlan.self, from: Data(json.utf8))

        XCTAssertEqual(
            plan.nativeSetupMethod,
            .credential(account: ConnectorCredentialAccount(rawValue: "duffel/test-access-token")!)
        )

        for unsafeAccount in ["../../unsafe", "/absolute", "unsafe/", "unsafe//account", "UPPERCASE"] {
            let altered = json.replacingOccurrences(
                of: "duffel/test-access-token",
                with: unsafeAccount
            )
            let unsafePlan = try JSONDecoder().decode(
                HarnConnectorSetupPlan.self,
                from: Data(altered.utf8)
            )
            XCTAssertEqual(unsafePlan.nativeSetupMethod, .instructionsOnly)
        }
    }

    private func loadFixture() throws -> HarnConnectStatusReport {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("spec/connector-status-fixtures.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(HarnConnectStatusReport.self, from: data)
    }
}
