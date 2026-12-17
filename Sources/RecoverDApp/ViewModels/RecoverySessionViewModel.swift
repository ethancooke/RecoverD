import SwiftUI
import AppKit
@preconcurrency import AVFoundation
import RecoverDCore
import RecoverDEngine

/// How the current scan is accessing the source device.
enum ScanStrategy: String {
    case unknown
    case mountedFilesystem       // scanning via mount point (live files only)
    case mountedFilesystemWithRaw // mounted filesystem + authorized raw reads (live + deleted + carved)
    case authorizedRaw           // raw device read via admin auth dialog (no mount)
    case imageFile               // .dmg/.img file (no privilege needed)

    var displayName: String {
        switch self {
        case .unknown: "—"
        case .mountedFilesystem: "Filesystem scan (mounted volume)"
        case .mountedFilesystemWithRaw: "Full scan (filesystem + raw device)"
        case .authorizedRaw: "Raw device scan (admin authorized)"
        case .imageFile: "Image file scan"
        }
    }
}

/// Main, UI-driving model. `@Observable` (macOS 14+) for SwiftUI, `@MainActor` so all mutations
/// happen on the main thread. Holds the `ScanEngine` actor and bridges its async updates into
/// observable properties.
///
/// SECURITY: thumbnails and previews live in `thumbnails` (RAM only). `clear()`/quit wipes them.
/// No recovered *content* is stored here — only rendered `NSImage` thumbnails and metadata.
@MainActor
@Observable
final class RecoverySessionViewModel {

    // MARK: Observable UI state

    var devices: [DeviceInfo] = []
    var selectedID: DeviceID?
    private(set) var imageURL: URL?
    var sourceName = ""
    var preparation: String?
    var scanMode: ScanMode = .quick
    /// Deep-scan carve options chosen before starting (Try harder / include RAW).
    var tryHarderCarve: Bool = false
    var includeRAWCarve: Bool = false
    var progress = ScanProgress() {
        didSet {
            if phase != progress.phase { phase = progress.phase }
        }
    }
    private(set) var phase: ScanPhase = .idle
    var result: ScanResult?
    var lastError: String?
    var previewFile: RecoverableFile?
    var repairFile: RecoverableFile?
    var isRepairing = false
    var repairProgress: MP4RepairProgress?
    var repairReport: MP4RepairReport?
    var repairError: String?
    private(set) var repairedBytes: SecureData?
    var repairedSuggestedName: String = ""
    var showInternalDevices: Bool = false
    var scanStrategy: ScanStrategy = .unknown

    // MARK: Engine + transient state

    let engine = ScanEngine()
    private var reader: (any RawBlockReader)?
    private var rawReader: RawFDReader?
    private var sessionCache: CachingBlockReader?
    private var progressTask: Task<Void, Never>?
    private var preparationTask: Task<Void, Never>?

    var isScanning: Bool {
        switch phase {
        case .discovering, .imaging, .parsing, .carving, .finalizing: true
        default: false
        }
    }

    /// The live session, so the app delegate can wipe RAM on quit. There's only ever one (held by
    /// `ContentView`), so a weak static is enough.
    static weak var shared: RecoverySessionViewModel?

    init() {
        Self.shared = self
        thumbnails.totalCostLimit = 32 * 1024 * 1024
    }

    var selectedDevice: DeviceInfo? {
        devices.first { $0.id == selectedID && $0.isLikelyExternalRecoveryTarget }
    }

    var imageID: DeviceID? {
        imageURL.map { DeviceID("image:\($0.path)") }
    }

    func chooseImage(_ url: URL) {
        imageURL = url
        selectedID = imageID
        lastError = nil
    }

    private var selectedImage: URL? {
        selectedID == imageID ? imageURL : nil
    }

    var canStart: Bool {
        progress.phase == .idle && (selectedDevice != nil || selectedImage != nil)
    }

    func refreshDevices() async {
        let includeInternal = showInternalDevices
        let discovered = includeInternal
            ? await DeviceDiscovery.discoverAllDevices()
            : await DeviceDiscovery.discoverExternalDevices()
        guard !Task.isCancelled, includeInternal == showInternalDevices, progress.phase == .idle,
              devices != discovered else { return }
        devices = discovered
        if selectedImage == nil && selectedDevice == nil {
            selectedID = devices.first(where: \.isLikelyExternalRecoveryTarget)?.id
        }
    }

