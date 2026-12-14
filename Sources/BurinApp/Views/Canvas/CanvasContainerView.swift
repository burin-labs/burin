// CanvasContainerView.swift
// burin
//
// Top-level SwiftUI view for a canvas: bezel frame + toolbar + infinite board.
//

import SwiftUI
import AppKit
import CanvasCore
import os

private let canvasContainerLogger = Logger(subsystem: "com.burin.code", category: "CanvasContainer")

struct CanvasContainerView: View {
    @ObservedObject var viewModel: CanvasViewModel
    let themeManager: ThemeManager
    var onClose: () -> Void
    var onOpenFile: (String) -> Void
    var onAskAgent: (CanvasComment) -> Void = { _ in }

    @State private var exportAlert: ExportAlert?

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            CanvasToolbar(
                viewModel: viewModel,
                onClose: onClose,
                onExport: handleExport
            )
            .background(Material.bar)

            Divider()

            // Board inside decorative bezel
            GeometryReader { _ in
                CanvasBezelFrame {
                    CanvasNSViewWrapper(viewModel: viewModel, onAskAgent: onAskAgent)
                }
                .padding(16)
            }
        }
        .alert(item: $exportAlert) { alert in
            Alert(
                title: Text("Exported"),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    // MARK: - Export

    private func handleExport(_ format: CanvasExportFormat) {
        let doc = viewModel.document
        switch format {
        case .svg:
            let svg = CanvasSVGExporter.export(doc)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(svg, forType: .string)
            exportAlert = ExportAlert(message: "SVG copied to clipboard.")
        case .ascii:
            let ascii = CanvasASCIIExporter.export(doc)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ascii, forType: .string)
            exportAlert = ExportAlert(message: "ASCII art copied to clipboard.")
        case .mermaid:
            let mermaid = CanvasMermaidExporter.export(doc)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(mermaid, forType: .string)
            exportAlert = ExportAlert(message: "Mermaid diagram copied to clipboard.")
        case .png:
            exportPNG()
        }
    }

    private func exportPNG() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(viewModel.title).png"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            exportCanvasAsPNG(to: url)
        }
    }

    private func exportCanvasAsPNG(to url: URL) {
        // Render the canvas elements at 2x into a bitmap
        let doc = viewModel.document
        let elements = doc.visibleElements
        guard !elements.isEmpty else { return }

        // Compute bounding box of all elements with 40pt padding
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for el in elements {
            minX = min(minX, CGFloat(el.x.value))
            minY = min(minY, CGFloat(el.y.value))
            maxX = max(maxX, CGFloat(el.x.value + el.width.value))
            maxY = max(maxY, CGFloat(el.y.value + el.height.value))
        }
        let padding: CGFloat = 40
        let contentSize = CGSize(
            width: (maxX - minX + padding * 2) * 2,
            height: (maxY - minY + padding * 2) * 2
        )

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(contentSize.width),
            pixelsHigh: Int(contentSize.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .calibratedRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return }

        NSGraphicsContext.saveGraphicsState()
        guard let ctx = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
        NSGraphicsContext.current = ctx

        // White background
        NSColor.white.setFill()
        NSBezierPath(rect: CGRect(origin: .zero, size: contentSize)).fill()

        NSGraphicsContext.restoreGraphicsState()

        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        do {
            try data.write(to: url)
            exportAlert = ExportAlert(message: "PNG saved to \(url.lastPathComponent).")
        } catch {
            canvasContainerLogger.error("Failed to export PNG to \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            exportAlert = ExportAlert(message: "Failed to save PNG to \(url.lastPathComponent).")
        }
    }
}

private struct ExportAlert: Identifiable {
    let id = UUID()
    let message: String
}
