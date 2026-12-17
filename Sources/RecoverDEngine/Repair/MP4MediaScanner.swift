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

    var lastSampleEnd: Int64 {
        var end: Int64 = 0
        if let lastVideo = video.last { end = max(end, lastVideo.payloadOffset + lastVideo.size) }
        if let lastAudio = audio.last { end = max(end, lastAudio.payloadOffset + lastAudio.byteLength) }
        return end
    }
}

enum MP4MediaScanner {

    static let plausibleNalTypes: Set<UInt8> = [1, 5, 6, 7, 8, 9, 12]
    static let minVideoFrames = 10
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
            guard let len = MP4Endian.u32BE(window, rel), len >= 4,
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
        // A real video sample never approaches 4x the reference's largest sample; garbage
        // "NALs" carved out of audio or filler carry random lengths that do.
        let maxVideoSampleBytes = Int64(max(videoModel?.maxSampleSize ?? 1_000_000, 1) * 4)

        func resyncVideo(after from: Int64) async throws -> Int64? {
            let bound = min(payloadEnd, from + Int64(windowSize))
            var searchPos = from + 1
            var lastWindowStart: Int64 = -1
            while searchPos < bound {
                try Task.checkCancellation()
                try await ensure(searchPos, 16)
                if windowStart == lastWindowStart { return nil }
                lastWindowStart = windowStart
                var i = max(0, Int(searchPos - windowStart))
                while i + 6 <= window.count {
                    let b0 = window[i + 4]
                    if b0 & 0x80 == 0, plausibleNalTypes.contains(b0 & 0x1F),
                       let len = MP4Endian.u32BE(window, i),
                       len >= 4, len <= 4_000_000,
                       windowStart + Int64(i) + 4 + len <= payloadEnd,
                       let first = try await frame(at: windowStart + Int64(i)) {
                        var hop = first.end
                        var hopType: UInt8 = first.nalType
                        var chain = 1
                        while chain < 3, let next = try await frame(at: hop) {
                            hopType = next.nalType
                            hop = next.end
                            chain += 1
                        }
                        // A 3-NAL chain always validates. A 2-NAL chain does when the second
                        // NAL is a picture — the common `SEI + IDR` chunk boundary (config in
                        // stsd, not in-band), which random audio bytes don't reproduce.
                        if chain == 3 || (chain == 2 && (hopType == 1 || hopType == 5)) {
                            return first.start
                        }
                        if windowStart != lastWindowStart {
                            searchPos = max(searchPos, windowStart)
                            break
                        }
                    }
                    i += 1
                }
                if windowStart == lastWindowStart {
                    searchPos = min(bound, windowStart + Int64(window.count))
                }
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
                    video.append(MP4ScannedVideoSample(payloadOffset: start - payloadStart,
                                                        size: pos - start,
                                                        keyframe: false))
                    pendingAUStart = nil
                default:
                    if pendingAUStart == nil { pendingAUStart = f.start }
                    pos = f.end
                }
                if !untrusted { continue }
            }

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
        let candidates = model.sampleSizesByFrequency
        guard !candidates.isEmpty else { return nil }
        let maxChunkBytes = max(Int64(64 * 1024),
                                Int64(model.samplesPerChunkMode) * Int64(max(1, model.sampleSizeMode)) * 8)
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
                   len >= 4, len <= 4_000_000,
                   scanPos + Int64(i) + 4 + len <= payloadEnd,
                   let f = try await frameAt(scanPos + Int64(i)) {
                    targets.append(f.start)
                    scanPos = f.start + 1
                    found = true
                    break
                }
                i += 1
            }
            if !found { scanPos += Int64(buf.count) }
        }
        targets.append(payloadEnd)

        for target in targets {
            var dead: Set<Int64> = []
            func dfs(_ p: Int64, _ frames: [Int], _ budget: inout Int) async throws -> [Int]? {
                guard budget > 0, !dead.contains(p) else { return nil }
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
