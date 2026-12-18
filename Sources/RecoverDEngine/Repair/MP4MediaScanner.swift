import Foundation
import RecoverDCore

struct MP4ScannedVideoSample: Sendable {
    let payloadOffset: Int64
    let size: Int64
    let keyframe: Bool
}

struct MP4ScannedAudioChunk: Sendable {
    let payloadOffset: Int64
    let frameSizes: [Int]

    var byteLength: Int64 { Int64(frameSizes.reduce(0, +)) }
}

struct MP4ScanOutcome: Sendable {
    let video: [MP4ScannedVideoSample]
    let audio: [MP4ScannedAudioChunk]
    let scannedUntil: Int64
    let payloadLength: Int64
    let stalled: Bool
    let skippedRegions: Int

    func packedSamples() throws -> (video: [MP4ScannedVideoSample], audio: [MP4ScannedAudioChunk], ranges: [Range<Int64>], length: Int64) {
        var ranges: [Range<Int64>] = []
        var length: Int64 = 0
        var frames: [MP4ScannedVideoSample] = []
        var chunks: [MP4ScannedAudioChunk] = []
        var v = 0
        var a = 0
        func include(_ start: Int64, _ count: Int64) throws {
            guard count > 0, start >= (ranges.last?.upperBound ?? 0), count <= payloadLength - start else {
                throw MP4RepairError.rebuildFailed("overlapping or incomplete samples")
            }
            if let last = ranges.last, last.upperBound == start {
                ranges[ranges.count - 1] = last.lowerBound..<(start + count)
            } else {
                ranges.append(start..<(start + count))
            }
            length += count
        }
        while v < video.count || a < audio.count {
            try Task.checkCancellation()
            if a == audio.count || (v < video.count && video[v].payloadOffset < audio[a].payloadOffset) {
                let item = video[v]
                frames.append(.init(payloadOffset: length, size: item.size, keyframe: item.keyframe))
                try include(item.payloadOffset, item.size)
                v += 1
            } else {
                let item = audio[a]
                chunks.append(.init(payloadOffset: length, frameSizes: item.frameSizes))
                try include(item.payloadOffset, item.byteLength)
                a += 1
            }
        }
        return (frames, chunks, ranges, length)
    }
}

enum MP4MediaScanner {

    static let plausibleNalTypes: Set<UInt8> = [1, 5, 6, 7, 8, 9, 12]
    static let minVideoFrames = 3
    static let windowSize = 2 * 1024 * 1024

    struct Frame: Sendable {
        let start: Int64
        let nalLength: Int64
        let nalType: UInt8
        var end: Int64 { start + 4 + nalLength }
    }

