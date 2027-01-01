// CanvasNSView+TextEditing.swift
// burin
//
// Inline NSTextField for editing shape labels and placing text elements.
//

import AppKit
import CanvasCore

extension CanvasNSView: NSTextFieldDelegate {

    /// Place an inline text field at the given canvas position to create a new text element.
    func placeTextField(at canvasPt: CGPoint, vm: CanvasViewModel) {
        removeActiveTextField()

        let viewPt = canvasToView(canvasPt)
        let field = NSTextField(frame: CGRect(x: viewPt.x, y: viewPt.y, width: 200, height: 28))
        field.font = .systemFont(ofSize: 14)
        field.textColor = vm.activeColor.nsColor
        field.backgroundColor = .clear
        field.isBezeled = false
        field.focusRingType = .none
        field.placeholderString = String(localized: "Type here...")
        field.delegate = self

        addSubview(field)
        window?.makeFirstResponder(field)
        activeTextField = field
    }

    private func editTagFor(elementId: String) -> Int {
        abs(elementId.hashValue) // unique enough for lookup
    }

    func removeActiveTextField() {
        activeTextField?.removeFromSuperview()
        activeTextField = nil
    }

    // MARK: - NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            commitTextField()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            removeActiveTextField()
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitTextField()
    }

    private func commitTextField() {
        guard let field = activeTextField, let vm = viewModelRef else {
            removeActiveTextField()
            return
        }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        // If tag == 0, this is a new text element; otherwise it's an existing element edit
        if field.tag == 0 {
            // New text element — place at field's canvas position
            let canvasPt = viewToCanvas(CGPoint(x: field.frame.minX, y: field.frame.minY))
            if !text.isEmpty {
                Task { @MainActor in vm.addText(at: canvasPt, text: text) }
            }
        } else {
            // Update existing element label
            if let el = vm.document.visibleElements.first(where: { editTagFor(elementId: $0.id.stringKey) == field.tag }) {
                let ts = vm.nextTimestamp()
                let op = CanvasOp(
                    canvasId: vm.canvasId, kind: .setProperty,
                    elementId: el.id.stringKey, timestamp: ts,
                    site: vm.document.siteId,
                    propertyName: "label", propertyValue: .string(text),
                    previousValue: .string(el.label.value)
                )
                Task { @MainActor in vm.apply(op) }
            }
        }

        removeActiveTextField()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }
}
