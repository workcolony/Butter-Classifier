import AppKit
import SwiftUI

/// Text field that selects all on focus so one click is enough to type a replacement.
/// Enter commits; Escape restores the pre-edit value and blurs without committing.
struct SingleClickTextField: View {
    @Binding var text: String
    var placeholder: String = ""
    var commitsOnBlur: Bool = true
    var onCommit: () -> Void = {}

    @FocusState private var focused: Bool
    @State private var baseline = ""
    /// When true, the next focus-loss is intentional (Enter/Escape) and must not re-run commit/cancel.
    @State private var ignoreNextBlur = false

    var body: some View {
        TextField(placeholder, text: $text)
            .focused($focused)
            .onChange(of: focused) { _, isFocused in
                if isFocused {
                    baseline = text
                    ignoreNextBlur = false
                    Self.selectAllInFocusedField()
                    return
                }
                if ignoreNextBlur {
                    ignoreNextBlur = false
                    return
                }
                if commitsOnBlur {
                    onCommit()
                    baseline = text
                } else {
                    text = baseline
                }
            }
            .onSubmit { accept() }
            .onKeyPress(.escape) {
                cancel()
                return .handled
            }
    }

    private func accept() {
        ignoreNextBlur = true
        onCommit()
        baseline = text
        focused = false
    }

    private func cancel() {
        ignoreNextBlur = true
        text = baseline
        focused = false
    }

    static func selectAllInFocusedField() {
        DispatchQueue.main.async {
            guard let window = NSApp.keyWindow else { return }
            if let textView = window.firstResponder as? NSTextView {
                textView.selectAll(nil)
                return
            }
            if let field = window.firstResponder as? NSTextField {
                field.currentEditor()?.selectAll(nil)
            }
        }
    }
}