    static func scan(
        payloadStart: Int64,
        payloadEnd: Int64,
        reader: any RawBlockReader,
        videoModel: MP4ReferenceTrackModel?,
        audioModel: MP4ReferenceTrackModel?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> MP4ScanOutcome {
        let length = payloadEnd - payloadStart
        guard length > 16 else {
            return MP4ScanOutcome(video: [], audio: [], scannedUntil: 0,
                                  payloadLength: max(0, length), stalled: false,
                                  skippedRegions: 0)
        }
        try Task.checkCancellation()

        var window: [UInt8] = []
        var windowStart: Int64 = payloadStart

        func ensure(_ offset: Int64, _ count: Int) async throws {
            if !window.isEmpty,
               offset >= windowStart,
               offset + Int64(count) <= windowStart + Int64(window.count) {
                return
            }
            let readCount = min(Int64(windowSize), payloadEnd - offset)
            guard readCount > 0 else { return }
            windowStart = offset
            let chunk = try await reader.read(at: offset, count: Int(readCount))
            defer { chunk.wipe() }
            window = chunk.withUnsafeBytes { Array($0) }
        }

        func frame(at pos: Int64) async throws -> Frame? {
            try await ensure(pos, 6)
            let rel = Int(pos - windowStart)
            guard rel >= 0, rel + 6 <= window.count else { return nil }
            guard let len = MP4Endian.u32BE(window, rel), len >= 4 || (len == 2 && window[rel + 4] == 9),
                  len <= maxVideoSampleBytes,
                  pos + 4 + len <= payloadEnd else { return nil }
            let b0 = window[rel + 4]
            guard b0 & 0x80 == 0, plausibleNalTypes.contains(b0 & 0x1F) else { return nil }
            return Frame(start: pos, nalLength: len, nalType: b0 & 0x1F)
        }

        func byte(at pos: Int64) async throws -> UInt8? {
            try await ensure(pos, 1)
            let rel = Int(pos - windowStart)
            guard rel >= 0, rel < window.count else { return nil }
            return window[rel]
        }

        func readBytes(at offset: Int64, count: Int) async throws -> [UInt8]? {
            try await ensure(offset, count)
            let rel = Int(offset - windowStart)
            guard rel >= 0, rel + count <= window.count else { return nil }
            return Array(window[rel..<(rel + count)])
        }

        var video: [MP4ScannedVideoSample] = []
        var audioChunks: [MP4ScannedAudioChunk] = []
        var pendingAUStart: Int64? = nil
        var pos = payloadStart
        var stalled = false
        var skippedRegions = 0
        var lastProgressVideoCount = 0
        let maxVideoSampleBytes = max(64 * 1024, Int64(videoModel?.maxSampleSize ?? 1_000_000) * 4)

        func resyncVideo(after from: Int64) async throws -> Int64? {
            let bound = from + min(payloadEnd - from, Int64(windowSize))
            var searchPos = from + 1
            while searchPos < bound {
                try Task.checkCancellation()
                try await ensure(searchPos, 6)
                let bytes = window
                let base = windowStart
                var i = Int(searchPos - base)
                guard i >= 0, i + 6 <= bytes.count else { break }
                while i + 6 <= bytes.count, base + Int64(i) < bound {
                    if i % 16384 == 0 { try Task.checkCancellation() }
                    let b0 = bytes[i + 4]
                    if b0 & 0x80 == 0, plausibleNalTypes.contains(b0 & 0x1F),
                       let len = MP4Endian.u32BE(bytes, i), len >= 4 || (len == 2 && b0 == 9),
                       len <= maxVideoSampleBytes, len <= payloadEnd - base - Int64(i) - 4 {
                        let start = base + Int64(i)
                        if let second = try await frame(at: start + 4 + len) {
                            if second.nalType == 1 || second.nalType == 5 { return start }
                            if try await frame(at: second.end) != nil { return start }
                        }
                    }
                    i += 1
                }
                searchPos = base + Int64(i)
            }
            return nil
        }

        while pos + 8 <= payloadEnd {
            try Task.checkCancellation()
            if let progress, video.count - lastProgressVideoCount >= 64 {
                lastProgressVideoCount = video.count
                progress(min(1.0, Double(pos - payloadStart) / Double(length)))
            }

            if let f = try await frame(at: pos) {
                var untrusted = false
                switch f.nalType {
                case 9:
                    pendingAUStart = f.start
                    pos = f.end
                case 7, 8:
                    if pendingAUStart == nil { pendingAUStart = f.start }
                    pos = f.end
                case 5:
                    let start = pendingAUStart ?? f.start
                    pos = f.end
                    guard pos - start <= maxVideoSampleBytes else {
                        pos = start
                        pendingAUStart = nil
                        untrusted = true
                        break
                    }
                    video.append(MP4ScannedVideoSample(payloadOffset: start - payloadStart,
                                                        size: pos - start,
                                                        keyframe: true))
                    pendingAUStart = nil
                case 1:
                    let start = pendingAUStart ?? f.start
                    pos = f.end
                    guard pos - start <= maxVideoSampleBytes else {
                        pos = start
                        pendingAUStart = nil
                        untrusted = true
                        break
                    }
                    if !video.isEmpty {
                        video.append(MP4ScannedVideoSample(payloadOffset: start - payloadStart,
                                                            size: pos - start, keyframe: false))
                    }
                    pendingAUStart = nil
                default:
                    if pendingAUStart == nil { pendingAUStart = f.start }
                    pos = f.end
                }
                if !untrusted { continue }
            }

            pendingAUStart = nil
            if let audioModel,
               await aacPlausibleStart(at: pos, byteAt: byte),
               let walked = try await walkAudioChunk(
                 at: pos, model: audioModel, payloadEnd: payloadEnd,
                 frameAt: frame, byteAt: byte, readBytes: readBytes
               ) {
                audioChunks.append(MP4ScannedAudioChunk(payloadOffset: pos - payloadStart,
                                                        frameSizes: walked))
                pos += Int64(walked.reduce(0, +))
                continue
            }

            if let resume = try await resyncVideo(after: pos) {
                skippedRegions += 1
                pos = resume
                continue
            }
            stalled = true
            break
        }

        return MP4ScanOutcome(video: video, audio: audioChunks,
                              scannedUntil: pos - payloadStart,
                              payloadLength: length, stalled: stalled,
                              skippedRegions: skippedRegions)
    }

    /// Walks an audio chunk frame by frame with variable frame sizes. The chunk's end anchor —
    /// the next valid video NAL, or the payload end — is located first, and the walk becomes an
    /// exact cover of the bytes between: every candidate boundary must look like the start of a
    /// raw AAC frame (a `SCE`/`CPE` sync element, first byte below 0x40), and landing on a video
    /// NAL inside the span invalidates the step. Real webcam audio varies by tens of bytes per
    /// frame, and some encoders emit B-frame NALs whose first byte also passes the AAC check, so
    /// neither a uniform-size assumption nor a free-running greedy walk survives contact with a
    /// real recording; anchoring on video makes the boundaries hard. A bounded node budget and
    /// dead-position memo guarantee termination.
    private static func walkAudioChunk(
        at pos: Int64,
        model: MP4ReferenceTrackModel,
        payloadEnd: Int64,
        frameAt: (Int64) async throws -> Frame?,
        byteAt: (Int64) async throws -> UInt8?,
        readBytes: (Int64, Int) async throws -> [UInt8]?
    ) async throws -> [Int]? {
        let candidates = model.sampleSizesByFrequency.filter { $0 > 0 }
        guard !candidates.isEmpty else { return nil }
        let maxChunkBytes = min(Int64(1024 * 1024), max(Int64(64 * 1024),
                                Int64(min(8192, model.samplesPerChunkMode)) * Int64(max(1, model.sampleSizeMode)) * 8))
        let minCandidate = Int64(candidates.min() ?? 1)
        let bySize = candidates.sorted()

        // Audio frame sizes drift smoothly (energy continuity), so after the first frame the
        // candidates closest to the previous size are tried first. A misaligned path that
        // happens to chain through plausible-looking bytes jumps sizes at random; the true
        // path is smooth, and preferring it keeps the search on track.
        func orderedCandidates(after previous: Int?) -> [Int] {
            guard let previous else { return candidates }
            var result: [Int] = []
            let insertion = bySize.firstIndex(where: { $0 >= previous }) ?? bySize.count
            var lo = insertion - 1, hi = insertion
            while lo >= 0 || hi < bySize.count {
                let takeLow: Bool
                switch (lo >= 0 ? abs(bySize[lo] - previous) : Int.max,
                        hi < bySize.count ? abs(bySize[hi] - previous) : Int.max) {
                case let (dl, dh): takeLow = dl <= dh
                }
                if takeLow, lo >= 0 { result.append(bySize[lo]); lo -= 1 }
                else if hi < bySize.count { result.append(bySize[hi]); hi += 1 }
                else { break }
            }
            return result
        }

        var targets: [Int64] = []
        var scanPos = pos + 1
        let scanLimit = min(payloadEnd, pos + maxChunkBytes)
        while scanPos < scanLimit, targets.count < 16 {
            guard let buf = try await readBytes(scanPos, Int(min(scanLimit - scanPos, 65536))) else { break }
            var i = 0
            var found = false
            while i + 6 <= buf.count {
                let b0 = buf[i + 4]
                if b0 & 0x80 == 0, plausibleNalTypes.contains(b0 & 0x1F),
                   let len = MP4Endian.u32BE(buf, i),
                   len >= 4 || (len == 2 && b0 == 9), len <= 4_000_000,
                   scanPos + Int64(i) + 4 + len <= payloadEnd,
                   let f = try await frameAt(scanPos + Int64(i)) {
                    targets.append(f.start)
                    scanPos = f.start + 1
                    found = true
                    break
                }
                i += 1
            }
            if !found { scanPos += Int64(max(1, buf.count - 5)) }
        }
        targets.append(payloadEnd)

        for target in targets {
            var dead: Set<Int64> = []
            func dfs(_ p: Int64, _ frames: [Int], _ budget: inout Int) async throws -> [Int]? {
                try Task.checkCancellation()
                guard frames.count <= 1024, budget > 0, !dead.contains(p) else { return nil }
                budget -= 1
                if p == target { return frames.isEmpty ? nil : frames }
                guard target - p >= minCandidate else { return nil }
                for size in orderedCandidates(after: frames.last) {
                    let next = p + Int64(size)
                    guard next <= target else { continue }
                    if next == target { return frames + [size] }
                    if try await frameAt(next) != nil { continue }
                    if await aacPlausibleStart(at: next, byteAt: byteAt) {
                        if let solution = try await dfs(next, frames + [size], &budget) {
                            return solution
                        }
                    }
                }
                dead.insert(p)
                return nil
            }
            var budget = 20_000
            if let solution = try await dfs(pos, [], &budget) {
                return solution
            }
        }
        return nil
    }

    /// Raw AAC-LC frames begin with a sync element: `SCE` (0b000) or `CPE` (0b001) with a
    /// small element instance tag, so the first byte is 0x00/0x01 (mono) or 0x20/0x21 (stereo)
    /// in practice — verified against a real C920 recording where all frames start with
    /// 0x20/0x21. The tight mask matters: one byte in four is below 0x40, which lets a
    /// misaligned walk chain through arbitrary bytes; the sync-element pattern is rare
    /// enough that a wrong frame boundary almost never validates.
    private static func aacPlausibleStart(
        at offset: Int64, byteAt: (Int64) async throws -> UInt8?
    ) async -> Bool {
        guard let b = try? await byteAt(offset) else { return false }
        return b & 0xFE == 0x00 || b & 0xFE == 0x20
    }
}
