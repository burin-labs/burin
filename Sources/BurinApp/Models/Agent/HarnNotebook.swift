//
//  HarnNotebook.swift
//  BurinApp
//
//  Data model for the pipeline notebook — a Jupyter-style interactive
//  environment for writing and executing pipeline code with LLM calls.
//

import Foundation
import SwiftUI

// MARK: - Cell status

enum NotebookCellStatus: Equatable {
    case idle
    case running
    case success
    case error
}

// MARK: - Notebook cell

struct NotebookCell: Identifiable {
    let id: UUID
    var source: String
    var output: String
    var status: NotebookCellStatus
    var duration: TimeInterval?

    init(id: UUID = UUID(), source: String = "", output: String = "", status: NotebookCellStatus = .idle) {
        self.id = id
        self.source = source
        self.output = output
        self.status = status
    }
}

// MARK: - Notebook model

@MainActor
class HarnNotebook: ObservableObject {
    @Published var cells: [NotebookCell]
    @Published var isRunning: Bool = false

    static let starterCells: [NotebookCell] = [
        NotebookCell(source: """
            // Welcome to the pipeline notebook!
            // Each cell runs in a shared interpreter. Hit the play button to execute.

            let greeting = "Hello from the notebook!"
            log(greeting)
            """),
        NotebookCell(source: """
            // Variables persist across cells.
            // Try lists, dicts, string interpolation, and closures.

            let languages = ["Swift", "TypeScript", "Go", "Rust", "Python"]
            let count = languages.count
            log("Burin supports \\(count) languages: \\(languages)")
            """),
        NotebookCell(source: """
            // Use builtins to interact with your project.
            // Uncomment a line below and run this cell.

            // let files = list_directory(".")
            // let content = read_file("Package.swift")
            // let results = search("TODO")
            """)
    ]

    init(cells: [NotebookCell]? = nil) {
        self.cells = cells ?? Self.starterCells
    }

    func addCell() {
        cells.append(NotebookCell())
    }

    func deleteCell(id: UUID) {
        guard cells.count > 1 else { return }
        cells.removeAll { $0.id == id }
    }

    func moveCell(from source: IndexSet, to destination: Int) {
        cells.move(fromOffsets: source, toOffset: destination)
    }

    func clearOutputs() {
        for index in cells.indices {
            cells[index].output = ""
            cells[index].status = .idle
            cells[index].duration = nil
        }
    }

    func cellIndex(id: UUID) -> Int? {
        cells.firstIndex { $0.id == id }
    }
}
