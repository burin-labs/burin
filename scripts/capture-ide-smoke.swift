import Foundation
import CoreGraphics
import CryptoKit
import Darwin

// Capture only windows owned by the supplied app process. Navigation stays in
// the running product; a screenshot cannot prove that an action completed.
let arguments = CommandLine.arguments
guard arguments.count == 4,
      let owner = Int32(arguments[1]), owner > 0 else {
    fputs("usage: capture-ide-smoke <app-pid> <built-executable> <new-output-directory>\n", stderr)
    exit(2)
}
let expectedExecutable = URL(fileURLWithPath: arguments[2]).resolvingSymlinksInPath()
let output = URL(fileURLWithPath: arguments[3], isDirectory: true)
let files = FileManager.default
guard !files.fileExists(atPath: output.path) else {
    fputs("capture-ide-smoke: output directory already exists\n", stderr)
    exit(2)
}
guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    as? [[String: Any]] else {
    fputs("capture-ide-smoke: window census unavailable\n", stderr)
    exit(1)
}
let owned = windows.filter {
    ($0[kCGWindowOwnerPID as String] as? Int32) == owner
        && ($0[kCGWindowLayer as String] as? Int) == 0
}
guard !owned.isEmpty else {
    fputs("capture-ide-smoke: no visible windows for the supplied app PID\n", stderr)
    exit(1)
}
do {
    // proc_pidpath's header defines its buffer size as 4 * MAXPATHLEN.
    var processPath = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(owner, &processPath, UInt32(processPath.count)) > 0 else {
        throw NSError(domain: "UXCapture", code: 3, userInfo: [NSLocalizedDescriptionKey: "Executable path unavailable"])
    }
    guard let executablePath = String(
        bytes: processPath.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8
    ) else {
        throw NSError(domain: "UXCapture", code: 5, userInfo: [NSLocalizedDescriptionKey: "Executable path is not UTF-8"])
    }
    let executable = URL(fileURLWithPath: executablePath)
        .resolvingSymlinksInPath()
    guard executable == expectedExecutable else {
        throw NSError(domain: "UXCapture", code: 4, userInfo: [NSLocalizedDescriptionKey: "Running executable differs from the supplied build artifact: \(executable.path)"])
    }
    let handle = try FileHandle(forReadingFrom: executable)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        hash.update(data: chunk)
    }
    let executableHash = hash.finalize().map { String(format: "%02x", $0) }.joined()
    try files.createDirectory(at: output, withIntermediateDirectories: true)
    var captures: [[String: Any]] = []
    for window in owned {
        guard let number = window[kCGWindowNumber as String] as? Int else {
            throw NSError(domain: "UXCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Window has no ID"])
        }
        let destination = output.appendingPathComponent("window-\(number).png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(number), destination.path]
        try capture.run()
        capture.waitUntilExit()
        guard capture.terminationStatus == 0,
              let data = try? Data(contentsOf: destination),
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), data.count > 24 else {
            throw NSError(domain: "UXCapture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Window capture failed"])
        }
        captures.append([
            "window_id": number,
            "title": window[kCGWindowName as String] as? String ?? "",
            "bounds": window[kCGWindowBounds as String] ?? [:],
            "file": destination.lastPathComponent
        ])
    }
    let receipt: [String: Any] = [
        "owner_pid": owner, "observed_windows": owned.count, "captured_windows": captures.count,
        "executable": executable.path, "executable_sha256": executableHash,
        "pending_windows": owned.count - captures.count, "captures": captures,
        "claim": "Presentation of visible app-owned windows only; no workflow behavior is proved."
    ]
    let data = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: output.appendingPathComponent("receipt.json"))
    FileHandle.standardOutput.write(Data("Captured \(captures.count) app windows; 0 pending. \(output.path)\n".utf8))
} catch {
    fputs("capture-ide-smoke: \(error.localizedDescription)\n", stderr)
    exit(1)
}
