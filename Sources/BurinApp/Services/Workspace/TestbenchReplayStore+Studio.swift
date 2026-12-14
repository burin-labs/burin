//
//  TestbenchReplayStore+Studio.swift
//  burin
//
//  The run timeline's actions: staged prompt edits, Keep and Discard, and
//  the overflow menu's reveal, copy, export and print.
//

import AppKit
import BurinCore
import Foundation
import UniformTypeIdentifiers

extension TestbenchReplayStore {
    var runName: String {
        selectedTapePath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? "run"
    }

    /// Whether staged edits touch the prompts this call sent.
    func isEdited(_ call: RunModelCall) -> Bool {
        changeSet.touches(renderIDs: call.renders.keys)
    }

    /// Stage `text` as the new wording of one template text fragment.
    func stage(_ fragment: RunTextFragment, text: String, in call: RunModelCall) {
        guard fragment.provenance.isEditable, let renderID = fragment.run.renderID,
              let span = fragment.run.span, let render = call.renders[renderID] else { return }
        let uri = span.templateURI.isEmpty ? render.templateURI : span.templateURI
        changeSet.stage(PromptChangeSet.Edit(
            templatePath: resolveTemplatePath(uri),
            templateURI: uri,
            templateRevision: span.templateRevision,
            renderID: renderID,
            outputStart: span.outputStart,
            original: fragment.run.text,
            replacement: text,
            templateLine: span.templateLine,
            templateColumn: span.templateCol,
            spanBytes: span.outputEnd - span.outputStart
        ))
    }

    func discardEdits() {
        changeSet = PromptChangeSet()
        changeSetGeneration += 1
        sourceStatus = "Dropped the staged prompt edits."
    }

    /// Where Keep may write: the project, and a Harn checkout named for Studio.
    var keepableRoots: [String] {
        [projectRoot, ProcessInfo.processInfo.environment["BURIN_STUDIO_HARN_SRC"]].compactMap { $0 }
    }

    /// Whether any of these edits is to a built-in prompt, which Keep refuses
    /// and the views offer to copy instead.
    func editsBuiltInPrompts(_ edits: PromptChangeSet? = nil) -> Bool {
        let roots = keepableRoots
        return (edits ?? changeSet).edits.values.contains { edit in
            edit.templatePath.map { !PromptKeepPlan.isKeepable($0, roots: roots) } ?? false
        }
    }

    /// Copy the edited passages of every prompt these edits change.
    func copyEditedText(_ edits: PromptChangeSet? = nil) {
        let text = (edits ?? changeSet).editedText
        guard !text.isEmpty else {
            sourceStatus = "There is no edited text to copy."
            return
        }
        copy(text, status: "Copied the edited text. Built-in prompts can't be kept yet, so nothing was written.")
    }

    /// Keep: write the staged edits, or the edits a replay ran with, to their
    /// prompt files, refusing on any conflict or built-in prompt.
    @discardableResult
    func keepEdits(_ edits: PromptChangeSet? = nil) -> Task<Void, Never> {
        let snapshot = edits ?? changeSet
        let tape = selectedTapePath
        let plan = PromptKeepPlan.plan(snapshot, keepableRoots: keepableRoots)
        return Task { @MainActor in
            let result = await MultibufferDocument.keep(plan)
            guard selectedTapePath == tape else { return }
            changeSet.removeKept(snapshot, paths: Set(result.savedPaths))
            if !result.savedPaths.isEmpty {
                changeSetGeneration += 1
                templateFiles = makeTemplateFiles()
            }
            let files = result.savedPaths.map { URL(fileURLWithPath: $0).lastPathComponent }
            if result.errors.isEmpty && files.isEmpty {
                sourceStatus = "There are no file changes to keep."
            } else if result.errors.isEmpty {
                sourceStatus = "Kept the edits in \(files.joined(separator: ", ")). The recorded run is unchanged."
            } else {
                sourceStatus = (files.isEmpty ? "Nothing was kept. " : "Kept \(files.joined(separator: ", ")). ")
                    + result.errors.joined(separator: " ")
            }
        }
    }

    // MARK: - Overflow menu

    func revealRecording() {
        guard let path = selectedTapePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Past this size the clipboard is the wrong place for a run, so Copy offers Save As.
    static let copyRunLimitBytes = 8 << 20

    /// Copy the run's JSON Lines, redacted as the timeline shows it, built off the
    /// main thread; a large run is saved to a file instead.
    func copyRunJSONL() {
        guard let path = selectedTapePath else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        guard size <= Self.copyRunLimitBytes else {
            saveRunJSONL(from: path, bytes: size)
            return
        }
        sourceStatus = "Copying the run…"
        Task { @MainActor in
            let text = await Task.detached(priority: .userInitiated) {
                (try? Data(contentsOf: URL(fileURLWithPath: path))).map(RunTimeline.redactedJSONL)
            }.value
            guard self.selectedTapePath == path else { return }
            if let text {
                copy(text, status: "Copied the run as JSON Lines.")
            } else {
                sourceStatus = "Couldn't read the recording to copy it."
            }
        }
    }

    private func saveRunJSONL(from path: String, bytes: Int) {
        let panel = NSSavePanel()
        panel.message = "This run is \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)), "
            + "too large to copy. Save it as a file instead."
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        panel.nameFieldStringValue = "\(runName).jsonl"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sourceStatus = "Saving the run…"
        Task { @MainActor in
            let error = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
                    try RunTimeline.redactedJSONL(data).write(to: url, atomically: true, encoding: .utf8)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            sourceStatus = error.map { "Couldn't save the run: \($0)" } ?? "Saved the run as \(url.lastPathComponent)."
        }
    }

    func copySelectedRequestJSON() {
        guard let call = selectedCall else { return }
        copy(RunTimelineExport.requestJSON(call), status: "Copied model call \(call.summary.index)'s request.")
    }

    func copyRequestID(_ call: RunModelCallSummary) {
        copy(call.requestID, status: nil)
    }

    func exportMarkdown() {
        guard let timeline else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(runName).md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try RunTimelineExport.markdown(runName: runName, timeline: timeline).write(to: url, atomically: true, encoding: .utf8)
            sourceStatus = "Exported \(url.lastPathComponent)."
        } catch {
            sourceStatus = "Couldn't export: \(error.localizedDescription)"
        }
    }

    /// Print, or Save as PDF from the print panel, the run as text.
    func printRun() {
        guard let timeline else { return }
        let info = NSPrintInfo.shared
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: info.paperSize.width - 72, height: 100))
        view.string = RunTimelineExport.markdown(runName: runName, timeline: timeline)
        view.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
        view.sizeToFit()
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.jobTitle = "Run \(runName)"
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    private func copy(_ text: String, status: String?) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if let status { sourceStatus = status }
    }
}
