struct TabCloseRequest {
    var paths: [String]
    let originalSelection: String?
}

enum EditorAlert {
    case saveChanges, enrichment
}
