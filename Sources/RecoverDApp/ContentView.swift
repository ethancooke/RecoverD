import SwiftUI

struct ContentView: View {
    @State private var session = RecoverySessionViewModel()

    var body: some View {
        VStack(spacing: 0) {
            if let error = session.lastError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { session.lastError = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .padding(12)
                .background(.orange.opacity(0.1))
                Divider()
            }
            if session.phase == .idle {
                DevicePickerView(session: session)
            } else {
                ResultBrowserView(session: session)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear { Task { await session.clear() } }
    }
}
