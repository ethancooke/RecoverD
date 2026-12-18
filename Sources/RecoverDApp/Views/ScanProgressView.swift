import SwiftUI
import RecoverDCore

struct ScanProgressView: View {
    let session: RecoverySessionViewModel
    @AppStorage("useTachometerGauge") private var useTachometer = false
    @State private var confirmClear = false

    private var progress: ScanProgress { session.progress }

    private var title: String {
        if let preparation = session.preparation { return preparation }
        switch progress.phase {
        case .discovering, .imaging, .idle: return "Preparing scan…"
        case .parsing: return "Reading file system…"
        case .carving: return progress.isPaused ? "Scan paused" : "Searching for file signatures…"
        case .finalizing: return "Organizing results…"
        case .complete: return "Scan complete"
        case .cancelled: return "Scan stopped"
        case .failed: return (session.result?.count ?? 0) > 0 ? "Partial results" : "Scan failed"
        }
    }

    var body: some View {
        HStack(spacing: 18) {
            if useTachometer && progress.phase == .carving {
                TachometerGauge(fraction: progress.fraction, centerText: percentText, active: !progress.isPaused)
                    .scaleEffect(0.78)
                    .frame(width: 150, height: 146)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    if !session.isScanning {
                        Image(systemName: progress.phase == .complete ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(progress.phase == .complete ? Color.green : .orange)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.title2.bold())
                        HStack(spacing: 6) {
                            Text(session.sourceName).lineLimit(1).truncationMode(.middle)
                            Text(session.scanMode == .quick ? "· Quick Scan" : "· Deep Scan").fixedSize()
                            if let count = session.result?.count {
                                Text(count == 1 ? "· 1 candidate" : "· \(count) candidates").fixedSize()
                            }
                        }
                        .foregroundStyle(.secondary)
                        .help(session.scanStrategy.displayName)
                    }
                    Spacer()
                    controls
                }
                if progress.phase == .carving {
                    HStack(spacing: 10) {
                        if !useTachometer {
                            ProgressView(value: progress.fraction)
                                .accessibilityLabel("Scan progress")
                            Text(percentText).fontWeight(.semibold)
                        }
                        Text("\(DeviceInfo.formatBytes(progress.bytesScanned)) of \(DeviceInfo.formatBytes(progress.totalBytes))")
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    .monospacedDigit()
                } else if session.isScanning {
                    ProgressView().progressViewStyle(.linear).accessibilityLabel(title)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .alert("Clear these results?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Results", role: .destructive) { Task { await session.clear() } }
        } message: {
            Text("You’ll need to scan again to find these files. Copies you saved will stay on disk.")
        }
    }

    private var percentText: String { "\(Int(progress.fraction * 100))%" }

    @ViewBuilder
    private var controls: some View {
        if session.isScanning {
            if progress.phase == .carving {
                Button("Change Progress Style", systemImage: useTachometer ? "chart.bar.fill" : "speedometer") {
                    useTachometer.toggle()
                }
                .labelStyle(.iconOnly)
                .help("Switch between progress bar and gauge")
                if progress.isPaused {
                    Button("Resume", systemImage: "play.fill") { Task { await session.resume() } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Pause", systemImage: "pause.fill") { Task { await session.pause() } }
                }
            }
            Button("Stop", systemImage: "stop.fill") { Task { await session.cancel() } }
                .help("Stop scanning and keep the files already found")
        } else {
            Button("New Scan", systemImage: "arrow.counterclockwise") {
                if (session.result?.count ?? 0) > 0 {
                    confirmClear = true
                } else {
                    Task { await session.clear() }
                }
            }
        }
    }
}
