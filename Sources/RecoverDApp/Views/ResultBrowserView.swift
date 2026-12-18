import SwiftUI
import RecoverDCore
import RecoverDEngine

struct ResultBrowserView: View {
    @Bindable var session: RecoverySessionViewModel
    @State private var selection: Set<FileID> = []
    @State private var listing = FileListing()
    @State private var displayed: [RecoverableFile] = []
    @State private var displayedListing: FileListing?
    @State private var uncertainCount = 0
    @State private var updating = false
    @State private var revision = 0
    @State private var export: ExportSelection?
    @State private var preparingExport = false

    private struct ExportSelection: Identifiable {
        let id = UUID()
        let files: [RecoverableFile]
        let hiddenCount: Int
    }

    private struct Request: Equatable {
        let listing: FileListing
        let revision: Int
    }

    private var files: [RecoverableFile] { session.result?.files ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            ScanProgressView(session: session)
            Divider()
            if files.isEmpty {
                emptyScan
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                filterBar
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(displayed) { file in
                            ResultRow(file: file, session: session, selected: binding(for: file.id))
                                .overlay(alignment: .bottom) { Divider().opacity(0.55) }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .background(.background)
                .id(displayedListing)
                .overlay {
                    if displayed.isEmpty {
                        if updating {
                            ProgressView()
                        } else if listing.quality == .recommended && uncertainCount > 0 {
                            ContentUnavailableView {
                                Label("Only uncertain matches found", systemImage: "questionmark.folder")
                            } description: {
                                Text("These may be embedded files or have unreliable boundaries. Preview them before recovering.")
                            } actions: {
                                Button("Show Uncertain Matches") { listing.quality = .uncertain }
                            }
                        } else {
                            ContentUnavailableView {
                                Label("No matching files", systemImage: "magnifyingglass")
                            } description: {
                                Text("Try a different name or include more file types.")
                            } actions: {
                                Button("Reset Filters") { resetFilters() }
                            }
                        }
                    }
                }
            }
            Divider()
            bottomBar
        }
        .onChange(of: session.result?.count) { _, _ in
            if !updating { revision += 1 }
        }
        .onChange(of: session.isScanning) { _, _ in revision += 1 }
        .task(id: Request(listing: listing, revision: revision)) {
            await updateListing()
        }
        .sheet(item: $export) { selection in
            ExportView(session: session, files: selection.files, hiddenCount: selection.hiddenCount)
        }
        .sheet(item: $session.previewFile) { file in
            FilePreview(session: session, file: file)
        }
        .sheet(item: $session.repairFile, onDismiss: { session.discardRepair() }) { file in
            RepairView(session: session, file: file)
        }
    }

    private func updateListing() async {
        updating = true
        defer { if !Task.isCancelled { updating = false } }
        let request = listing
        do {
            if !request.search.isEmpty && request.search != displayedListing?.search {
                try await Task.sleep(for: .milliseconds(150))
            }
            var count: Int
            repeat {
                let snapshot = files
                count = snapshot.count
                let filtered = try await request.filtered(in: snapshot)
                try Task.checkCancellation()
                if request != displayedListing {
                    displayedListing = request
                }
                uncertainCount = filtered.uncertain
                displayed = filtered.matches
            } while count != files.count
        } catch is CancellationError {
            return
        } catch {
            session.lastError = error.localizedDescription
        }
    }

    private func resetFilters() {
        listing.search = ""
        listing.types = []
        listing.hideLive = false
        listing.quality = .recommended
    }

    private func binding(for id: FileID) -> Binding<Bool> {
        Binding(get: { selection.contains(id) }, set: { checked in
            if checked { selection.insert(id) } else { selection.remove(id) }
        })
    }

