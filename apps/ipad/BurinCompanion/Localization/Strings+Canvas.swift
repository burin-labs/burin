//
//  Strings+Canvas.swift
//  BurinCompanion
//

import Foundation

extension L10n {
    enum Canvas {
        static let showAsDiagram = String(localized: "Show as diagram")
        static let loadSampleDrawing = String(localized: "Load sample drawing")
        static let clearPage = String(localized: "Clear page")
        static let morePageOptions = String(localized: "More page options")
        static let addPage = String(localized: "Add page")
        static let deletePage = String(localized: "Delete page")
        static let pagePicker = String(localized: "Page")
        static let toolPicker = String(localized: "Tool")
        static let notePlaceholder = String(localized: "Add a note for the agent (optional)")
        static let sendsWhenAgentFinishes = String(localized: "Sends when the agent finishes")
        static let makeItReal = String(localized: "Make it real")
        static let makeItRealHint = String(localized: "Has the agent build a working prototype of this drawing")
        static let sending = String(localized: "Sending…")
        static let updateQueuedDrawing = String(localized: "Update queued drawing")
        static let sendSketch = String(localized: "Send sketch")
        static let sendChanges = String(localized: "Send changes")

        static func page(_ number: Int) -> String {
            String(localized: "Page \(number)")
        }
        static func pageOf(_ number: Int, _ count: Int) -> String {
            String(localized: "Page \(number) of \(count)")
        }
        static func currentTool(_ tool: String) -> String {
            String(localized: "Tool: \(tool)")
        }
        static func inkColor(_ color: String) -> String {
            String(localized: "Ink color: \(color)")
        }
        static func unsentChanges(_ count: Int) -> String {
            count == 1
                ? String(localized: "1 change since the agent last saw this")
                : String(localized: "\(count) changes since the agent last saw this")
        }
    }

    enum Ink {
        static let pen = String(localized: "Pen")
        static let marker = String(localized: "Marker")
        static let eraser = String(localized: "Eraser")
        static let lasso = String(localized: "Lasso")
        static let black = String(localized: "Black")
        static let blue = String(localized: "Blue")
        static let red = String(localized: "Red")
        static let green = String(localized: "Green")
        static let orange = String(localized: "Orange")
        static let custom = String(localized: "Custom")
    }

    enum Diagram {
        static let reading = String(localized: "Reading the drawing…")
        static let backToInk = String(localized: "Back to ink")

        static func shapes(_ count: Int) -> String {
            count == 1 ? String(localized: "1 shape") : String(localized: "\(count) shapes")
        }
        static func connectors(_ count: Int) -> String {
            count == 1 ? String(localized: "1 connector") : String(localized: "\(count) connectors")
        }
        static func labels(_ count: Int) -> String {
            count == 1 ? String(localized: "1 label") : String(localized: "\(count) labels")
        }
        static func unrecognizedStrokes(_ count: Int) -> String {
            count == 1 ? String(localized: "1 stroke not recognized") : String(localized: "\(count) strokes not recognized")
        }
    }
}
