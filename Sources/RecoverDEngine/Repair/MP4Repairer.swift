import Foundation
import RecoverDCore

public struct MP4RepairSource: Sendable, Hashable {
    public let offset: Int64
    public let size: Int64

    public init(offset: Int64, size: Int64) {
        self.offset = offset
        self.size = size
    }
}

public enum MP4RepairPhase: String, Sendable, Hashable {
    case analyzing = "Reading headers"
    case scanning = "Scanning media data"
    case building = "Rebuilding the index"
}

public struct MP4RepairProgress: Sendable, Hashable {
    public let phase: MP4RepairPhase
    public let fraction: Double

    public init(phase: MP4RepairPhase, fraction: Double) {
        self.phase = phase
        self.fraction = fraction
    }
}

public struct MP4RepairReport: Sendable, Hashable {
    public var videoFrames: Int
    public var videoKeyframes: Int
    public var videoDurationSeconds: Double
    public var audioFrames: Int
    public var audioDurationSeconds: Double
    public var audioRecovered: Bool
    public var codecParametersVerified = false
    public var codecParametersMatch: Bool
    public var mediaBytesRecovered: Int64
    public var mediaBytesScanned: Int64
    public var scanCompletedFully: Bool
    public var notes: [String]

    public init(
        videoFrames: Int, videoKeyframes: Int, videoDurationSeconds: Double,
        audioFrames: Int, audioDurationSeconds: Double, audioRecovered: Bool,
        codecParametersMatch: Bool, mediaBytesRecovered: Int64, mediaBytesScanned: Int64,
        scanCompletedFully: Bool, notes: [String]
    ) {
        self.videoFrames = videoFrames
        self.videoKeyframes = videoKeyframes
        self.videoDurationSeconds = videoDurationSeconds
        self.audioFrames = audioFrames
        self.audioDurationSeconds = audioDurationSeconds
        self.audioRecovered = audioRecovered
        self.codecParametersMatch = codecParametersMatch
        self.mediaBytesRecovered = mediaBytesRecovered
        self.mediaBytesScanned = mediaBytesScanned
        self.scanCompletedFully = scanCompletedFully
        self.notes = notes
    }
}

public enum MP4RepairError: Error, Sendable, Equatable {
    case notAnMP4
    case mdatNotFound
    case referenceUnusable(String)
    case notEnoughFrames(found: Int)
    case rebuildFailed(String)

    public var localizedDescription: String {
        switch self {
        case .notAnMP4: "No MP4/MOV structure found in the broken file"
        case .mdatNotFound: "No mdat (media data) box found in the broken file"
        case .referenceUnusable(let why): "The reference clip cannot be used: \(why)"
        case .notEnoughFrames(let found): "Only \(found) video frames could be identified — not enough to rebuild"
        case .rebuildFailed(let why): "Rebuild failed: \(why)"
        }
    }
}

/// Rebuilds a playable MP4 from a carved ISO-BMFF video whose `moov` index is missing.
///
/// Approach (untrunc-style): the media bytes in `mdat` are copied verbatim — only the index
/// is rebuilt. A healthy clip recorded with the same device and settings supplies the codec
/// parameters (`stsd`) and per-frame timing; the broken file's raw H.264 access units are
/// located by walking their 4-byte length prefixes, and interleaved audio chunks are matched
/// by learning the reference's chunk layout. Output stays in RAM as `SecureData`; the caller
/// persists it only through `ExportManager`.
public struct MP4Repairer: Sendable {
    public init() {}