    @ViewBuilder
    private var emptyScan: some View {
        if session.isScanning {
            ContentUnavailableView("Looking for files", systemImage: "doc.text.magnifyingglass",
                                   description: Text("You can preview and recover files as they appear."))
        } else {
            ContentUnavailableView {
                Label("No files found", systemImage: "tray")
            } description: {
                if session.phase == .complete && session.scanMode == .quick {
                    Text("Try Deep Scan to search for file signatures even when the file system is damaged.")
                } else {
                    Text("Choose New Scan to check another source or change scan settings.")
                }
            } actions: {
                if session.phase == .complete && session.scanMode == .quick {
                    Button("Set Up Deep Scan") {
                        session.scanMode = .deep
                        Task { await session.clear() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var filterBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                FileSearchField(text: $listing.search)
                Picker("Quality", selection: $listing.quality) {
                    ForEach(RecoveryQualityFilter.allCases, id: \.self) { quality in
                        Text(quality == .uncertain ? "Uncertain (\(uncertainCount))" : quality.rawValue).tag(quality)
                    }
                }
                .fixedSize()
                .help("High confidence and partial results are shown by default. Choose All matches to include uncertain files.")
                Picker("Sort", selection: $listing.sort) {
                    ForEach(FileSortKey.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Button("Reset Filters") { resetFilters() }
                    .buttonStyle(.link)
                    .disabled(!listing.isFiltered)
            }
            FileTypeFilterBar(enabled: $listing.types, hideLive: $listing.hideLive)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private nonisolated static func prepareExport(_ selection: Set<FileID>, files: [RecoverableFile],
                                                  displayed: [RecoverableFile]) async -> ExportSelection {
        let selected = files.filter { selection.contains($0.id) }
        let visibleCount = displayed.count { selection.contains($0.id) }
        return ExportSelection(files: selected, hiddenCount: max(0, selected.count - visibleCount))
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            if !files.isEmpty {
                if updating && displayedListing != listing {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayed.count == 1 ? "1 match" : "\(displayed.count) matches").monospacedDigit()
                    if listing.quality == .recommended && uncertainCount > 0 {
                        Button("Show \(uncertainCount) uncertain") { listing.quality = .all }
                            .font(.caption)
                            .buttonStyle(.link)
                            .help("Include uncertain matches without rescanning")
                    }
                }
                Button("Select All Matches") { selection.formUnion(displayed.lazy.map(\.id)) }
                    .disabled(displayed.isEmpty || listing != displayedListing)
                if !selection.isEmpty {
                    Button("Clear Selection") { selection.removeAll() }
                        .buttonStyle(.link)
                }
            }
            Spacer()
            if selection.isEmpty {
                Label("In memory only", systemImage: "lock.shield")
                    .foregroundStyle(.secondary)
            } else {
                Text("\(selection.count) selected").monospacedDigit()
            }
            if !files.isEmpty {
                Button("Recover Selected…") {
                    preparingExport = true
                    Task {
                        export = await Self.prepareExport(selection, files: files, displayed: displayed)
                        preparingExport = false
                    }
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty || preparingExport || listing != displayedListing)
                .help("Recover all selected files, including those hidden by filters")
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 13)
        .background(.bar)
    }
}

private struct FilePreview: View {
    let session: RecoverySessionViewModel
    let file: RecoverableFile
    @State private var reader: FileContentReader?
    @State private var failed = false

    var body: some View {
        Group {
            if let reader {
                PreviewView(file: file, contentReader: reader)
            } else if failed {
                VStack {
                    Text("The source is no longer available.")
                    Button("Close") { session.closePreview() }.keyboardShortcut(.cancelAction)
                }
            } else {
                ProgressView("Opening file…")
                    .task {
                        do { reader = try await session.contentReader(for: file) }
                        catch { failed = true }
                    }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
    }
}

private struct ResultRow: View {
    let file: RecoverableFile
    let session: RecoverySessionViewModel
    @Binding var selected: Bool
    @State private var thumbnail: CGImage?

    var body: some View {
        HStack(spacing: 14) {
            Toggle("Select \(file.displayName)", isOn: $selected)
                .labelsHidden()
                .toggleStyle(.checkbox)
            HStack(spacing: 12) {
                thumbnailView
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.displayName).fontWeight(.medium)
                        .lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 8) {
                        Text(file.signatureMatch ?? file.fileType.displayName)
                        QualityLabel(quality: file.recoveryQuality)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                statusBadge.frame(width: 104, alignment: .leading)
                Text(file.size.formatted(.byteCount(style: .file)))
                    .monospacedDigit()
                    .frame(width: 94, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { session.openPreview(for: file) }
            .onTapGesture { selected.toggle() }
            .help(file.originalPath ?? file.displayName)
            .accessibilityAction(named: "Preview") { session.openPreview(for: file) }

            Group {
                if file.isRepairable {
                    Button("Repair Video", systemImage: "wrench.and.screwdriver") { session.openRepair(for: file) }
                        .help("Rebuild the video index using a healthy reference clip")
                } else {
                    Color.clear
                }
            }
            .frame(width: 24, height: 24)
            Button("Preview \(file.displayName)", systemImage: "eye") { session.openPreview(for: file) }
                .help("Preview file")
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(.vertical, 7)
        .padding(.horizontal, 6)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private var thumbnailView: some View {
        ZStack {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 7).fill(.quaternary)
                Image(systemName: file.fileType.sfSymbolName).foregroundStyle(.secondary).font(.title3)
            }
        }
        .frame(width: 56, height: 42)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .bottomTrailing) {
            if file.fileType == .video, thumbnail != nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.6), in: Circle())
                    .padding(3)
            }
        }
        .accessibilityHidden(true)
        .task(id: file.id) {
            guard file.fileType == .image || file.fileType == .video else { return }
            thumbnail = session.cachedThumbnail(for: file)
            guard thumbnail == nil else { return }
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            let loaded = await session.thumbnail(for: file)
            guard !Task.isCancelled else { return }
            thumbnail = loaded
        }
        .onDisappear { thumbnail = nil }
    }

    private var statusBadge: some View {
        Group {
            switch file.allocationStatus {
            case .live: Label("Existing", systemImage: "doc").foregroundStyle(.secondary)
            case .deleted: Label("Deleted", systemImage: "trash").foregroundStyle(.orange)
            case .orphaned: Label("By signature", systemImage: "wand.and.stars").foregroundStyle(.tint)
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.callout)
    }
}

struct QualityLabel: View {
    let quality: RecoveryQuality

    var body: some View {
        Group {
            switch quality {
            case .high:
                Label(quality.rawValue, systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
                    .help("File structure or filesystem metadata provides a reliable size and location. Contents may still be damaged.")
            case .partial:
                Label(quality.rawValue, systemImage: "circle.lefthalf.filled")
                    .foregroundStyle(.orange)
                    .help("Some data or file information survived. The whole file may not be recoverable.")
            case .uncertain:
                Label(quality.rawValue, systemImage: "questionmark.diamond")
                    .foregroundStyle(.secondary)
                    .help("This may be part of another file or include unrelated data. Check the preview before recovering.")
            }
        }
        .labelStyle(.titleAndIcon)
        .fixedSize()
    }
}