    /// Returns the best BSD name + size to image. Prefers a partition with a known file system
    /// (so the parser sees the FS boot sector, not the partition table). Falls back to the whole disk.
    private func bestPartitionToScan(_ device: DeviceInfo) -> (String, Int64) {
        // Find the first partition with a recognizable file system
        let fsKeywords = ["fat", "exfat", "hfs", "apfs", "ms-dos", "ntfs"]
        if let part = device.partitions.first(where: { p in
            p.detectedFileSystems.contains { fs in
                fsKeywords.contains { fs.lowercased().contains($0) }
            }
        }) {
            return (part.bsdName, part.size)
        }
        // Fall back to the first partition that isn't a system type
        if let part = device.partitions.first(where: { !$0.detectedFileSystems.isEmpty }) {
            return (part.bsdName, part.size)
        }
        // No partitions — scan the whole disk
        return (device.bsdName, device.totalSize)
    }

    func startScan() {
        guard canStart else { return }
        let device = selectedDevice
        let image = selectedImage
        lastError = nil
        sourceName = image?.lastPathComponent ?? device?.displayName ?? ""
        progress = ScanProgress(phase: .discovering)
        preparation = "Opening source…"
        preparationTask = Task {
            defer {
                if !Task.isCancelled {
                    preparation = nil
                    preparationTask = nil
                }
            }
            do {
                if let image {
                    let reader = try await URLBlockReader(url: image)
                    let source = DeviceInfo(
                        id: DeviceID("image:\(image.lastPathComponent)"), displayName: image.lastPathComponent,
                        bsdName: "(image)", devicePath: image.path, rawPath: image.path,
                        totalSize: await reader.totalSize, blockSize: await reader.blockSize,
                        isRemovable: true, isExternal: true, connection: .imageFile
                    )
                    try Task.checkCancellation()
                    scanStrategy = .imageFile
                    try await beginScan(device: source, reader: reader)
                } else if let device {
                    try await prepareDevice(device)
                }
            } catch {
                guard !Task.isCancelled else { return }
                lastError = "Couldn’t open \(sourceName). \((error as? RecoverDError)?.localizedDescription ?? error.localizedDescription)"
                progress = ScanProgress()
            }
        }
    }

    private func prepareDevice(_ device: DeviceInfo) async throws {
        let mounted = device.partitions.first { $0.mountPoint != nil }
        var liveFiles: [RecoverableFile] = []
        if let mountPoint = mounted?.mountPoint {
            preparation = "Reading files on the mounted volume…"
            liveFiles = await MountedVolumeScanner(mountPoint: mountPoint, deviceID: device.id).scan()
        }
        try Task.checkCancellation()
        preparation = "Waiting for read access…"
        let (bsd, size) = mounted.map { ($0.bsdName, $0.size) } ?? bestPartitionToScan(device)
        let fd: Int32
        do {
            fd = try await PrivilegedRawDevice.openReadOnly(rawPath: "/dev/r\(bsd)")
        } catch {
            try Task.checkCancellation()
            guard mounted != nil else { throw error }
            scanStrategy = .mountedFilesystem
            lastError = "RecoverD couldn’t read the raw volume. Only existing files are shown. Approve administrator access on a new scan to look for deleted files."
            result = ScanResult(deviceID: device.id, mode: scanMode, finishedAt: Date(), files: liveFiles)
            progress = ScanProgress(filesFound: liveFiles.count, phase: .failed)
            return
        }
        let raw = RawFDReader(fd: fd, totalSize: size, blockSize: device.blockSize)
        let cache = await CachingBlockReader(raw)
        if Task.isCancelled {
            await raw.close()
            return
        }
        rawReader = raw
        sessionCache = cache
        scanStrategy = mounted == nil ? .authorizedRaw : .mountedFilesystemWithRaw
        var source = device
        source.totalSize = size
        try await beginScan(device: source, reader: cache, liveFiles: liveFiles)
    }

    private func beginScan(device: DeviceInfo, reader: any RawBlockReader,
                           liveFiles: [RecoverableFile] = []) async throws {
        try Task.checkCancellation()
        self.reader = reader
        await engine.startScan(device: device, mode: scanMode, reader: reader,
                               options: CarveOptions(tryHarder: tryHarderCarve, includeRAW: includeRAWCarve))
        try Task.checkCancellation()
        let engine = self.engine
        progressTask = Task { [weak self] in
            let stream = await engine.subscribeProgress()
            var lastCount = 0
            var lastRefresh = ContinuousClock.now
            var lastSnapshot = lastRefresh
            for await update in stream {
                guard let self, !Task.isCancelled else { return }
                let finished = [.complete, .cancelled, .failed].contains(update.phase)
                if !finished && self.progress.phase == update.phase && self.progress.isPaused == update.isPaused
                    && lastRefresh.duration(to: .now) < .milliseconds(150) { continue }
                lastRefresh = .now
                let refreshResults = update.filesFound != lastCount &&
                    (lastCount == 0 || update.isPaused || lastSnapshot.duration(to: .now) >= .milliseconds(400))
                if finished || refreshResults {
                    lastSnapshot = .now
                    let snapshot = await Self.snapshot(engine, appending: finished ? liveFiles : [])
                    guard !Task.isCancelled else { return }
                    if finished { self.lastError = snapshot.errors.first?.message }
                    lastCount = snapshot.count
                    self.result = snapshot
                }
                self.progress = update
                if finished { return }
            }
        }
    }

