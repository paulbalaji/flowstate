import SwiftUI

/// A field that opens for typing. Ask only once it has a window, and give any
/// keys that arrived before then to the real editor, in order.
struct OpeningField: NSViewRepresentable {
    @Binding var text: String
    @Binding var editing: Bool
    var placeholder = ""
    var path = false
    var requested = true
    var ready: ((NSTextView) -> Void)?
    var submit: (() -> Void)?
    var cancel: (() -> Void)?
    var endEditing: ((String) -> Void)?

    func makeNSView(context: Context) -> Field {
        let field = Field(string: text)
        field.delegate = field
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = path ? .fileName(Style.body) : .systemFont(ofSize: Style.body)
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let ask = requested && field.owner?.requested != true
        field.owner = self
        field.isEnabled = context.environment.isEnabled
        field.placeholderString = placeholder
        field.textColor = NSColor(path && !editing ? Color.clear : Color.ink)
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != text { field.stringValue = text }
        if ask { field.takeKeys() }
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        var owner: OpeningField?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if owner?.requested == true { takeKeys() }
        }

        func takeKeys() {
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, isEnabled, owner?.requested == true else { return }
                if currentEditor() == nil {
                    guard !(window.firstResponder is NSTextView), window.makeFirstResponder(self) else { return }
                }
                guard let editor = currentEditor() as? NSTextView, editor === window.firstResponder else { return }
                owner?.ready?(editor)
            }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            owner?.editing = true
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            owner?.text = stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            owner?.editing = false
            owner?.endEditing?(stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            if command == #selector(NSResponder.cancelOperation(_:)), let cancel = owner?.cancel { cancel(); return true }
            if command == #selector(NSResponder.insertNewline(_:)), let submit = owner?.submit { submit(); return true }
            return false
        }
    }
}