    public func repair(
        broken: MP4RepairSource,
        brokenReader: any RawBlockReader,
        reference: MP4RepairSource,
        referenceReader: any RawBlockReader,
        progress: (@Sendable (MP4RepairProgress) -> Void)? = nil
    ) async throws -> (data: SecureData, report: MP4RepairReport) {
        progress?(MP4RepairProgress(phase: .analyzing, fraction: 0))

        let brokenTotal = await brokenReader.totalSize
        guard broken.offset >= 0, broken.offset < brokenTotal, broken.size > 0 else { throw MP4RepairError.notAnMP4 }
        let brokenRegion = broken.offset..<(broken.offset + min(broken.size, brokenTotal - broken.offset))
        guard brokenRegion.count > 16 else { throw MP4RepairError.notAnMP4 }

        let brokenBoxes = try await MP4BoxWalk.topLevelBoxes(
            from: brokenRegion.lowerBound, to: brokenRegion.upperBound, reader: brokenReader
        )
        guard let mdat = brokenBoxes.first(where: { $0.type == "mdat" }) else {
            throw MP4RepairError.mdatNotFound
        }
        let ftyp = brokenBoxes.first(where: { $0.type == "ftyp" })
        var ftypBytes: [UInt8]? = nil
        if let ftyp, ftyp.size <= 64 * 1024, ftyp.size >= 8 {
            let chunk = try await brokenReader.read(at: ftyp.start, count: Int(ftyp.size))
            defer { chunk.wipe() }
            ftypBytes = chunk.withUnsafeBytes { Array($0) }
        }

        let referenceTotal = await referenceReader.totalSize
        guard reference.offset >= 0, reference.offset < referenceTotal, reference.size > 0 else { throw MP4RepairError.notAnMP4 }
        let referenceRegion = reference.offset..<(reference.offset + min(reference.size, referenceTotal - reference.offset))
        guard referenceRegion.count > 16 else { throw MP4RepairError.notAnMP4 }
        let referenceBoxes = try await MP4BoxWalk.topLevelBoxes(
            from: referenceRegion.lowerBound, to: referenceRegion.upperBound, reader: referenceReader
        )
        guard let referenceMoov = referenceBoxes.first(where: { $0.type == "moov" }),
              referenceMoov.size <= 512 * 1024 * 1024 else {
            throw MP4RepairError.referenceUnusable("no moov box found — the clip must be a healthy, complete recording")
        }
        let moovChunk = try await referenceReader.read(at: referenceMoov.start, count: Int(referenceMoov.size))
        defer { moovChunk.wipe() }
        let moovBytes = moovChunk.withUnsafeBytes { Array($0) }

        let referenceModel: MP4ReferenceModel
        do {
            referenceModel = try MP4ReferenceParser.parse(moovBytes: moovBytes)
        } catch let error as MP4RepairError {
            throw error
        }
        guard let videoModel = referenceModel.video else {
            throw MP4RepairError.referenceUnusable("no video track in the reference clip")
        }

        progress?(MP4RepairProgress(phase: .scanning, fraction: 0))
        let scan = try await MP4MediaScanner.scan(
            payloadStart: mdat.payloadStart,
            payloadEnd: min(mdat.payloadEnd, brokenRegion.upperBound),
            reader: brokenReader,
            videoModel: referenceModel.video,
            audioModel: referenceModel.audio,
            progress: { progress?(MP4RepairProgress(phase: .scanning, fraction: $0)) }
        )

        guard scan.video.count >= MP4MediaScanner.minVideoFrames,
              scan.video.contains(where: { $0.keyframe }) else {
            throw MP4RepairError.notEnoughFrames(found: scan.video.count)
        }

        var verified = false
        let spsMatch: Bool
        if let refSPS = videoModel.firstSPS,
           let brokenSPS = await firstInBandSPS(scan: scan, reader: brokenReader, mdat: mdat) {
            verified = true
            spsMatch = (brokenSPS == refSPS)
        } else {
            spsMatch = false
        }

        progress?(MP4RepairProgress(phase: .building, fraction: 0))
        let packed = try scan.packedSamples()
        let outputHeadLength = Int64((ftypBytes ?? MP4Leaf.defaultFTYP()).count)
            + Int64(MP4Leaf.mdatHeader(payloadLength: packed.length).count)
        let moov = try MP4Rebuilder.rebuildMoov(
            referenceMoov: moovBytes,
            reference: referenceModel,
            videoSamples: packed.video,
            audioChunks: packed.audio,
            outputPayloadStart: outputHeadLength
        )

        let output = try await MP4Rebuilder.assembleOutput(
            ftyp: ftypBytes,
            payloadStart: mdat.payloadStart,
            payloadLength: packed.length,
            ranges: packed.ranges,
            reader: brokenReader,
            moov: moov,
            progress: { progress?(MP4RepairProgress(phase: .building, fraction: $0)) }
        )

        var notes: [String] = []
        if scan.video.count < 10 {
            notes.append("Only a short video fragment survived. Playback is uncertain.")
        }
        if brokenBoxes.filter({ $0.type == "mdat" }).count > 1 {
            notes.append("This copy uses only the first media data box.")
        }
        if scan.skippedRegions > 0 {
            notes.append("\(scan.skippedRegions) region(s) of the media data could not be interpreted and were skipped.")
        }
        if scan.stalled {
            notes.append("Scanning stopped early at byte \(scan.scannedUntil) of \(scan.payloadLength) — trailing bytes were not readable as media data and were dropped.")
        }
        if scan.audio.isEmpty, referenceModel.audio != nil {
            notes.append("The audio track could not be matched in the media data; the repaired clip is video-only.")
        } else if !scan.audio.isEmpty {
            notes.append("Audio was matched by locating frame boundaries heuristically; a few audio frames may be distorted.")
        }
        if verified && !spsMatch {
            notes.append("The reference clip's H.264 parameters differ from this file (SPS mismatch). If it plays with artifacts, record a new reference clip with the same camera and settings.")
        }

        let totalAudioFrames = scan.audio.reduce(0) { $0 + $1.frameSizes.count }
        let audioDuration: Double
        if let audioModel = referenceModel.audio {
            let framesTicks = Int64(totalAudioFrames) * Int64(audioModel.sampleDelta)
            audioDuration = Double(framesTicks) / Double(audioModel.timescale)
        } else {
            audioDuration = 0
        }

        var report = MP4RepairReport(
            videoFrames: scan.video.count,
            videoKeyframes: scan.video.filter(\.keyframe).count,
            videoDurationSeconds: Double(scan.video.count * videoModel.sampleDelta) / Double(videoModel.timescale),
            audioFrames: totalAudioFrames,
            audioDurationSeconds: audioDuration,
            audioRecovered: !scan.audio.isEmpty,
            codecParametersMatch: spsMatch,
            mediaBytesRecovered: packed.length,
            mediaBytesScanned: scan.payloadLength,
            scanCompletedFully: !scan.stalled && packed.length == scan.payloadLength,
            notes: notes
        )

        report.codecParametersVerified = verified
        return (output, report)
    }

    private func firstInBandSPS(
        scan: MP4ScanOutcome, reader: any RawBlockReader, mdat: MP4Box
    ) async -> [UInt8]? {
        let keyframe = scan.video.first(where: { $0.keyframe }) ?? scan.video.first
        guard let sample = keyframe else { return nil }
        let sampleStart = mdat.payloadStart + sample.payloadOffset
        guard let chunk = try? await reader.read(at: sampleStart, count: min(Int(sample.size), 1 << 20)) else { return nil }
        defer { chunk.wipe() }
        let bytes = chunk.withUnsafeBytes { Array($0) }
        var pos = 0
        while pos + 6 <= bytes.count {
            guard let len = MP4Endian.u32BE(bytes, pos), len >= 2 else { return nil }
            let b0 = bytes[pos + 4]
            let nalType = b0 & 0x1F
            if nalType == 7, pos + 4 + Int(len) <= bytes.count {
                return Array(bytes[(pos + 4)..<(pos + 4 + Int(len))])
            }
            pos += 4 + Int(len)
        }
        return nil
    }
}