    private nonisolated static func snapshot(_ engine: ScanEngine, appending liveFiles: [RecoverableFile]) async -> ScanResult {
        var result = await engine.snapshot()
        if !liveFiles.isEmpty { result.files.append(contentsOf: liveFiles) }
        return result
    }

    func pause() async { await engine.pause() }
    func resume() async { await engine.resume() }
    func cancel() async {
        if let preparationTask {
            preparationTask.cancel()
            self.preparationTask = nil
            preparation = nil
            progress = ScanProgress(phase: .cancelled)
        }
        await engine.cancel()
    }

    func clear() async {
        preparationTask?.cancel()
        preparationTask = nil
        preparation = nil
        progressTask?.cancel()
        progressTask = nil
        previewFile = nil
        discardRepair()
        result = nil
        lastError = nil
        sourceName = ""
        scanStrategy = .unknown
        thumbnailGeneration += 1
        thumbnails.removeAllObjects()
        thumbnailFailed.removeAll()
        await engine.clear()
        await sessionCache?.purge()
        await rawReader?.close()
        sessionCache = nil
        rawReader = nil
        reader = nil
        progress = ScanProgress()
    }

    private let thumbnails = NSCache<NSString, NSImage>()
    private var thumbnailGeneration = 0
    private var thumbnailFailed: Set<FileID> = []

    func thumbnail(for file: RecoverableFile) async -> NSImage? {
        let generation = thumbnailGeneration
        let key = file.id.rawValue as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        guard !thumbnailFailed.contains(file.id), file.fileType == .image || file.fileType == .video else { return nil }
        do {
            try await Task.sleep(for: .milliseconds(100))
            let reader = try await contentReader(for: file)
            try Task.checkCancellation()
            let cgImage: CGImage
            if file.fileType == .image {
                cgImage = try await reader.decodeImage(maxBytes: 16 * 1024 * 1024, pixels: 128)
            } else {
                let ext = (file.displayName as NSString).pathExtension
                let loader = InMemoryAssetLoader(contentReader: reader, fileExtension: ext)
                defer { withExtendedLifetime(loader) {} }
                let asset = loader.makeAsset()
                let duration = try await asset.load(.duration)
                try Task.checkCancellation()
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = NSSize(width: 128, height: 128)
                generator.appliesPreferredTrackTransform = true
                let time = CMTime(seconds: min(1, CMTimeGetSeconds(duration) / 2), preferredTimescale: 600)
                cgImage = try await generator.image(at: time).image
            }
            try Task.checkCancellation()
            guard generation == thumbnailGeneration else { return nil }
            let image = NSImage(cgImage: cgImage, size: .zero)
            thumbnails.setObject(image, forKey: key, cost: cgImage.bytesPerRow * cgImage.height)
            return image
        } catch {
            if !Task.isCancelled && generation == thumbnailGeneration { thumbnailFailed.insert(file.id) }
            return nil
        }
    }

    // MARK: Preview

    func openPreview(for file: RecoverableFile) {
        previewFile = file
    }

    func closePreview() {
        previewFile = nil
    }

    // MARK: Repair

    /// Healthy same-format clips found in the scan, usable as repair references.
    nonisolated static func repairReferenceCandidates(in files: [RecoverableFile]) async -> [RecoverableFile] {
        files.filter { file in
            guard file.fileType == .video, !file.isLowConfidence else { return false }
            return file.signatureMatch == "MP4 video" || file.signatureMatch == "QuickTime video"
        }
    }

    func openRepair(for file: RecoverableFile) {
        resetRepairResult()
        repairFile = file
        let stem = (file.displayName as NSString).deletingPathExtension
        repairedSuggestedName = "\(stem)_repaired.mp4"
    }

    func discardRepair() {
        resetRepairResult()
        repairFile = nil
        isRepairing = false
    }

    func resetRepairResult() {
        repairedBytes?.wipe()
        repairedBytes = nil
        repairReport = nil
        repairError = nil
        repairProgress = nil
    }

