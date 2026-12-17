import Foundation
import Testing
@testable import RecoverDEngine
@testable import RecoverDCore

/// Builds synthetic "webcam-style" MP4s: H.264 access units as 4-byte-length-prefixed NALs
/// interleaved with fixed-size audio frames, plus a fully described moov for the healthy
/// reference variant. Broken variants omit the moov (interrupted-recording signature).
struct MP4TestClip {

    struct VideoSample {
        let offset: Int64
        let size: Int64
        let keyframe: Bool
        let firstNalLength: Int64
    }

    struct AudioChunk {
        let offset: Int64
        let frames: Int
    }

    static func be32(_ v: Int64) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    static func u16be(_ v: Int) -> [UInt8] {
        [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        be32(Int64(8 + payload.count)) + Array(type.utf8) + payload
    }

    static func fullBox(_ type: String, _ rest: [UInt8]) -> [UInt8] {
        box(type, [0, 0, 0, 0] + rest)
    }

    static let ftyp: [UInt8] = {
        var f = be32(24) + Array("ftyp".utf8) + Array("isom".utf8) + be32(0)
        f += Array("isom".utf8) + Array("mp42".utf8)
        return f
    }()

    static let sps: [UInt8] = [0x67, 0x64, 0x00, 0x1F, 0xAC, 0xD9, 0x40, 0x50, 0x05, 0xBB, 0x01, 0x6C, 0x80]
    static let pps: [UInt8] = [0x68, 0xEA, 0x1F, 0x2E]
    static let sei: [UInt8] = [0x06, 0x05, 0x01, 0x00, 0x00, 0x03, 0x00, 0x01]
    static let idr: [UInt8] = [0x65] + [UInt8](repeating: 0x9C, count: 4095)
    /// Variable AAC frame sizes, modeled on a real C920 recording (818–828 B spread), each
    /// frame starting with a CPE sync element (0x21).
    static let audioSizePattern: [Int] = [825, 821, 818, 828, 823, 819]

    let groups: Int
    let videoPerChunk = 30
    let audioFramesPerChunk = 43

    private(set) var videoSamples: [VideoSample] = []
    private(set) var audioChunks: [AudioChunk] = []
    private(set) var audioFrameSizes: [Int] = []
    private(set) var payload: [UInt8] = []

    var videoFrameCount: Int { groups * videoPerChunk }
    var audioFrameCount: Int { groups * audioFramesPerChunk }
    var payloadLength: Int64 { Int64(payload.count) }

    init(groups: Int) {
        self.groups = groups
        build()
    }

    private mutating func build() {
        var data: [UInt8] = []
        func appendAU(_ nals: [[UInt8]]) {
            for nal in nals { data += Self.be32(Int64(nal.count)) + nal }
        }
        for _ in 0..<groups {
            appendAU([Self.sps, Self.pps, Self.sei, Self.idr])
            let keyframeSize = 4 + Self.sps.count + 4 + Self.pps.count
                + 4 + Self.sei.count + 4 + Self.idr.count
            videoSamples.append(VideoSample(offset: Int64(data.count - keyframeSize),
                                            size: Int64(keyframeSize),
                                            keyframe: true,
                                            firstNalLength: Int64(Self.sps.count)))
            for i in 1..<videoPerChunk {
                let p: [UInt8] = [0x41] + [UInt8](repeating: 0x77, count: 250 + i % 7)
                let before = data.count
                appendAU([p])
                videoSamples.append(VideoSample(offset: Int64(before),
                                                size: Int64(data.count - before),
                                                keyframe: false,
                                                firstNalLength: Int64(p.count)))
            }
            audioChunks.append(AudioChunk(offset: Int64(data.count),
                                           frames: audioFramesPerChunk))
            for _ in 0..<audioFramesPerChunk {
                let size = Self.audioSizePattern[audioFrameSizes.count % Self.audioSizePattern.count]
                data += [0x21] + [UInt8](repeating: 0xAB, count: size - 1)
                audioFrameSizes.append(size)
            }
        }
        payload = data
    }

    func brokenFile(mdatSizeField: Int64? = nil, trailingGarbage: Int = 0) -> [UInt8] {
        var sizeField = Int64(8 + payload.count)
        if let declared = mdatSizeField {
            sizeField = declared
        } else if trailingGarbage > 0 {
            sizeField = Int64(8 + payload.count + trailingGarbage)
        }
        var bytes = Self.ftyp + Self.be32(sizeField) + Array("mdat".utf8) + payload
        if trailingGarbage > 0 {
            bytes += [UInt8](repeating: 0xFF, count: trailingGarbage)
        }
        return bytes
    }

    func referenceFile(spsInAVCC: [UInt8] = MP4TestClip.sps, includeAudio: Bool = true,
                       moovFirst: Bool = false, duplicateVideoTrak: Bool = false) -> [UInt8] {
        let mdatHeader = Self.be32(Int64(8 + payload.count)) + Array("mdat".utf8)
        let payloadStart = Int64(Self.ftyp.count + 8)
        let moov = moovBox(spsInAVCC: spsInAVCC, includeAudio: includeAudio,
                           payloadStart: payloadStart, duplicateVideoTrak: duplicateVideoTrak)
        if moovFirst {
            return Self.ftyp + moov + mdatHeader + payload
        }
        return Self.ftyp + mdatHeader + payload + moov
    }

    private func moovBox(spsInAVCC: [UInt8], includeAudio: Bool, payloadStart: Int64,
                         duplicateVideoTrak: Bool) -> [UInt8] {
        let matrix: [UInt8] = Self.be32(0x00010000) + Self.be32(0) + Self.be32(0)
            + Self.be32(0) + Self.be32(0x00010000) + Self.be32(0)
            + Self.be32(0) + Self.be32(0) + Self.be32(0x40000000)
        let videoDuration = Int64(videoFrameCount * 100)
        let audioDuration = Int64(audioFrameCount * 1024)

        var traks: [[UInt8]] = []
        if includeAudio {
            traks.append(audioTrak(duration: audioDuration, matrix: matrix, payloadStart: payloadStart))
        }
        let video = videoTrak(spsInAVCC: spsInAVCC, duration: videoDuration,
                              matrix: matrix, payloadStart: payloadStart)
        traks.append(video)
        if duplicateVideoTrak {
            traks.append(video)
        }

        var mvhdBody = Self.be32(0) + Self.be32(0) + Self.be32(1000) + Self.be32(3000)
        mvhdBody += Self.be32(0x00010000) + [0x01, 0x00] + [0x00, 0x00] + Self.be32(0)
        mvhdBody += matrix + [UInt8](repeating: 0, count: 24)
        mvhdBody += Self.be32(Int64(traks.count + 1))

        var moovBody: [[UInt8]] = [Self.fullBox("mvhd", mvhdBody)]
        moovBody += traks
        return Self.box("moov", moovBody.flatMap { $0 })
    }

    private func videoTrak(spsInAVCC: [UInt8], duration: Int64, matrix: [UInt8],
                           payloadStart: Int64) -> [UInt8] {
        var tkhdBody = [0x00, 0x00, 0x00, 0x07] + Self.be32(0) + Self.be32(0)
        tkhdBody += Self.be32(1) + Self.be32(0) + Self.be32(duration)
        tkhdBody += [UInt8](repeating: 0, count: 8) + Self.u16be(0) + Self.u16be(0) + [0x00, 0x00]
        tkhdBody += matrix + Self.be32(1920 << 16) + Self.be32(1080 << 16)
        let tkhd = Self.box("tkhd", tkhdBody)

        var mdhdBody = Self.be32(0) + Self.be32(0) + Self.be32(3000) + Self.be32(duration)
        mdhdBody += Self.u16be(0x55C4) + [0x00, 0x00]
        let mdhd = Self.fullBox("mdhd", mdhdBody)

        var hdlrBody = Self.be32(0) + Array("vide".utf8)
        hdlrBody += [UInt8](repeating: 0, count: 12) + Array("Video\0".utf8)
        let hdlr = Self.fullBox("hdlr", hdlrBody)

        var avcCBody: [UInt8] = [0x01, 0x64, 0x00, 0x1F, 0xFF, 0xE1]
        avcCBody += Self.u16be(spsInAVCC.count) + spsInAVCC
        avcCBody += [0x01] + Self.u16be(Self.pps.count) + Self.pps
        let avcC = Self.box("avcC", avcCBody)

        var avc1Body: [UInt8] = [UInt8](repeating: 0, count: 6) + Self.u16be(1) + Self.u16be(0)
        avc1Body += [UInt8](repeating: 0, count: 12)
        avc1Body += Self.u16be(1920) + Self.u16be(1080)
        avc1Body += Self.be32(0x00480000) + Self.be32(0x00480000) + Self.be32(0)
        avc1Body += Self.u16be(1) + [UInt8](repeating: 0, count: 32)
        avc1Body += Self.u16be(24) + [0xFF, 0xFF]
        let avc1 = Self.box("avc1", avc1Body + avcC)

        let sttsBody = Self.be32(1) + Self.be32(Int64(videoFrameCount)) + Self.be32(100)
        let stts = Self.fullBox("stts", sttsBody)

        var stssBody = Self.be32(Int64(groups)) + Self.be32(1)
        for g in 1..<groups { stssBody += Self.be32(Int64(g * videoPerChunk + 1)) }
        let stss = Self.fullBox("stss", stssBody)

        let stscBody = Self.be32(1) + Self.be32(1) + Self.be32(Int64(videoPerChunk)) + Self.be32(1)
        let stsc = Self.fullBox("stsc", stscBody)

        var stszBody = Self.be32(0) + Self.be32(Int64(videoFrameCount))
        for s in videoSamples { stszBody += Self.be32(s.size) }
        let stsz = Self.fullBox("stsz", stszBody)

        var stcoBody = Self.be32(Int64(groups))
        for s in videoSamples { stcoBody += Self.be32(payloadStart + s.offset) }
        let stco = Self.fullBox("stco", stcoBody)

        let stblChildren: [[UInt8]] = [Self.fullBox("stsd", Self.be32(1) + avc1),
                                       stts, stss, stsc, stsz, stco]
        var minfChildren: [[UInt8]] = [
            Self.fullBox("vmhd", Self.be32(1) + Self.u16be(0) + [UInt8](repeating: 0, count: 6)),
            Self.box("dinf", Self.fullBox("dref", Self.be32(1) + Self.fullBox("url ", [0x00, 0x00, 0x00, 0x01])))
        ]
        minfChildren.append(Self.box("stbl", stblChildren.flatMap { $0 }))

        let mdiaChildren: [[UInt8]] = [mdhd, hdlr, Self.box("minf", minfChildren.flatMap { $0 })]
        return Self.box("trak", tkhd + Self.box("mdia", mdiaChildren.flatMap { $0 }))
    }

    private func audioTrak(duration: Int64, matrix: [UInt8], payloadStart: Int64) -> [UInt8] {
        var tkhdBody = [0x00, 0x00, 0x00, 0x07] + Self.be32(0) + Self.be32(0)
        tkhdBody += Self.be32(2) + Self.be32(0) + Self.be32(duration)
        tkhdBody += [UInt8](repeating: 0, count: 8) + Self.u16be(0) + Self.u16be(0) + [0x01, 0x00]
        tkhdBody += matrix + Self.be32(0) + Self.be32(0)
        let tkhd = Self.box("tkhd", tkhdBody)

        var mdhdBody = Self.be32(0) + Self.be32(0) + Self.be32(44100) + Self.be32(duration)
        mdhdBody += Self.u16be(0x55C4) + [0x00, 0x00]
        let mdhd = Self.fullBox("mdhd", mdhdBody)

        var hdlrBody = Self.be32(0) + Array("soun".utf8)
        hdlrBody += [UInt8](repeating: 0, count: 12) + Array("Sound\0".utf8)
        let hdlr = Self.fullBox("hdlr", hdlrBody)

        var mp4aBody: [UInt8] = [UInt8](repeating: 0, count: 6) + Self.u16be(1)
        mp4aBody += [UInt8](repeating: 0, count: 8)
        mp4aBody += Self.u16be(2) + Self.u16be(16) + Self.u16be(0) + Self.u16be(0)
        mp4aBody += Self.be32(44100 << 16)
        let esds = Self.fullBox("esds", [0x03, 0x19, 0x00, 0x00, 0x00, 0x04, 0x11, 0x40, 0x15, 0x00])
        let mp4a = Self.box("mp4a", mp4aBody + esds)

        let sttsBody = Self.be32(1) + Self.be32(Int64(audioFrameCount)) + Self.be32(1024)
        let stts = Self.fullBox("stts", sttsBody)

        let stscBody = Self.be32(1) + Self.be32(1) + Self.be32(Int64(audioFramesPerChunk)) + Self.be32(1)
        let stsc = Self.fullBox("stsc", stscBody)

        var astszBody = Self.be32(0) + Self.be32(Int64(audioFrameCount))
        for s in audioFrameSizes { astszBody += Self.be32(Int64(s)) }
        let stsz = Self.fullBox("stsz", astszBody)

        var stcoBody = Self.be32(Int64(groups))
        for c in audioChunks { stcoBody += Self.be32(payloadStart + c.offset) }
        let stco = Self.fullBox("stco", stcoBody)

        let stblChildren: [[UInt8]] = [Self.fullBox("stsd", Self.be32(1) + mp4a), stts, stsc, stsz, stco]
        var minfChildren: [[UInt8]] = [
            Self.fullBox("smhd", Self.be32(0) + Self.u16be(0) + [0x00, 0x00]),
            Self.box("dinf", Self.fullBox("dref", Self.be32(1) + Self.fullBox("url ", [0x00, 0x00, 0x00, 0x01])))
        ]
        minfChildren.append(Self.box("stbl", stblChildren.flatMap { $0 }))

        let mdiaChildren: [[UInt8]] = [mdhd, hdlr, Self.box("minf", minfChildren.flatMap { $0 })]
        return Self.box("trak", tkhd + Self.box("mdia", mdiaChildren.flatMap { $0 }))
    }
}
