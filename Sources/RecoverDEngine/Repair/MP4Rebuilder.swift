import Foundation
import RecoverDCore

final class MP4BuilderNode {
    let type: String
    var children: [MP4BuilderNode]?
    var raw: [UInt8]?

    init(composite type: String, children: [MP4BuilderNode]) {
        self.type = type
        self.children = children
        self.raw = nil
    }

    init(leaf box: MP4MemBox) {
        self.type = box.type
        self.children = nil
        self.raw = box.raw
    }

    func serialized() -> [UInt8] {
        if let raw { return raw }
        var body: [UInt8] = []
        for child in children ?? [] { body.append(contentsOf: child.serialized()) }
        return MP4Leaf.makeBoxHeader(type: type, bodyCount: body.count) + body
    }

    func first(_ type: String) -> MP4BuilderNode? {
        children?.first { $0.type == type }
    }
}

enum MP4Leaf {

    static func makeBoxHeader(type: String, bodyCount: Int) -> [UInt8] {
        MP4Endian.u32(Int64(8 + bodyCount)) + Array(type.utf8)
    }

    static func box(type: String, body: [UInt8]) -> [UInt8] {
        makeBoxHeader(type: type, bodyCount: body.count) + body
    }

    static func zeroFlags() -> [UInt8] { [0, 0, 0, 0] }

    static func stts(sampleCount: Int, delta: Int) -> [UInt8] {
        box(type: "stts", body: zeroFlags() + MP4Endian.u32(1)
            + MP4Endian.u32(Int64(sampleCount)) + MP4Endian.u32(Int64(delta)))
    }

    static func stss(sampleNumbers: [Int]) -> [UInt8]? {
        guard !sampleNumbers.isEmpty else { return nil }
        var body = zeroFlags() + MP4Endian.u32(Int64(sampleNumbers.count))
        for n in sampleNumbers { body += MP4Endian.u32(Int64(n)) }
        return box(type: "stss", body: body)
    }

    static func stsc(entries: [(firstChunk: Int, samplesPerChunk: Int)]) -> [UInt8] {
        var body = zeroFlags() + MP4Endian.u32(Int64(entries.count))
        for e in entries {
            body += MP4Endian.u32(Int64(e.firstChunk)) + MP4Endian.u32(Int64(e.samplesPerChunk)) + MP4Endian.u32(1)
        }
        return box(type: "stsc", body: body)
    }

    static func stsz(sampleSizes: [Int]) -> [UInt8] {
        var body = zeroFlags() + MP4Endian.u32(0) + MP4Endian.u32(Int64(sampleSizes.count))
        for s in sampleSizes { body += MP4Endian.u32(Int64(s)) }
        return box(type: "stsz", body: body)
    }

    static func chunkOffsets(offsets: [Int64]) -> [UInt8] {
        let needs64 = offsets.contains { $0 > 0xFFFF_FFFF }
        var body = zeroFlags() + MP4Endian.u32(Int64(offsets.count))
        for o in offsets { body += needs64 ? MP4Endian.u64(o) : MP4Endian.u32(o) }
        return box(type: needs64 ? "co64" : "stco", body: body)
    }

    static func defaultFTYP() -> [UInt8] {
        box(type: "ftyp", body: Array("isom".utf8) + MP4Endian.u32(0)
            + Array("isom".utf8) + Array("mp42".utf8))
    }

    static func mdatHeader(payloadLength: Int64) -> [UInt8] {
        let total = 8 + payloadLength
        if total > 0xFFFF_FFFF {
            return MP4Endian.u32(1) + Array("mdat".utf8) + MP4Endian.u64(total + 8)
        }
        return MP4Endian.u32(total) + Array("mdat".utf8)
    }
}

enum MP4Rebuilder {

    private static let compositeTypes: Set<String> = ["trak", "mdia", "minf", "stbl"]