    /// Runs the index rebuild against a reference. The reference is either another healthy
    /// clip from the same scan (same raw reader, its own byte range) or any MP4 on disk.
    /// SECURITY: the repaired clip is assembled in RAM (`SecureData`) and only leaves through
    /// `ExportManager` when the user saves it.
    func startRepair(of file: RecoverableFile,
                     referenceCandidate: RecoverableFile?,
                     referenceURL: URL?) async {
        guard let reader else {
            repairError = "The source device is no longer available."
            return
        }
        guard referenceCandidate != nil || referenceURL != nil else {
            repairError = "Choose a reference clip first."
            return
        }

        isRepairing = true
        repairError = nil
        repairReport = nil
        repairProgress = MP4RepairProgress(phase: .analyzing, fraction: 0)

        do {
            let referenceReader: any RawBlockReader
            let referenceSource: MP4RepairSource
            if let candidate = referenceCandidate {
                referenceReader = reader
                referenceSource = MP4RepairSource(offset: candidate.byteOffset, size: candidate.size)
            } else if let url = referenceURL {
                let fileReader = try await URLBlockReader(url: url)
                let total = await fileReader.totalSize
                guard total > 0 else {
                    repairError = "The reference clip could not be read."
                    isRepairing = false
                    return
                }
                referenceReader = fileReader
                referenceSource = MP4RepairSource(offset: 0, size: total)
            } else {
                repairError = "Choose a reference clip first."
                isRepairing = false
                return
            }

            let (data, report) = try await MP4Repairer().repair(
                broken: MP4RepairSource(offset: file.byteOffset, size: file.size),
                brokenReader: reader,
                reference: referenceSource,
                referenceReader: referenceReader,
                progress: { [weak self] update in
                    guard !Task.isCancelled else { return }
                    Task { @MainActor in
                        if self?.isRepairing == true && self?.repairFile?.id == file.id {
                            self?.repairProgress = update
                        }
                    }
                }
            )
            guard !Task.isCancelled, repairFile?.id == file.id else {
                data.wipe()
                return
            }
            repairedBytes = data
            repairReport = report
        } catch let error as MP4RepairError {
            guard !Task.isCancelled else { return }
            repairError = error.localizedDescription
        } catch is CancellationError {
            guard !Task.isCancelled else { return }
            repairError = nil
        } catch {
            guard !Task.isCancelled else { return }
            repairError = "Repair failed: \(error.localizedDescription)"
        }
        repairProgress = nil
        isRepairing = false
    }

    /// Writes the repaired clip to a user-chosen path. This is the only path repaired content
    /// takes to disk — through `ExportManager`, on explicit user action.
    func saveRepairedCopy(to url: URL) async throws {
        guard let repairedBytes else { throw RecoverDError.deviceUnavailable }
        try await ExportManager().export(data: repairedBytes, to: url)
    }

    private func source(for file: RecoverableFile) async throws -> any RawBlockReader {
        if file.id.rawValue.hasPrefix("mounted:") {
            guard let path = file.originalPath,
                  let device = devices.first(where: { $0.id == file.sourceDeviceID }),
                  let mountPoint = device.partitions.compactMap(\.mountPoint).first else {
                throw RecoverDError.deviceUnavailable
            }
            return try await URLBlockReader(url: mountPoint.appendingPathComponent(path))
        }
        guard let reader else { throw RecoverDError.deviceUnavailable }
        return reader
    }

    func contentReader(for file: RecoverableFile) async throws -> FileContentReader {
        FileContentReader(file: file, source: try await source(for: file))
    }

    func export(_ file: RecoverableFile, to directory: URL) async throws {
        let source = try await source(for: file)
        _ = try await ExportManager().export(files: [file], from: source, to: directory)
    }

    // MARK: Quit / wipe

    /// Deterministic best-effort wipe for app termination. Called synchronously from
    /// `applicationWillTerminate` (main thread), where we can't `await`.
    ///
    /// Strategy:
    ///   - Drop every in-RAM reference we hold on the main actor *now* — thumbnails (rendered
    ///     previews of recovered images), the result/metadata, any preview in flight. Releasing
    ///     them lets ARC free the memory and runs `SecureData.deinit`, which zeroes its buffers.
    ///   - Tear down the engine state and close the device fd on their own actors, blocking the
    ///     main thread only briefly. Those actors aren't the main actor, so waiting here can't
    ///     deadlock them.
    ///
    /// Not bit-perfect (we can't zero `NSImage`'s backing store), but it stops reading the device,
    /// releases all recovered content, and doesn't leave a half-finished scan resident.
    func wipeAllOnQuit() {
        progressTask?.cancel(); progressTask = nil
        preparationTask?.cancel(); preparationTask = nil
        thumbnailGeneration += 1
        thumbnails.removeAllObjects()
        thumbnailFailed.removeAll()
        previewFile = nil
        repairedBytes?.wipe()
        repairedBytes = nil
        repairFile = nil
        result = nil
        lastError = nil
        progress = ScanProgress()

        let engine = self.engine
        let rawReader = self.rawReader
        let sessionCache = self.sessionCache
        self.rawReader = nil
        self.sessionCache = nil
        self.reader = nil

        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await engine.clear()
            await sessionCache?.purge()
            await rawReader?.close()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }
}
