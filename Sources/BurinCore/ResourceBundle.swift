import Foundation

/// Public accessor for the BurinCore resource bundle. Exists so test
/// targets can reach the bundled resources without running into the
/// SwiftPM `Bundle.module` ambiguity that fires when a test file
/// imports two SwiftPM targets (each of which generates its own
/// `Bundle.module`).
///
/// Also works around the SPM `.app`-packaging bug: the SPM-generated
/// `Bundle.module` accessor looks for resources at `<App>.app/` (the
/// bundle root), but codesign requires resources to live under
/// `Contents/Resources/`. We search `Bundle.main.resourceURL` first
/// and fall back to `.module` for `swift test` / `swift run`.
public enum BurinCoreResources {
    private final class BundleFinder {}

    public static let bundle: Bundle = {
        if let bundle = locateResourceBundle(named: "burin_BurinCore", finder: BundleFinder.self) {
            return bundle
        }
        return .module
    }()
}

/// Locates a SwiftPM-style resource bundle by name, preferring
/// `Contents/Resources/` (macOS `.app` layout). Returns nil if none of
/// the candidate locations contain the bundle — callers should fall
/// back to the SPM-generated `Bundle.module`, which handles `swift
/// test` correctly but fatalErrors inside an `.app` bundle.
public func locateResourceBundle(named bundleName: String, finder: AnyClass) -> Bundle? {
    let fileName = bundleName + ".bundle"
    let candidates: [URL?] = [
        Bundle.main.resourceURL,
        Bundle(for: finder).resourceURL,
        Bundle.main.bundleURL,
        Bundle(for: finder).bundleURL
    ]
    for candidate in candidates {
        guard let candidate else { continue }
        let path = candidate.appendingPathComponent(fileName).path
        if FileManager.default.fileExists(atPath: path), let bundle = Bundle(path: path) {
            return bundle
        }
    }
    return nil
}
