import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RecoverDCore
import RecoverDEngine

/// Reference-based MP4 repair. The broken clip's frames are intact but its index (`moov`)
/// was never written; a healthy clip recorded with the same device and settings supplies the
/// codec parameters and frame timing needed to rebuild the index. The repaired clip is
/// assembled in RAM and only touches disk when the user saves it (through `ExportManager`).
struct RepairView: View {
    @Bindable var session: RecoverySessionViewModel
    let file: RecoverableFile

    @State private var referenceFromScan = true
    @State private var selectedCandidate: RecoverableFile?
    @State private var referenceURL: URL?
    @State private var saveError: String?
    @State private var saving = false
    @State private var repairTask: Task<Void, Never>?
    @State private var candidates: [RecoverableFile] = []

    private var hasReference: Bool {
        if candidates.isEmpty {
            return referenceURL != nil
        }
        return referenceFromScan ? selectedCandidate != nil : referenceURL != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if let report = session.repairReport {
                reportView(report)
            } else if let error = session.repairError {
                errorView(error)
            } else if session.isRepairing {
                runningView
            } else {
                referencePicker
            }

            HStack {
                Spacer()
                if saving {
                    ProgressView().controlSize(.small)
                } else if session.repairReport != nil {
                    Button("Save Repaired Copy…") { save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.repairedBytes == nil)
                        .help("Write the repaired clip to a location you choose — the only step that puts this content on disk")
                }
                if session.repairReport != nil || session.repairError != nil {
                    Button("Try Another Reference") {
                        saveError = nil
                        session.resetRepairResult()
                    }
                    .disabled(saving)
                }
                Button(session.isRepairing ? "Cancel Repair" : "Done") {
                    repairTask?.cancel()
                    session.discardRepair()
                }
                .disabled(saving)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled(saving)
        .onDisappear { repairTask?.cancel() }
        .task(id: session.result?.count) {
            let matches = await RecoverySessionViewModel.repairReferenceCandidates(in: session.result?.files ?? [])
            if !Task.isCancelled { candidates = matches }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Repair \(file.displayName)")
                .font(.headline)
                .lineLimit(1)
            Text("The video index is missing or incomplete. Choose a playable H.264 clip from the same camera with the same resolution and frame rate.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var referencePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Reference clip")
                .font(.subheadline.weight(.semibold))

            if candidates.isEmpty {
                Text("No matching clip found in this scan. Choose a reference from another drive.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                chooseFromDiskButton
            } else {
                Picker("Reference source", selection: $referenceFromScan) {
                    Text("From this scan").tag(true)
                    Text("From disk…").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)

                if referenceFromScan {
                    candidateList
                } else {
                    chooseFromDiskButton
                }
            }

            Button("Rebuild Index") {
                repairTask = Task {
                    guard !Task.isCancelled else { return }
                    await session.startRepair(
                        of: file,
                        referenceCandidate: referenceFromScan ? selectedCandidate : nil,
                        referenceURL: referenceFromScan ? nil : referenceURL
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!hasReference)
            .help("Scan the broken clip's media data, rebuild its index, and prepare a copy in memory")
        }
    }

    private var candidateList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(candidates) { candidate in
                    Button {
                        selectedCandidate = candidate
                    } label: {
                        HStack {
                            Image(systemName: selectedCandidate?.id == candidate.id
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selectedCandidate?.id == candidate.id
                                                 ? Color.accentColor : Color.secondary)
                            Text(candidate.displayName)
                                .lineLimit(1)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: candidate.size, countStyle: .file))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: min(140, CGFloat(candidates.count) * 24))
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }

    private var chooseFromDiskButton: some View {
        HStack {
            Button("Choose Reference Clip…") { chooseFromDisk() }
            if let url = referenceURL,
               candidates.isEmpty || !referenceFromScan {
                Text(url.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var runningView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: session.repairProgress?.fraction ?? 0)
                .progressViewStyle(.linear)
            Text(session.repairProgress?.phase.rawValue ?? MP4RepairPhase.analyzing.rawValue)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private func reportView(_ report: MP4RepairReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("Index rebuilt — \(report.videoFrames) video frames (\(report.videoKeyframes) keyframes), \(durationText(report.videoDurationSeconds))")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            .font(.subheadline)

            if report.audioRecovered {
                Label {
                    Text("Audio recovered — \(report.audioFrames) frames, \(durationText(report.audioDurationSeconds))")
                } icon: {
                    Image(systemName: "waveform")
                        .foregroundStyle(.green)
                }
                .font(.caption)
            } else {
                Label {
                    Text("No audio track recovered — the repaired clip is video-only")
                } icon: {
                    Image(systemName: "speaker.slash")
                        .foregroundStyle(.orange)
                }
                .font(.caption)
            }

            if !report.codecParametersVerified {
                Label("Codec parameters could not be compared. Playback is unverified.", systemImage: "info.circle")
                    .font(.caption)
            } else {
                Label {
                    Text(report.codecParametersMatch
                         ? "Codec parameters match the reference"
                         : "Reference codec parameters differ (SPS mismatch) — output may show artifacts")
                } icon: {
                    Image(systemName: report.codecParametersMatch ? "checkmark.seal" : "exclamationmark.triangle")
                        .foregroundStyle(report.codecParametersMatch ? Color.green : Color.orange)
                }
                .font(.caption)
            }

            Label {
                Text("Recovered \(ByteCountFormatter.string(fromByteCount: report.mediaBytesRecovered, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: report.mediaBytesScanned, countStyle: .file)) media data")
            } icon: {
                Image(systemName: "externaldrive")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            ForEach(report.notes, id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(.green.opacity(0.06)))
    }

    private func errorView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(message)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.subheadline)
            Text("A usable reference must be a complete, playable recording made with the same camera and the same resolution and frame rate. Short clips are fine — length doesn't matter.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(.orange.opacity(0.08)))
    }

    private func chooseFromDisk() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "mp4") ?? .movie,
            UTType(filenameExtension: "mov") ?? .movie,
            UTType(filenameExtension: "m4v") ?? .movie
        ]
        panel.message = "Choose a healthy recording made with the same camera and settings as the broken clip"
        if panel.runModal() == .OK {
            referenceURL = panel.url
            referenceFromScan = false
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = session.repairedSuggestedName
        panel.allowedContentTypes = [UTType(filenameExtension: "mp4") ?? .movie]
        if panel.runModal() == .OK, let url = panel.url {
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await session.saveRepairedCopy(to: url)
                    session.discardRepair()
                } catch {
                    saveError = "Couldn’t save the repaired clip. \(error.localizedDescription)"
                }
            }
        }
    }

    private func durationText(_ seconds: Double) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return m > 0 ? "\(m)m \(s)s" : String(format: "%.1fs", seconds)
    }
}
