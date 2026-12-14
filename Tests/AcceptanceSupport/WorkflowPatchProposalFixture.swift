import Foundation

/// Loads the captured Harn report and derives its ceiling refusal variant.
public enum WorkflowPatchProposalFixture {
    public enum FixtureError: Error {
        case unexpectedValidationShape
        case invalidUTF8
    }

    public static func load(named name: String, from directory: URL) throws -> String {
        let ceilingViolation = name == "pr-monitor-verifier.ceiling-violation"
        let source = ceilingViolation ? "pr-monitor-verifier.validation" : name
        let data = try Data(contentsOf: directory.appendingPathComponent("\(source).json"))
        if !ceilingViolation {
            guard let text = String(data: data, encoding: .utf8) else { throw FixtureError.invalidUTF8 }
            return text
        }

        guard var report = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              report["valid"] as? Bool == true,
              var delta = report["capability_delta"] as? [String: Any],
              let before = delta["before"] as? [String: Any],
              before["side_effect_level"] as? String == "process_exec",
              delta["parent"] is NSNull,
              let widening = delta["widening"] as? [Any], widening.isEmpty else {
            throw FixtureError.unexpectedValidationShape
        }

        var parent = before
        parent["capabilities"] = [String: [String]]()
        parent["side_effect_level"] = "read_only"
        delta["parent"] = parent
        delta["widening"] = [[
            "kind": "side_effect_level",
            "detail": "side_effect_level 'process_exec' exceeds parent ceiling 'read_only'"
        ]]
        report["capability_delta"] = delta
        report["valid"] = false
        let rendered = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        guard let text = String(data: rendered, encoding: .utf8) else { throw FixtureError.invalidUTF8 }
        return text
    }
}
