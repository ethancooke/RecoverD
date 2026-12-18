import Foundation
import RecoverDCore

struct MP4ReferenceTrackModel: Sendable {
    enum Kind: String, Sendable {
        case video = "vide"
        case audio = "soun"

        static func fromHandler(_ h: String) -> Kind? {
            switch h {
            case "vide": return .video
            case "soun": return .audio
            default: return nil
            }
        }
    }

    let kind: Kind
    let timescale: Int
    let sampleDelta: Int
    let sampleSizeMode: Int
    let maxSampleSize: Int
    let topSampleSizes: [Int]
    let sampleSizesByFrequency: [Int]
    let samplesPerChunkMode: Int
    let stsdRaw: [UInt8]
    let firstSPS: [UInt8]?
    let hasUniformSampleSize: Bool
}

struct MP4ReferenceModel: Sendable {
    let mvhdTimescale: Int
    let tracks: [MP4ReferenceTrackModel]

    var video: MP4ReferenceTrackModel? { tracks.first { $0.kind == .video } }
    var audio: MP4ReferenceTrackModel? { tracks.first { $0.kind == .audio } }
}

enum MP4ReferenceParser {

    static func parse(moovBytes: [UInt8]) throws -> MP4ReferenceModel {
        let moov = MP4MemBox(type: "moov", raw: moovBytes)
        let top = MP4MemBoxes.children(of: moov)

        guard let mvhd = MP4MemBoxes.first("mvhd", in: top) else {
            throw MP4RepairError.referenceUnusable("reference has no mvhd box")
        }
        guard let mvhdTimescale = timescale(of: mvhd), mvhdTimescale > 0 else {
            throw MP4RepairError.referenceUnusable("reference mvhd has no timescale")
        }

        var tracks: [MP4ReferenceTrackModel] = []
        for trak in top where trak.type == "trak" {
            if let model = try parseTrack(trak) { tracks.append(model) }
        }

        guard !tracks.isEmpty else {
            throw MP4RepairError.referenceUnusable("reference has no usable tracks")
        }
        guard tracks.contains(where: { $0.kind == .video }) else {
            throw MP4RepairError.referenceUnusable("reference has no video track")
        }

        return MP4ReferenceModel(mvhdTimescale: mvhdTimescale, tracks: tracks)
    }

    private static func parseTrack(_ trak: MP4MemBox) throws -> MP4ReferenceTrackModel? {
        let trakChildren = MP4MemBoxes.children(of: trak)
        guard let mdia = MP4MemBoxes.first("mdia", in: trakChildren) else { return nil }
        let mdiaChildren = MP4MemBoxes.children(of: mdia)

        guard let hdlr = MP4MemBoxes.first("hdlr", in: mdiaChildren),
              hdlr.raw.count >= 20,
              let handler = String(bytes: hdlr.raw[16..<20], encoding: .ascii),
              let kind = MP4ReferenceTrackModel.Kind.fromHandler(handler) else { return nil }

        guard let mdhd = MP4MemBoxes.first("mdhd", in: mdiaChildren),
              let timescale = timescale(of: mdhd), timescale > 0 else {
            throw MP4RepairError.referenceUnusable("reference track has no mdhd timescale")
        }

        guard let minf = MP4MemBoxes.first("minf", in: mdiaChildren),
              let stbl = MP4MemBoxes.first("stbl", in: MP4MemBoxes.children(of: minf)) else {
            throw MP4RepairError.referenceUnusable("reference track has no stbl box")
        }
        let stblChildren = MP4MemBoxes.children(of: stbl)

        guard let stsd = MP4MemBoxes.first("stsd", in: stblChildren) else {
            throw MP4RepairError.referenceUnusable("reference track has no stsd box")
        }

        if kind == .video {
            guard let config = locate("avcC", in: stsd.raw), config.count >= 6, config[4] & 3 == 3 else {
                throw MP4RepairError.referenceUnusable("choose an H.264 recording with four-byte NAL lengths")
            }
        } else if stsd.raw.count < 24 || !stsd.raw[20..<24].elementsEqual("mp4a".utf8) {
            return nil
        }
        let (delta, _) = sttsStats(stblChildren)
        guard delta > 0 else {
            throw MP4RepairError.referenceUnusable("reference track has no usable stts durations")
        }

        let (sizeMode, sizeMax, topSizes, sizeFrequency, isUniform) = stszStats(stblChildren)

        return MP4ReferenceTrackModel(
            kind: kind,
            timescale: timescale,
            sampleDelta: delta,
            sampleSizeMode: sizeMode,
            maxSampleSize: sizeMax,
            topSampleSizes: topSizes,
            sampleSizesByFrequency: sizeFrequency,
            samplesPerChunkMode: stscSamplesPerChunkMode(stblChildren),
            stsdRaw: stsd.raw,
            firstSPS: kind == .video ? firstSPSInStsd(stsd.raw) : nil,
            hasUniformSampleSize: isUniform
        )
    }

