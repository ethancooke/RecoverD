import Foundation
import RecoverDCore

/// Owns the mutable recovery session state: the live `RecoverableFile` list, scan progress, and
/// the transient source reader. All recovered *metadata* lives here in RAM; recovered *content*
/// is fetched on demand via `readContent(for:)` into `SecureData` that the caller wipes.
///
/// This is an `actor` to keep mutable state off the main thread and to satisfy Swift 6 strict
/// concurrency. The UI never touches this state directly — it reads `ScanResult` snapshots and
/// an `AsyncStream<ScanProgress>`.
public actor ScanEngine {

    // MARK: State

    private var device: DeviceInfo?
    private var reader: (any RawBlockReader)?
    private var mode: ScanMode = .quick
    private var carveOptions = CarveOptions()
    private var files: [RecoverableFile] = []
    private var errors: [ScanError] = []
    private var progress = ScanProgress()
    private var startedAt: Date?
    private var finishedAt: Date?
    private var bytesRead: Int64 = 0

    private var scanTask: Task<Void, Never>?
    private var paused = false

    private var subscribers: [UUID: AsyncStream<ScanProgress>.Continuation] = [:]

    public init() {}

    // MARK: Scanning

    public func startScan(device: DeviceInfo, mode: ScanMode, reader: any RawBlockReader,
                          options: CarveOptions = CarveOptions()) {
        cancel()
        self.device = device
        self.reader = reader
        self.mode = mode
        self.carveOptions = options
        self.files = []
        self.errors = []
        self.bytesRead = 0
        self.startedAt = Date()
        self.finishedAt = nil
        self.paused = false
        self.progress = ScanProgress(totalBytes: device.totalSize, phase: .discovering)
        broadcast()

        let capture = ScanCapture(engine: self)
        scanTask = Task { [weak self] in
            await self?.runScan(capture: capture)
        }
    }

    public func pause() {
        paused = true
        progress.isPaused = true
        broadcast()
    }

    public func resume() {
        paused = false
        progress.isPaused = false
        broadcast()
    }

    public func cancel() {
        scanTask?.cancel()
        scanTask = nil
        if progress.phase == .discovering || progress.phase == .parsing
            || progress.phase == .carving || progress.phase == .finalizing {
            progress.phase = .cancelled
            broadcast()
        }
    }

    /// Wipes all in-memory recovery data (metadata + any transient content) and resets state.
    /// Call on "Clear results" and on app quit.
    public func clear() {
        cancel()
        device = nil
        reader = nil
        files = []
        errors = []
        bytesRead = 0
        startedAt = nil
        finishedAt = nil
        paused = false
        progress = ScanProgress()
        broadcast()
    }

    // MARK: Read-on-demand (previews / export)

    public func readContent(for file: RecoverableFile, maxLength: Int64? = nil) async throws -> SecureData {
        guard let reader else { throw RecoverDError.deviceUnavailable }
        return try await RecoverDEngine.readContent(of: file, from: reader, maxLength: maxLength)
    }

    // MARK: Snapshots for the UI

    public func snapshot() -> ScanResult {
        ScanResult(
            deviceID: device?.id ?? DeviceID(""),
            mode: mode,
            startedAt: startedAt ?? Date(),
            finishedAt: finishedAt,
            files: files,
            bytesScanned: progress.bytesScanned,
            bytesRead: bytesRead,
            errors: errors
        )
    }

    public func currentProgress() -> ScanProgress { progress }

    public func subscribeProgress() -> AsyncStream<ScanProgress> {
        let id = UUID()
        let (stream, cont) = AsyncStream<ScanProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        cont.yield(progress)
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        subscribers[id] = cont
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func broadcast() {
        for cont in subscribers.values {
            cont.yield(progress)
        }
    }

    // MARK: Scan driver

    private func runScan(capture: ScanCapture) async {
        guard let device, let reader else { return }
        do {
            try Task.checkCancellation()

            progress.phase = .parsing
            broadcast()
            // Prefer the boot-sector probe (ground truth on the actual reader) over the OS content
            // hint; fall back to the hint for filesystems we can't magic-probe (APFS/HFS+).
            var parser = await probeFilesystemParser(for: device, reader: reader)
            try Task.checkCancellation()
            if parser == nil {
                parser = makeFilesystemParser(for: device, reader: reader)
            }
            var deletedMatches: FAT32Parser.DeletedMatches?
            if let parser {
                let parsed: [RecoverableFile]
                do {
                    if let fat = parser as? FAT32Parser {
                        (parsed, deletedMatches) = try await fat.parseForScan()
                    } else {
                        parsed = try await parser.parse()
                    }
                } catch {
                    try Task.checkCancellation()
                    guard mode == .deep else { throw error }
                    errors.append(ScanError(code: "filesystem", message: "Couldn’t read the file system. Results come from file signatures only."))
                    parsed = []
                }
                try Task.checkCancellation()
                let verified = await verifyISOIndexState(parsed, reader: reader)
                try Task.checkCancellation()
                files.append(contentsOf: verified)
                progress.filesFound = files.count
                broadcast()
            }

            if mode == .deep {
                progress.phase = .carving
                broadcast()
                try await carve(device: device, baseReader: reader)
                try Task.checkCancellation()
            }

            progress.phase = .finalizing
            if mode == .deep {
                if parser is FAT32Parser {
                    deletedMatches?.apply(to: &files)
                } else {
                    files = joinCarvedVideosWithDeletedEntries(files)
                }
                try Task.checkCancellation()
            }
            progress.bytesScanned = device.totalSize
            progress.phase = .complete
            finishedAt = Date()
            broadcast()
        } catch is CancellationError {
            guard !Task.isCancelled else { return }
            progress.phase = .cancelled
            broadcast()
        } catch {
            guard !Task.isCancelled else { return }
            errors.append(ScanError(code: "scan", message: String(describing: error)))
            progress.phase = .failed
            broadcast()
        }
        scanTask = nil
    }

    private func carve(device: DeviceInfo, baseReader: any RawBlockReader) async throws {
        let scanner = SignatureScanner(options: carveOptions)
        // Shared cache so the sequential scan and the forward-reading size resolvers don't fetch
        // the same regions off the device twice. If the caller already passed a session cache
        // (so previews can reuse the scan's reads), use it; otherwise make a carve-local one.
        let reader: any RawBlockReader
        let ownsCache: Bool
        if let session = baseReader as? CachingBlockReader {
            reader = session; ownsCache = false
        } else {
            reader = await CachingBlockReader(baseReader); ownsCache = true
        }
        defer { if ownsCache, let c = reader as? CachingBlockReader { Task { await c.purge() } } }
        let total = await reader.totalSize
        try Task.checkCancellation()
        let chunkSize = 4 * 1024 * 1024
        let overlap = 64
        var offset: Int64 = 0
        var consumed: [String: Int64] = [:]
        var embeddedUntil: Int64 = 0

        // Pipeline: prefetch the next chunk (via the reader actor) while the current one is scanned
        // and sized, so the device isn't left idle waiting on the CPU.
        func readChunk(_ off: Int64) -> Task<SecureData, Error> {
            let count = Int(min(Int64(chunkSize), total - off))
            return Task { try await reader.read(at: off, count: count) }
        }
        var pending: Task<SecureData, Error>? = total > 0 ? readChunk(0) : nil
        defer { pending?.cancel() }

        while let task = pending {
            try Task.checkCancellation()
            while paused {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 150_000_000)
            }

            let chunk = try await task.value
            try Task.checkCancellation()
            let chunkCount = chunk.count
            if chunkCount == 0 { chunk.wipe(); break }
            bytesRead += Int64(chunkCount)

            // Start the next read now so it overlaps the scan/sizing below.
            let advanced = offset + Int64(chunkCount)
            let nextOffset = advanced < total ? advanced - Int64(overlap) : advanced
            pending = nextOffset < total ? readChunk(nextOffset) : nil

            defer { chunk.wipe() }
            var cursor = offset == 0 ? 0 : overlap / 2
            while true {
                try Task.checkCancellation()
                let hits = chunk.withUnsafeBytes {
                    scanner.hits(in: $0, base: offset, total: total, overlap: overlap, device: device.id, cursor: &cursor)
                }
                if hits.isEmpty { break }
                for hit in hits {
                    try Task.checkCancellation()
                    while paused { try await Task.sleep(for: .milliseconds(150)) }
                    let signature = scanner[hit]
                    let ext = signature.fileExtension
                    guard hit.offset >= consumed[ext, default: 0] else { continue }
                    guard var file = try await resolve(hit, signature: signature, carver: scanner.carver,
                                                       reader: reader, total: total, device: device.id) else { continue }
                    try Task.checkCancellation()
                    let end = hit.offset + file.size
                    switch ext {
                    case "zip", "mp3", "ogg", "flac", "mpg", "gif":
                        consumed[ext] = end
                    case "jpg":
                        if end <= embeddedUntil {
                            file.signatureMatch = "Embedded JPEG"
                            file.recoveryQuality = .uncertain
                            file.confidence = 0.4
                        } else if file.recoveryQuality == .high {
                            embeddedUntil = end
                        }
                    default:
                        if file.recoveryQuality == .high,
                           signature.category == .raw || (signature.container == .riff && file.fileType == .video) {
                            embeddedUntil = max(embeddedUntil, end)
                        }
                    }
                    files.append(file)
                    progress.filesFound = files.count
                }
            }

            progress.bytesScanned = min(total, advanced)
            broadcast()

            offset = nextOffset
        }
    }

    private func resolve(_ hit: SignatureScanner.Hit, signature: FileSignature, carver: SignatureFileCarver,
                         reader: any RawBlockReader, total: Int64, device: DeviceID) async throws -> RecoverableFile? {
        let start = hit.offset
        let cap = min(signature.maxExpectedSize, total - start)
        guard cap > 0 else { return nil }
        let ext = signature.fileExtension
        func candidate(_ size: Int64, _ quality: RecoveryQuality, suffix: String? = nil,
                       name: String? = nil, type: RecoverableFileType? = nil) -> RecoverableFile? {
            guard size > 0, size <= cap else { return nil }
            var file = carver.makeContainerFile(
                fileExtension: suffix ?? ext, fileType: type ?? signature.fileType,
                displayName: name ?? signature.displayName, offset: start, size: size,
                confidence: quality == .high ? 0.85 : (quality == .partial ? 0.4 : 0.25), deviceID: device
            )
            file.recoveryQuality = quality
            return file
        }

        if var file = hit.riff {
            if file.fileType == .video {
                let resolved = try await AVIRecovery.size(of: file, total: total, reader: reader)
                file.size = resolved.size
                if resolved.partial { file.recoveryQuality = .partial }
            }
            return file
        }
        if let brand = hit.brand {
            let layout = try await movieLayout(start: start, cap: cap, reader: reader)
            let form = SignatureFileCarver.isoBMFFType(brand: brand)
            let indexed = layout.indexed || (form.fileType == .image && layout.metadata)
            let quality: RecoveryQuality = !layout.media ? .uncertain : (indexed && !layout.truncated ? .high : .partial)
            var file = candidate(layout.size, quality, suffix: form.fileExtension, name: form.displayName, type: form.fileType)
            if layout.repairable && form.fileType == .video { file?.repairHint = .mp4MissingMoov }
            return file
        }
        if signature.category == .raw {
            guard let raw = try await CameraRawCarver.resolve(extension: ext, start: start, cap: cap, reader: reader)
            else { return nil }
            var file = candidate(raw.size, raw.complete ? .high : .partial, suffix: raw.ext, name: raw.name)
            file?.embeddedPreview = raw.preview
            return file
        }
        if signature.container == .ebml {
            let result = try await resolveEBMLSize(start: start, cap: cap, reader: reader)
            guard result.valid else { return nil }
            return candidate(result.size, result.complete ? .high : .uncertain)
        }
        let match: (size: Int64, complete: Bool)?
        switch ext {
        case "mp3", "flac", "ogg":
            match = try await AudioCarver.resolve(extension: ext, start: start, cap: cap, reader: reader)
        case "gif":
            match = try await ArchiveCarver.resolve(extension: ext, start: start, cap: cap, reader: reader)
        case "zip":
            guard let zip = try await ArchiveCarver.resolveZIP(start: start, cap: cap, reader: reader) else { return nil }
            if let subtype = zip.subtype {
                let names = ["docx": "Word document", "xlsx": "Excel spreadsheet", "pptx": "PowerPoint presentation"]
                return candidate(zip.size, zip.complete ? .high : .partial, suffix: subtype, name: names[subtype], type: .document)
            }
            match = (zip.size, zip.complete)
        case "mpg":
            match = try await MPEGProgramCarver.resolve(start: start, cap: cap, reader: reader)
        case "jpg":
            if let jpeg = try await JPEGSegmentWalker.inspect(start: start, limit: start + cap, reader: reader) {
                return candidate(jpeg.end - start, jpeg.complete ? .high : .partial)
            }
            if let end = try await findJPEGEnd(start: start, limit: start + cap, reader: reader) {
                return candidate(end - start, .partial)
            }
            return candidate(cap, .uncertain)
        default:
            if let footer = signature.footer,
               let end = try await findFirstFooter(footer: footer, from: start + Int64(signature.magic.count),
                                                   limit: start + cap, reader: reader) {
                return candidate(end - start, .high)
            }
            return candidate(cap, .uncertain)
        }
        guard let match else { return nil }
        return candidate(match.size, match.complete ? .high : .partial)
    }

    /// Sizes a Matroska/WebM file from its EBML structure: skip the EBML header element, then read
    /// the Segment element's size (a variable-length integer after the `18 53 80 67` ID). Returns
    /// `valid == false` for a non-EBML match (no Segment where expected) so noise is rejected; a
    /// Segment with an unknown (streaming) size falls back to the cap.
    private func resolveEBMLSize(start: Int64, cap: Int64, reader: any RawBlockReader) async throws
        -> (size: Int64, valid: Bool, complete: Bool) {
        // Decode an EBML variable-length integer at `a[i]`: the leading-zero count of the first
        // byte gives the length; the value is the remaining bits. Returns (value, length); a value
        // of nil means "unknown size" (all data bits set).
        func vint(_ a: [UInt8], _ i: Int) -> (value: Int64?, length: Int)? {
            guard i < a.count, a[i] != 0 else { return nil }
            var mask: UInt8 = 0x80, length = 1
            while mask != 0, a[i] & mask == 0 { mask >>= 1; length += 1 }
            guard length <= 8, i + length <= a.count else { return nil }
            var value = Int64(a[i] & (mask &- 1)) // strip the length-marker bit
            var allOnes = (a[i] & (mask &- 1)) == (mask &- 1)
            for k in 1..<length {
                value = (value << 8) | Int64(a[i + k])
                if a[i + k] != 0xFF { allOnes = false }
            }
            return (allOnes ? nil : value, length)
        }

        func bytes(_ at: Int64, _ n: Int) async throws -> [UInt8] {
            let d = try await reader.read(at: at, count: n)
            defer { d.wipe() }
            return d.withUnsafeBytes { Array($0) }
        }

        // EBML header element: ID (4 bytes: 1A 45 DF A3) + size VINT + data.
        let head = try await bytes(start, 16)
        guard head.count >= 6, head[0] == 0x1A, head[1] == 0x45, head[2] == 0xDF, head[3] == 0xA3,
              let hsize = vint(head, 4), let headerData = hsize.value else { return (cap, false, false) }
        let segPos = start + 4 + Int64(hsize.length) + headerData
        guard segPos >= start, segPos < start + cap else { return (cap, false, false) }

        // Segment element: ID (4 bytes: 18 53 80 67) + size VINT + content.
        let seg = try await bytes(segPos, 16)
        guard seg.count >= 6, seg[0] == 0x18, seg[1] == 0x53, seg[2] == 0x80, seg[3] == 0x67,
              let ssize = vint(seg, 4) else { return (cap, false, false) }
        guard let segContent = ssize.value else { return (cap, true, false) } // unknown/streaming → cap
        let total = (segPos - start) + 4 + Int64(ssize.length) + segContent
        return (min(max(total, 8), cap), true, total <= cap)
    }

    /// Scans for the outer JPEG `FF D9`, counting nested `FF D8 … FF D9` pairs (EXIF thumbnails)
    /// so the carve isn't cut short at the thumbnail's end. Returns the absolute offset just past
    /// the outer EOI, or nil if the image doesn't terminate within `limit`.
    private func findJPEGEnd(start: Int64, limit: Int64, reader: any RawBlockReader) async throws -> Int64? {
        let window = 1 << 20
        var pos = start + 2 // skip the leading SOI (`FF D8`); the outer image counts as depth 1
        var depth = 1
        while pos < limit {
            try Task.checkCancellation()
            let toRead = Int(min(Int64(window), limit - pos))
            if toRead < 2 { break }
            let block = try await reader.read(at: pos, count: toRead)
            let n = block.count
            if n < 2 || n > toRead { block.wipe(); break }
            let end: Int64? = block.withUnsafeBytes { buf in
                var i = 0
                while i + 1 < buf.count {
                    guard buf[i] == 0xFF else { i += 1; continue }
                    // Marker fill is one or more FF bytes before the marker code. Advance only
                    // one byte so the final FF remains the prefix of, for example, FF FF D9.
                    if buf[i + 1] == 0xFF { i += 1; continue }
                    switch buf[i + 1] {
                    case 0xD8: depth += 1
                    case 0xD9:
                        depth -= 1
                        if depth == 0 { return pos + Int64(i) + 2 }
                    default: break
                    }
                    i += 2
                }
                return nil
            }
            block.wipe()
            if let end { return end }
            // Re-read the final byte next iteration in case a marker straddles the boundary.
            pos += Int64(max(1, n - 1))
        }
        return nil
    }

    private struct MovieLayout {
        var size: Int64 = 0
        var indexed = false
        var metadata = false
        var media = false
        var truncated = false
        var fragmented = false

        var repairable: Bool { media && !indexed && !fragmented }
    }

    private nonisolated func movieLayout(start: Int64, cap: Int64, reader: any RawBlockReader) async throws -> MovieLayout {
        let known: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "uuid", "meta",
                                  "mfra", "moof", "sidx", "styp", "pdin", "pnot", "udta", "emsg", "prft"]
        var layout = MovieLayout()
        guard start >= 0, cap > 0, cap <= Int64.max - start else { return layout }
        let end = start + cap
        var pos = start
        while end - pos >= 8 {
            try Task.checkCancellation()
            guard let box = try await MP4BoxWalk.topLevelBoxes(from: pos, to: end, reader: reader, maxBoxes: 1).first,
                  known.contains(box.type), pos == start || box.type != "ftyp" else { break }
            switch box.type {
            case "moov":
                let children = try await MP4BoxWalk.topLevelBoxes(from: box.payloadStart, to: box.payloadEnd,
                                                                  reader: reader)
                layout.indexed = children.contains { $0.type == "mvhd" } && children.contains { $0.type == "trak" }
            case "mdat":
                layout.media = layout.media || box.payloadEnd > box.payloadStart
                layout.truncated = layout.truncated || box.sizeWasImplausible
            case "meta":
                layout.metadata = box.size >= 12
            case "moof":
                layout.fragmented = true
            default: break
            }
            pos = box.payloadEnd
        }
        layout.size = pos - start
        return layout
    }

    nonisolated func verifyISOIndexState(
        _ input: [RecoverableFile], reader: any RawBlockReader
    ) async -> [RecoverableFile] {
        let isoExtensions: Set<String> = ["mp4", "mov", "m4v"]
        var result = input
        for index in result.indices {
            if Task.isCancelled { break }
            let file = result[index]
            guard file.fileType == .video,
                  isoExtensions.contains((file.displayName as NSString).pathExtension.lowercased()),
                  file.byteOffset >= 0, file.size > 16 else { continue }
            let content = FileContentReader(file: file, source: reader)
            guard let layout = try? await movieLayout(start: 0, cap: file.size, reader: content),
                  layout.size >= 8 else { continue }
            if !layout.indexed || !layout.media || layout.truncated {
                result[index].confidence = min(result[index].confidence, 0.4)
                result[index].recoveryQuality = layout.media && file.recoveryQuality != .uncertain ? .partial : .uncertain
            }
            if layout.repairable { result[index].repairHint = .mp4MissingMoov }
        }
        return result
    }

    nonisolated func joinCarvedVideosWithDeletedEntries(_ input: [RecoverableFile]) -> [RecoverableFile] {
        let extensions: Set<String> = ["mp4", "mov", "m4v"]
        var names: [Int64: [Int]] = [:]
        var candidates: [Int64: [Int]] = [:]
        for (index, file) in input.enumerated() {
            guard file.size > 0, file.fileType == .video,
                  extensions.contains((file.displayName as NSString).pathExtension.lowercased()) else { continue }
            if file.allocationStatus == .deleted && file.repairHint == nil {
                names[file.size, default: []].append(index)
            } else if file.isCarved {
                candidates[file.size, default: []].append(index)
            }
        }
        var result = input
        for (size, indices) in candidates {
            guard indices.count == 1, let entries = names[size], entries.count == 1 else { continue }
            let index = indices[0]
            let match = input[entries[0]]
            result[index].displayName = match.displayName
            result[index].originalPath = match.originalPath
            result[index].creationDate = match.creationDate
            result[index].modificationDate = match.modificationDate
        }
        return result
    }

    /// Scans forward for the first occurrence of `footer`, returning the absolute offset just past
    /// it, or nil if not found within `limit`. Used for unique terminal markers (PNG IEND, %%EOF).
    private func findFirstFooter(
        footer: [UInt8], from searchStart: Int64, limit: Int64, reader: any RawBlockReader
    ) async throws -> Int64? {
        let window = 1 << 20
        var pos = searchStart
        while pos < limit {
            let toRead = Int(min(Int64(window), limit - pos))
            if toRead < footer.count { break }
            let block = try await reader.read(at: pos, count: toRead)
            let n = block.count
            if n < footer.count { block.wipe(); break }
            let rel = block.withUnsafeBytes { findMagic(in: $0, magic: footer, from: 0) }
            block.wipe()
            if let rel { return pos + Int64(rel) + Int64(footer.count) }
            pos += Int64(max(1, n - (footer.count - 1)))
        }
        return nil
    }
}

private func findMagic(in buf: UnsafeRawBufferPointer, magic: [UInt8], from start: Int) -> Int? {
    guard !magic.isEmpty, magic.count <= buf.count, start >= 0 else { return nil }
    var i = start
    while i + magic.count <= buf.count {
        var matched = true
        for j in 0..<magic.count {
            if buf[i + j] != magic[j] {
                matched = false
                break
            }
        }
        if matched { return i }
        i += 1
    }
    return nil
}

/// A lightweight, Sendable reference back into the engine used to keep `runScan` decoupled from
/// isolated state during suspension points. Currently a placeholder for future checkpointing of
/// *scan position only* (never content) to support resume across launches.
private struct ScanCapture: Sendable {
    weak var engine: ScanEngine?
    init(engine: ScanEngine) { self.engine = engine }
}