    static func rebuildMoov(
        referenceMoov: [UInt8],
        reference: MP4ReferenceModel,
        videoSamples: [MP4ScannedVideoSample],
        audioChunks: [MP4ScannedAudioChunk],
        outputPayloadStart: Int64
    ) throws -> [UInt8] {
        let moovBox = MP4MemBox(type: "moov", raw: referenceMoov)
        let root = MP4BuilderNode(composite: "moov", children: MP4MemBoxes.children(of: moovBox).map { node(from: $0, depth: 0) })

        guard let mvhd = root.first("mvhd") else {
            throw MP4RepairError.referenceUnusable("reference moov has no mvhd")
        }

        var keptTracks: [(kind: MP4ReferenceTrackModel.Kind, durationTimescale: Int64, timescale: Int)] = []
        var newTraks: [MP4BuilderNode] = []
        var handledKinds = Set<MP4ReferenceTrackModel.Kind>()

        for child in root.children ?? [] {
            if child.type == "trak" {
                guard let kind = handlerKind(of: child), !handledKinds.contains(kind) else { continue }
                if let rebuilt = try rebuildTrack(child, kind: kind, reference: reference,
                                                  videoSamples: videoSamples,
                                                  audioChunks: audioChunks,
                                                  outputPayloadStart: outputPayloadStart,
                                                  keptTracks: &keptTracks) {
                    handledKinds.insert(kind)
                    newTraks.append(rebuilt)
                }
            }
        }

        guard keptTracks.contains(where: { $0.kind == .video }) else {
            throw MP4RepairError.rebuildFailed("no video track could be rebuilt")
        }

        let mvhdTimescale = reference.mvhdTimescale
        let mvhdDuration = keptTracks
            .map { movieDuration($0.durationTimescale, from: $0.timescale, to: mvhdTimescale) }
            .max() ?? 0
        patchDuration(mvhd, duration: mvhdDuration)

        root.children = [mvhd] + newTraks
        return root.serialized()
    }

    private static func handlerKind(of trak: MP4BuilderNode) -> MP4ReferenceTrackModel.Kind? {
        guard let mdia = trak.first("mdia"),
              let hdlr = mdia.first("hdlr"), let raw = hdlr.raw, raw.count >= 20,
              let handler = String(bytes: raw[16..<20], encoding: .ascii) else { return nil }
        return MP4ReferenceTrackModel.Kind.fromHandler(handler)
    }

