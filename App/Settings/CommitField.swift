import SwiftUI

/// A text field that commits on Return and when it loses focus. `onCommit` must be idempotent.
struct CommitField: View {
    let title: String
    @Binding var text: String
    var secure = false
    var prompt: String?
    let onCommit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if secure {
                SecureField(title, text: $text, prompt: prompt.map { Text($0) })
            } else {
                TextField(title, text: $text, prompt: prompt.map { Text($0) })
            }
        }
        .focused($focused)
        .onSubmit(onCommit)
        .onChange(of: focused) { _, isFocused in if !isFocused { onCommit() } }
    }
}
