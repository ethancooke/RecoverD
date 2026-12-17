import SwiftUI

struct FileSearchField: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Button("Find", systemImage: "magnifyingglass") { focused = true }
                .keyboardShortcut("f")
                .help("Find files (⌘F)")
            TextField("Search names and paths", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .foregroundStyle(.primary)
                .onExitCommand {
                    if text.isEmpty { focused = false } else { text = "" }
                }
            if !text.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    text = ""
                    focused = true
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(focused ? Color.accentColor : .clear, lineWidth: 2)
        }
    }
}
