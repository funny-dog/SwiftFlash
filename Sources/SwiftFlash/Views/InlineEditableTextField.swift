import AppKit
import SwiftUI

struct InlineEditableTextField: NSViewRepresentable {
    let sessionID: UUID
    @Binding var text: String
    var placeholder: String = ""
    var font: NSFont
    var textColor: NSColor = ZedTheme.primaryText
    var selectStemOnly: Bool = false
    var selectAllOnFocus: Bool = false
    var onTextChanged: ((String) -> Void)? = nil
    var onSubmit: () -> Bool
    var onCancel: () -> Void
    var onBlur: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingHead
        field.isEditable = true
        field.isSelectable = true
        field.font = font
        field.textColor = textColor
        field.placeholderString = placeholder
        field.stringValue = text
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.textField = field
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.font != font {
            nsView.font = font
        }
        if nsView.textColor != textColor {
            nsView.textColor = textColor
        }
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.stringValue != text {
            let isEditing = nsView.window?.firstResponder === nsView.currentEditor()
            if !isEditing {
                nsView.stringValue = text
            }
        }
        context.coordinator.focusIfNeeded(sessionID: sessionID, field: nsView)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineEditableTextField
        weak var textField: NSTextField?
        private var lastFocusedSessionID: UUID?
        private var didFinish = false

        init(parent: InlineEditableTextField) {
            self.parent = parent
        }

        func focusIfNeeded(sessionID: UUID, field: NSTextField) {
            guard lastFocusedSessionID != sessionID else { return }
            lastFocusedSessionID = sessionID
            didFinish = false
            attemptFocus(sessionID: sessionID, field: field, remainingRetries: 1)
        }

        private func attemptFocus(sessionID: UUID, field: NSTextField, remainingRetries: Int) {
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, self.lastFocusedSessionID == sessionID, !self.didFinish else { return }
                guard let window = field.window else {
                    if remainingRetries > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak field] in
                            guard let self, let field else { return }
                            self.attemptFocus(sessionID: sessionID, field: field, remainingRetries: remainingRetries - 1)
                        }
                    }
                    return
                }
                let focused = window.makeFirstResponder(field)
                if focused || window.firstResponder === field.currentEditor() {
                    self.applyInitialSelection(in: field)
                } else if remainingRetries > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak field] in
                        guard let self, let field else { return }
                        self.attemptFocus(sessionID: sessionID, field: field, remainingRetries: remainingRetries - 1)
                    }
                }
            }
        }

        private func applyInitialSelection(in field: NSTextField) {
            guard let editor = field.currentEditor() else { return }
            let value = field.stringValue
            if parent.selectStemOnly && !value.isEmpty {
                let stemLength = (value as NSString).deletingPathExtension.count
                if stemLength > 0 && !value.hasPrefix(".") && stemLength < value.count {
                    editor.selectedRange = NSRange(location: 0, length: stemLength)
                } else {
                    editor.selectAll(nil)
                }
            } else if parent.selectAllOnFocus && !value.isEmpty {
                editor.selectAll(nil)
            } else {
                let length = (value as NSString).length
                editor.selectedRange = NSRange(location: length, length: 0)
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
            parent.onTextChanged?(value)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if (textView as NSTextInputClient).hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let value = control.stringValue
                if parent.text != value {
                    parent.text = value
                }
                let finished = parent.onSubmit()
                if finished {
                    didFinish = true
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                didFinish = true
                parent.onCancel()
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !didFinish else { return }
            if let movement = obj.userInfo?[NSText.movementUserInfoKey] as? Int,
               movement == NSTextMovement.return.rawValue || movement == NSTextMovement.cancel.rawValue {
                return
            }
            if let field = obj.object as? NSTextField {
                let value = field.stringValue
                if parent.text != value {
                    parent.text = value
                }
            }
            didFinish = true
            let onBlur = parent.onBlur
            DispatchQueue.main.async {
                onBlur()
            }
        }
    }
}
