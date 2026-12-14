//
//  NativeCodeEditorView+TextCoordinator+NextEdit.swift
//  burin
//
//  Tab-to-jump next-edit prediction lifecycle.
//

import AppKit

extension NativeCodeEditorView.Coordinator {
    func captureNextEditSeed(
        affectedCharRange: NSRange,
        replacementString: String?,
        in textView: NSTextView
    ) {
        guard !isApplyingNextEditPrediction,
              enableGhostText,
              UserDefaults.standard.bool(forKey: "enableGhostText")
        else { return }

        pendingNextEditSeed = NextEditPredictionService.seed(
            beforeContent: textView.string,
            affectedRange: affectedCharRange,
            replacementString: replacementString,
            filePath: filePath,
            projectRoot: ProjectStateManager.shared.projectRoot
        )
        if pendingNextEditSeed == nil {
            dismissNextEditPrediction(reason: .superseded)
        }
    }

    func activateNextEditPredictionIfNeeded(afterContent content: String) {
        guard !isApplyingNextEditPrediction else { return }
        guard let seed = pendingNextEditSeed else { return }
        pendingNextEditSeed = nil

        guard let chain = NextEditPredictionService.chain(from: seed, afterContent: content) else {
            dismissNextEditPrediction(reason: .superseded)
            return
        }

        dismissGhostText(reason: .superseded)
        dismissNextEditPrediction(reason: .superseded)
        nextEditChain = chain
        nextEditPreviewPhase = .available
        renderNextEditPreview()
    }

