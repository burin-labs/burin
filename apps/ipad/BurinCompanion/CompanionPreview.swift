import Foundation

/// Preview inputs own their storage and never discover or reconnect to a Mac.
/// The normal app keeps its durable notebook and connection lifecycle.
@MainActor
enum CompanionPreview {
    static var isEnabled: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "BurinSampleDiagram")
        #else
        false
        #endif
    }

    static func makeLibrary(at url: URL = SketchLibrary.defaultURL) -> SketchLibrary {
        #if DEBUG
        if isEnabled {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("BurinDrawPreview", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let library = SketchLibrary(url: directory.appendingPathComponent("sketches.json"))
            if let region = library.selected.regions.first {
                library.updateRegion(documentID: library.selectedID, regionID: region.id, drawing: SampleDrawing.make(), note: "")
            }
            return library
        }
        #endif
        return SketchLibrary(url: url)
    }
}