    static func timescale(of box: MP4MemBox) -> Int? {
        guard box.raw.count > 24 else { return nil }
        let version = box.raw[8]
        let offset = version == 1 ? 28 : 20
        guard let v = MP4Endian.u32BE(box.raw, offset) else { return nil }
        return Int(v)
    }

    private static func sttsStats(_ stblChildren: [MP4MemBox]) -> (delta: Int, uniform: Bool) {
        guard let stts = MP4MemBoxes.first("stts", in: stblChildren),
              stts.raw.count >= 16,
              let entryCount = MP4Endian.u32BE(stts.raw, 12) else { return (0, false) }
        guard entryCount > 0 else { return (0, false) }
        var deltas: [Int: Int] = [:]
        var totalSamples = 0
        for i in 0..<Int(entryCount) {
            let base = 16 + i * 8
            guard let count = MP4Endian.u32BE(stts.raw, base),
                  let delta = MP4Endian.u32BE(stts.raw, base + 4) else { break }
            deltas[Int(delta), default: 0] += Int(count)
            totalSamples += Int(count)
        }
        guard let (modeDelta, modeCount) = deltas.max(by: { $0.value < $1.value }) else { return (0, false) }
        return (modeDelta, modeCount == totalSamples)
    }

    private static func stszStats(
        _ stblChildren: [MP4MemBox]
    ) -> (mode: Int, max: Int, topSizes: [Int], frequency: [Int], uniform: Bool) {
        guard let stsz = MP4MemBoxes.first("stsz", in: stblChildren),
              stsz.raw.count >= 20,
              let uniformSize = MP4Endian.u32BE(stsz.raw, 12),
              let sampleCount = MP4Endian.u32BE(stsz.raw, 16) else { return (0, 0, [], [], false) }
        if uniformSize > 0 {
            return (Int(uniformSize), Int(uniformSize), [Int(uniformSize)], [Int(uniformSize)], true)
        }
        var counts: [Int: Int] = [:]
        for i in 0..<Int(sampleCount) {
            guard let s = MP4Endian.u32BE(stsz.raw, 20 + i * 4) else { break }
            counts[Int(s), default: 0] += 1
        }
        let sorted = counts.sorted { $0.value > $1.value }
        let frequency = sorted.prefix(256).map(\.key)
        let topSizes = sorted.prefix(3).map(\.key)
        let maxSize = counts.keys.max() ?? 0
        return (sorted.first?.key ?? 0, maxSize, topSizes, frequency, false)
    }

    private static func stscSamplesPerChunkMode(_ stblChildren: [MP4MemBox]) -> Int {
        guard let stsc = MP4MemBoxes.first("stsc", in: stblChildren),
              stsc.raw.count >= 16,
              let entryCount = MP4Endian.u32BE(stsc.raw, 12), entryCount > 0 else { return 0 }
        var counts: [Int: Int] = [:]
        for i in 0..<Int(entryCount) {
            guard let samplesPerChunk = MP4Endian.u32BE(stsc.raw, 16 + i * 12 + 4) else { break }
            counts[Int(samplesPerChunk), default: 0] += 1
        }
        return counts.max(by: { $0.value < $1.value })?.key ?? 0
    }

    static func firstSPSInStsd(_ stsdRaw: [UInt8]) -> [UInt8]? {
        guard let avcC = locate("avcC", in: stsdRaw), avcC.count >= 10 else { return nil }
        let numSPS = Int(avcC[5] & 0x1F)
        guard numSPS >= 1 else { return nil }
        guard let len = MP4Endian.u16BE(avcC, 6), len > 0, 8 + len <= avcC.count else { return nil }
        return Array(avcC[8..<(8 + len)])
    }

    private static func locate(_ type: String, in bytes: [UInt8]) -> [UInt8]? {
        let target = Array(type.utf8)
        guard bytes.count > target.count + 8 else { return nil }
        var i = 0
        while i + target.count < bytes.count {
            if bytes[i] == target[0],
               Array(bytes[i..<(i + 4)]) == target {
                guard let size = MP4Endian.u32BE(bytes, i - 4), size >= 8,
                      i - 4 + Int(size) <= bytes.count else { return nil }
                return Array(bytes[(i + 4)..<(i - 4 + Int(size))])
            }
            i += 1
        }
        return nil
    }
}
