import SwiftUI
import RecoverDCore
import RecoverDEngine

struct ExportView: View {
    let session: RecoverySessionViewModel
    let files: [RecoverableFile]
    var hiddenCount = 0

    @Environment(\.dismiss) private var dismiss
    @State private var destination: URL?
    @State private var saved = 0
    @State private var isExporting = false
    @State private var stopRequested = false
    @State private var failure: String?

    private var complete: Bool { saved == files.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if complete {
                Label(saved == 1 ? "1 file saved" : "\(saved) files saved", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.title2.bold())
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(files.count == 1 ? "Recover 1 file" : "Recover \(files.count) files")
                        .font(.title2.bold())
                    Text("Save copies on a different drive to avoid overwriting lost files.")
                        .foregroundStyle(.secondary)
                    if files.contains(where: { $0.recoveryQuality == .uncertain }) {
                        Label("Uncertain files may contain unrelated data. Check these copies before sharing.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if hiddenCount > 0 {
                        Label("\(hiddenCount) of the selected files are hidden by filters.", systemImage: "line.3.horizontal.decrease.circle")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Image(systemName: "folder.fill").foregroundStyle(.tint)
                Text(destination?.path ?? "Choose a destination folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(destination == nil ? .secondary : .primary)
                Spacer()
                if saved == 0 {
                    Button("Choose…") { chooseFolder() }.disabled(isExporting)
                }
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))

            if isExporting || (saved > 0 && !complete) {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(saved), total: Double(files.count))
                    Text("\(saved) of \(files.count) saved").monospacedDigit()
                    if isExporting && !complete {
                        Text(files[saved].displayName).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saved > 0, let destination {
                    Button("Show in Finder") { NSWorkspace.shared.open(destination) }
                }
                Spacer()
                if isExporting {
                    Button(stopRequested ? "Stopping…" : "Stop After This File") { stopRequested = true }
                        .disabled(stopRequested || saved + 1 >= files.count)
                } else {
                    Button(saved == 0 ? "Cancel" : "Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    if !complete {
                        Button(saved > 0 ? "Resume" : "Recover to Disk") {
                            guard let destination else { return }
                            isExporting = true
                            stopRequested = false
                            Task { await recover(to: destination) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(destination == nil)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(isExporting)
    }

    private func recover(to destination: URL) async {
        failure = nil
        defer { isExporting = false }
        while !complete && !stopRequested {
            let file = files[saved]
            do {
                try await session.export(file, to: destination)
                saved += 1
            } catch {
                let message = (error as? RecoverDError)?.localizedDescription ?? error.localizedDescription
                failure = "Couldn’t save \(file.displayName). \(message)"
                return
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.title = "Choose a recovery destination"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destination = url
        failure = nil
    }
}
