#!/usr/bin/env swift
import AppKit

func writeStderr(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

func writeStdout(_ message: String) {
    FileHandle.standardOutput.write(Data(message.utf8))
}

func report(_ message: String) {
    writeStderr(message)
}

guard CommandLine.arguments.count == 5 else {
    report("usage: build-icon.swift <source.png> <small.svg> <output.icns> <asset-directory>\n")
    exit(2)
}

let src = URL(fileURLWithPath: CommandLine.arguments[1])
let smallSrc = URL(fileURLWithPath: CommandLine.arguments[2])
let dst = URL(fileURLWithPath: CommandLine.arguments[3])
let assetDirectory = URL(fileURLWithPath: CommandLine.arguments[4])

guard let image = NSImage(contentsOf: src) else {
    report("failed to load \(src.path)\n")
    exit(1)
}

guard let smallImage = NSImage(contentsOf: smallSrc) else {
    report("failed to load \(smallSrc.path)\n")
    exit(1)
}

let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
do {
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
} catch {
    report("failed to create temporary directory: \(error)\n")
    exit(1)
}

func render(size: Int, to url: URL) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 32
    ) else {
        report("failed to allocate bitmap for size \(size)\n")
        exit(1)
    }

    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    (size == 16 ? smallImage : image).draw(
        in: NSRect(x: 0, y: 0, width: size, height: size),
        from: .zero,
        operation: .copy,
        fraction: 1.0
    )
    NSGraphicsContext.restoreGraphicsState()

    guard let data = rep.representation(using: .png, properties: [:]) else {
        report("failed to render size \(size)\n")
        exit(1)
    }
    try data.write(to: url)
    try data.write(to: assetDirectory.appendingPathComponent("icon_\(size)x\(size).png"))
}

let outputs: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (size, name) in outputs {
    try render(size: size, to: workDir.appendingPathComponent(name))
}

let proc = Process()
proc.launchPath = "/usr/bin/iconutil"
proc.arguments = ["-c", "icns", workDir.path, "-o", dst.path]
do {
    try proc.run()
    proc.waitUntilExit()
} catch {
    report("failed to run iconutil: \(error)\n")
    exit(1)
}

try? FileManager.default.removeItem(at: workDir)

if proc.terminationStatus != 0 {
    exit(proc.terminationStatus)
}
writeStdout("wrote \(dst.path)\n")