    func handleNextEditKeys(_ event: NSEvent, in textView: NSTextView) -> Bool {
        guard nextEditChain != nil else { return false }
        if event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) {
            switch nextEditPreviewPhase {
            case .available:
                jumpToNextEditCandidate(in: textView)
            case .previewing:
                acceptNextEditCandidate(in: textView)
            }
            return true
        }
        if event.keyCode == 53 {
            dismissNextEditPrediction()
            return true
        }
        dismissNextEditPrediction()
        return false
    }

    func renderNextEditPreview() {
        guard let textView,
              let candidate = currentNextEditCandidate(),
              isCandidateStillValid(candidate, in: textView.string),
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else {
            clearNextEditDisplay()
            return
        }

        clearNextEditDisplay()
        recordNextEditShown(candidate, in: textView.string)
        paintNextEditOriginalRange(candidate, in: textView)

        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: NSMaxRange(candidate.range), length: 0),
            actualCharacterRange: nil
        )
        let boundingRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let origin = NSPoint(
            x: boundingRect.maxX + textView.textContainerOrigin.x,
            y: boundingRect.minY + textView.textContainerOrigin.y
        )

        let label = NSTextField(labelWithString: "-> \(candidate.replacementText)")
        label.font = currentFont
        label.textColor = NSColor.systemGreen.withAlphaComponent(0.72)
        label.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.70)
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.sizeToFit()

        let maxWidth = textView.visibleRect.maxX - origin.x - 20
        if label.frame.width > maxWidth {
            label.frame.size.width = max(0, maxWidth)
        }

        label.frame.origin = origin
        textView.addSubview(label)
        nextEditOverlay = label
    }

    func dismissNextEditPrediction(reason: InlineCompletionReplayRecorder.Decision = .dismissed) {
        recordNextEditDecisionIfPending(reason)
        nextEditChain = nil
        nextEditPreviewPhase = .available
        clearNextEditDisplay()
    }

    func clearNextEditDisplay() {
        if let range = nextEditHighlightedRange,
           let layoutManager = textView?.layoutManager {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            layoutManager.removeTemporaryAttribute(.strikethroughStyle, forCharacterRange: range)
            layoutManager.removeTemporaryAttribute(.strikethroughColor, forCharacterRange: range)
        }
        nextEditHighlightedRange = nil
        nextEditOverlay?.removeFromSuperview()
        nextEditOverlay = nil
    }

    func validateNextEditSelection(_ selections: [NSRange]) {
        guard !isSelectingNextEditPrediction,
              nextEditChain != nil else { return }
        guard nextEditPreviewPhase == .previewing,
              let candidate = currentNextEditCandidate(),
              selections.count == 1,
              NSEqualRanges(selections[0], candidate.range) else {
            dismissNextEditPrediction()
            return
        }
    }

    private func currentNextEditCandidate() -> NextEditPredictionCandidate? {
        nextEditChain?.candidates.first
    }

    private func jumpToNextEditCandidate(in textView: NSTextView) {
        guard let candidate = currentNextEditCandidate(),
              isCandidateStillValid(candidate, in: textView.string) else {
            dismissNextEditPrediction(reason: .superseded)
            return
        }

        nextEditPreviewPhase = .previewing
        isSelectingNextEditPrediction = true
        textView.setSelectedRange(candidate.range)
        textView.scrollRangeToVisible(candidate.range)
        updateEditorStateProvider(from: textView, selections: [candidate.range])
        isSelectingNextEditPrediction = false
        renderNextEditPreview()
    }

    private func acceptNextEditCandidate(in textView: NSTextView) {
        guard let chain = nextEditChain,
              let candidate = currentNextEditCandidate(),
              isCandidateStillValid(candidate, in: textView.string) else {
            dismissNextEditPrediction(reason: .superseded)
            return
        }

        clearNextEditDisplay()
        let replacementLength = (candidate.replacementText as NSString).length
        isApplyingNextEditPrediction = true
        isSelectingNextEditPrediction = true
        let didApply: Bool
        if textView.shouldChangeText(in: candidate.range, replacementString: candidate.replacementText) {
            textView.replaceCharacters(in: candidate.range, with: candidate.replacementText)
            textView.setSelectedRange(NSRange(location: candidate.range.location + replacementLength, length: 0))
            textView.didChangeText()
            didApply = true
        } else {
            didApply = false
        }
        isSelectingNextEditPrediction = false
        isApplyingNextEditPrediction = false

        guard didApply else {
            dismissNextEditPrediction(reason: .dismissed)
            return
        }

        GhostTextTelemetry.shared.recordNextEditAcceptance()
        recordNextEditDecisionIfPending(.accepted)

        let nextSeed = NextEditPredictionSeed(
            chainID: chain.id,
            filePath: chain.seed.filePath,
            projectRoot: chain.seed.projectRoot,
            language: chain.seed.language,
            originalText: chain.seed.originalText,
            replacementText: chain.seed.replacementText,
            editedRangeBefore: candidate.range,
            cursorAfterEdit: candidate.range.location + replacementLength
        )

        guard let nextChain = NextEditPredictionService.chain(from: nextSeed, afterContent: textView.string) else {
            finishNextEditChain()
            return
        }

        nextEditChain = nextChain
        nextEditPreviewPhase = .previewing
        jumpToNextEditCandidate(in: textView)
    }

    private func finishNextEditChain() {
        nextEditChain = nil
        nextEditPreviewPhase = .available
        clearNextEditDisplay()
    }

    private func isCandidateStillValid(_ candidate: NextEditPredictionCandidate, in content: String) -> Bool {
        let text = content as NSString
        guard candidate.range.location != NSNotFound,
              NSMaxRange(candidate.range) <= text.length else { return false }
        return text.substring(with: candidate.range) == candidate.originalText
    }

    private func paintNextEditOriginalRange(_ candidate: NextEditPredictionCandidate, in textView: NSTextView) {
        guard let layoutManager = textView.layoutManager else { return }
        let removalTint = NSColor.systemRed.withAlphaComponent(0.14)
        layoutManager.addTemporaryAttribute(.backgroundColor, value: removalTint, forCharacterRange: candidate.range)
        layoutManager.addTemporaryAttribute(
            .strikethroughStyle,
            value: NSUnderlineStyle.single.rawValue,
            forCharacterRange: candidate.range
        )
        layoutManager.addTemporaryAttribute(
            .strikethroughColor,
            value: NSColor.systemRed.withAlphaComponent(0.7),
            forCharacterRange: candidate.range
        )
        nextEditHighlightedRange = candidate.range
    }

    private func recordNextEditShown(_ candidate: NextEditPredictionCandidate, in content: String) {
        guard nextEditShownCandidateID != candidate.id || nextEditReplayHandle == nil else { return }
        recordNextEditDecisionIfPending(.superseded)

        let prompt = nextEditPromptSlice(candidate, in: content)
        let event = InlineCompletionReplayRecorder.ShownEvent(
            language: nextEditChain?.seed.language ?? language,
            filePath: candidate.filePath,
            cursorOffset: candidate.range.location,
            provider: "deterministic",
            modelID: "same-buffer-token-propagation",
            local: true,
            prefix: prompt.prefix,
            suffix: prompt.suffix,
            suggestion: candidate.replacementText,
            cached: false,
            timedOut: false,
            latencyMs: 0,
            usage: .noInference,
            completionKind: .nextEdit,
            chainID: candidate.chainID,
            candidateIndex: candidate.index,
            replacementRange: candidate.range,
            originalText: candidate.originalText
        )
        let governance = InlineCompletionPolicy.effectiveGovernance(projectRoot: nextEditChain?.seed.projectRoot)
        nextEditReplayHandle = InlineCompletionReplayRecorder.shared.recordShown(
            event,
            projectRoot: nextEditChain?.seed.projectRoot,
            replayMode: governance.replayMode,
            emitToTrustGraph: governance.emitTrustEvents
        )
        nextEditShownAt = Date()
        nextEditShownCandidateID = candidate.id
        GhostTextTelemetry.shared.recordNextEditShown(latencyMs: 0)
    }

    private func recordNextEditDecisionIfPending(_ decision: InlineCompletionReplayRecorder.Decision) {
        guard let handle = nextEditReplayHandle else { return }
        let latencyMs: Double = nextEditShownAt.map { Date().timeIntervalSince($0) * 1_000 } ?? 0
        InlineCompletionReplayRecorder.shared.recordDecision(
            handle,
            decision: decision,
            decisionLatencyMs: latencyMs,
            emitToTrustGraph: handle.emitToTrustGraph
        )
        nextEditReplayHandle = nil
        nextEditShownAt = nil
        nextEditShownCandidateID = nil
        if let projectRoot = nextEditChain?.seed.projectRoot {
            InlineCompletionTrustGraphSyncer.shared.scheduleSync(projectRoot: projectRoot)
        }
    }

    private func nextEditPromptSlice(
        _ candidate: NextEditPredictionCandidate,
        in content: String
    ) -> (prefix: String, suffix: String) {
        let text = content as NSString
        let lineRange = text.lineRange(for: candidate.range)
        let line = text.substring(with: lineRange)
        let rangeStartInLine = max(0, candidate.range.location - lineRange.location)
        let rangeEndInLine = min((line as NSString).length, rangeStartInLine + candidate.range.length)
        let lineText = line as NSString
        return (
            prefix: lineText.substring(to: rangeStartInLine),
            suffix: lineText.substring(from: rangeEndInLine)
        )
    }
}
