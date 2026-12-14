import Foundation

public enum BurinEnvironmentFlag {
    public static func parse(_ raw: String?) -> Bool? {
        guard let raw else {
            return nil
        }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off", "":
            return false
        default:
            return nil
        }
    }

    public static func isEnabled(
        _ key: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        parse(environment[key]) ?? false
    }
}