    private static func rebuildTrack(
        _ trak: MP4BuilderNode,
        kind: MP4ReferenceTrackModel.Kind,
        reference: MP4ReferenceModel,
        videoSamples: [MP4ScannedVideoSample],
        audioChunks: [MP4ScannedAudioChunk],
        outputPayloadStart: Int64,
        keptTracks: inout [(kind: MP4ReferenceTrackModel.Kind, durationTimescale: Int64, timescale: Int)]
    ) throws -> MP4BuilderNode? {
        guard let model = reference.tracks.first(where: { $0.kind == kind }) else { return nil }
        guard let mdia = trak.first("mdia") else { return nil }

        if kind == .audio, audioChunks.isEmpty { return nil }

        let mdhd = mdia.first("mdhd")
        let tkhd = trak.first("tkhd")

        var durationTimescale: Int64 = 0
        var newStblChildren: [MP4BuilderNode] = []

        if kind == .video {
            let count = videoSamples.count
            durationTimescale = Int64(count) * Int64(model.sampleDelta)
            let offsets = videoSamples.map { outputPayloadStart + $0.payloadOffset }
            let sizes = videoSamples.map { Int($0.size) }
            let keyframes = videoSamples.enumerated().compactMap { $0.element.keyframe ? $0.offset + 1 : nil }

            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.stts(sampleCount: count, delta: model.sampleDelta)))
            if let stss = MP4Leaf.stss(sampleNumbers: keyframes) {
                newStblChildren.append(MP4BuilderNode(leafFrom: stss))
            }
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.stsc(entries: [(1, 1)])))
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.stsz(sampleSizes: sizes)))
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.chunkOffsets(offsets: offsets)))
        } else {
            let totalFrames = audioChunks.reduce(0) { $0 + $1.frameSizes.count }
            durationTimescale = Int64(totalFrames) * Int64(model.sampleDelta)
            var chunkOffsets: [Int64] = []
            var stscEntries: [(Int, Int)] = []
            var sizes: [Int] = []
            var chunkIndex = 1
            for chunk in audioChunks {
                chunkOffsets.append(outputPayloadStart + chunk.payloadOffset)
                if stscEntries.last?.1 != chunk.frameSizes.count {
                    stscEntries.append((chunkIndex, chunk.frameSizes.count))
                }
                chunkIndex += 1
                sizes.append(contentsOf: chunk.frameSizes)
            }
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.stts(sampleCount: totalFrames, delta: model.sampleDelta)))
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.stsc(entries: stscEntries)))
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.stsz(sampleSizes: sizes)))
            newStblChildren.append(MP4BuilderNode(leafFrom: MP4Leaf.chunkOffsets(offsets: chunkOffsets)))
        }

        guard let minf = mdia.first("minf"), let stbl = minf.first("stbl") else {
            throw MP4RepairError.rebuildFailed("reference track has no stbl")
        }
        let stsd = stbl.first("stsd")
        var rebuiltStblChildren: [MP4BuilderNode] = []
        if let stsd { rebuiltStblChildren.append(stsd) }
        rebuiltStblChildren.append(contentsOf: newStblChildren)

        let rebuiltStbl = MP4BuilderNode(composite: "stbl", children: rebuiltStblChildren)
        let rebuiltMinf = MP4BuilderNode(
            composite: "minf",
            children: (minf.children ?? []).filter { $0.type != "stbl" } + [rebuiltStbl]
        )
        let rebuiltMdia = MP4BuilderNode(
            composite: "mdia",
            children: (mdia.children ?? []).filter { $0.type != "minf" } + [rebuiltMinf]
        )
        if let mdhd {
            patchDuration(mdhd, duration: durationTimescale)
        }
        let rebuiltTrak = MP4BuilderNode(
            composite: "trak",
            children: (trak.children ?? []).filter { $0.type == "tkhd" } + [rebuiltMdia]
        )
        if let tkhd {
            patchDuration(tkhd, duration: movieDuration(durationTimescale, from: model.timescale, to: reference.mvhdTimescale))
        }

        keptTracks.append((kind, durationTimescale, model.timescale))
        return rebuiltTrak
    }

    private static func movieDuration(_ ticks: Int64, from: Int, to: Int) -> Int64 {
        let converted = (Double(ticks) * Double(to) / Double(from)).rounded()
        return converted < Double(Int64.max) ? Int64(converted) : Int64.max
    }

    private static func patchDuration(_ node: MP4BuilderNode, duration: Int64) {
        guard var raw = node.raw, raw.count > 8 else { return }
        let version = raw[8]
        let offset = version == 1 ? (node.type == "tkhd" ? 36 : 32) : (node.type == "tkhd" ? 28 : 24)
        if version == 1 {
            let bytes = MP4Endian.u64(duration)
            for (i, b) in bytes.enumerated() {
                let idx = offset + i
                if idx < raw.count { raw[idx] = b }
            }
        } else {
            let clamped = min(duration, 0xFFFF_FFFF)
            let bytes = MP4Endian.u32(clamped)
            for (i, b) in bytes.enumerated() {
                let idx = offset + i
                if idx < raw.count { raw[idx] = b }
            }
        }
        node.raw = raw
    }

    static func assembleOutput(
        ftyp: [UInt8]?,
        payloadStart: Int64,
        payloadLength: Int64,
        ranges: [Range<Int64>],
        reader: any RawBlockReader,
        moov: [UInt8],
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> SecureData {
        try Task.checkCancellation()
        let header = MP4Leaf.mdatHeader(payloadLength: payloadLength)
        let head = (ftyp ?? MP4Leaf.defaultFTYP()) + header
        let total = head.count + Int(payloadLength) + moov.count
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: total, alignment: 16)
        var transferred = false
        defer {
            if !transferred { SecureData(owning: buffer).wipe() }
        }
        buffer.copyBytes(from: head)
        var cursor = head.count
        for range in ranges {
            var pos = range.lowerBound
            while pos < range.upperBound {
                try Task.checkCancellation()
                let count = Int(min(1024 * 1024, range.upperBound - pos))
                let chunk = try await reader.read(at: payloadStart + pos, count: count)
                defer { chunk.wipe() }
                guard chunk.count == count, cursor <= total - count else {
                    throw MP4RepairError.rebuildFailed("short read while copying samples")
                }
                chunk.withUnsafeBytes { buffer[cursor..<(cursor + count)].copyBytes(from: $0) }
                cursor += count
                pos += Int64(count)
                progress?(Double(cursor - head.count) / Double(max(1, payloadLength)))
            }
        }
        guard cursor == total - moov.count else { throw MP4RepairError.rebuildFailed("invalid sample lengths") }
        buffer[cursor...].copyBytes(from: moov)
        transferred = true
        return SecureData(owning: buffer)
    }

    private static func node(from box: MP4MemBox, depth: Int) -> MP4BuilderNode {
        if depth < 4, compositeTypes.contains(box.type) {
            return MP4BuilderNode(composite: box.type, children: MP4MemBoxes.children(of: box).map { node(from: $0, depth: depth + 1) })
        }
        return MP4BuilderNode(leaf: box)
    }
}

extension MP4BuilderNode {
    convenience init(leafFrom raw: [UInt8]) {
        let type = String(bytes: raw[4..<8], encoding: .ascii) ?? "????"
        self.init(leaf: MP4MemBox(type: type, raw: raw))
    }
}
