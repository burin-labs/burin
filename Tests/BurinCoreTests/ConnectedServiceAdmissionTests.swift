import XCTest

@testable import BurinCore

/// The IDE and the TUI must admit the same connectors.
///
/// The two hosts share no code, so the rule is written twice: here in Swift
/// and in `burin_tui_util::connected_services` in Rust. Both read the same
/// case table, which is what keeps them from drifting into disagreeing about
/// what the agent can see (bc#6294). The Rust half lives in
/// `crates/burin-tui/util/src/connected_services.rs`.
final class ConnectedServiceAdmissionTests: XCTestCase {
    private struct AdmissionCase: Decodable {
        let name: String
        let usable: [String]
        let enabled: [String]
        let disabled: [String]
        let admitted: [String]
    }

    private struct AdmissionCaseTable: Decodable {
        let cases: [AdmissionCase]
    }

    private func services(_ identifiers: [String]) throws -> [ConnectedService] {
        try identifiers.map {
            try XCTUnwrap(ConnectedService(rawValue: $0), "not a valid connector id: \($0)")
        }
    }

    func testAdmissionMatchesTheSharedCaseTable() throws {
        let url = try XCTUnwrap(
            BurinCoreResources.bundle.url(
                forResource: "connected_service_admission_cases",
                withExtension: "json",
                subdirectory: "contracts"
            ),
            "contracts/connected_service_admission_cases.json is missing from the bundle"
        )
        let table = try JSONDecoder().decode(AdmissionCaseTable.self, from: Data(contentsOf: url))
        XCTAssertFalse(table.cases.isEmpty, "the shared case table must not be empty")

        for admissionCase in table.cases {
            let settings = ConnectedServicesSettings(
                enabled: try services(admissionCase.enabled),
                disabled: try services(admissionCase.disabled)
            )
            XCTAssertEqual(
                settings.admittedIdentifiers(usable: try services(admissionCase.usable)),
                admissionCase.admitted,
                admissionCase.name
            )
        }
    }

    func testUnavailableProjectionRespectsDeclineAndKeepsDiagnosticsPrivate() throws {
        let data = Data(#"""
        {"schema_version":1,"connectors":[
          {"id":"duffel","installed":true,"usable":false,"status":"missing_auth",
           "reason":"private diagnostic","missing_secrets":["duffel/token"],
           "service":{"name":"Duffel","description":"Flights"},
           "recovery":{"missing_auth":"Finish Duffel setup."}},
          {"id":"google_workspace","installed":true,"usable":false,"status":"expired_credentials",
           "service":{"name":"Google Workspace","description":"Mail"},
           "recovery":{"expired_credentials":"Reconnect Google Workspace."}},
          {"id":"ready","installed":true,"usable":true,"status":"healthy",
           "service":{"name":"Ready","description":"Ready"}},
          {"id":"bad id","installed":true,"usable":false,"status":"missing_auth",
           "service":{"name":"Malformed","description":"Bad"}},
          {"id":"unknown","installed":true,"usable":false,"status":"future_state",
           "service":{"name":"Unknown","description":"Unknown"}}
        ]}
        """#.utf8)
        let report = try JSONDecoder().decode(HarnConnectStatusReport.self, from: data)
        let projected = ConnectedServiceAdmission.pipelineInputValue(
            report: report,
            settings: ConnectedServicesSettings(disabled: [.googleWorkspace])
        )
        let unavailable = try XCTUnwrap(projected.objectValue?["unavailable"]?.arrayValue)
        XCTAssertEqual(unavailable.count, 1)
        XCTAssertEqual(unavailable[0].objectValue?["id"]?.stringValue, "duffel")
        XCTAssertEqual(unavailable[0].objectValue?["recovery"]?.stringValue, "Finish Duffel setup.")
        let description = String(describing: projected)
        XCTAssertFalse(description.contains("duffel/token"))
        XCTAssertFalse(description.contains("private diagnostic"))
        XCTAssertFalse(description.contains("Reconnect Google Workspace."))

        let unavailableOnMissingReport = ConnectedServiceAdmission.pipelineInputValue(
            report: nil,
            settings: ConnectedServicesSettings()
        )
        XCTAssertEqual(unavailableOnMissingReport.objectValue?["unavailable"]?.arrayValue?.count, 0)
    }
}
