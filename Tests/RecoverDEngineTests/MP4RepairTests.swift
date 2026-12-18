import Foundation
import Testing
@testable import RecoverDEngine
@testable import RecoverDCore

@Suite("MP4 repair")
struct MP4RepairTests {

    private func outputBoxes(_ bytes: [UInt8]) -> [MP4MemBox] {
        var result: [MP4MemBox] = []
        var pos = 0
        while pos + 8 <= bytes.count {
            guard let size32 = MP4Endian.u32BE(bytes, pos), size32 >= 8,
                  pos + Int(size32) <= bytes.count,
                  let type = String(bytes: bytes[(pos + 4)..<(pos + 8)], encoding: .ascii) else { break }
            result.append(MP4MemBox(type: type, raw: Array(bytes[pos..<(pos + Int(size32))])))
            pos += Int(size32)
        }
        return result
    }

    private func child(_ type: String, _ boxes: [MP4MemBox]) -> MP4MemBox? {
        MP4MemBoxes.first(type, in: boxes)
    }

    private func u32(_ box: MP4MemBox, _ offset: Int) -> Int64 {
        MP4Endian.u32BE(box.raw, offset) ?? -1
    }

    private func traks(in moov: MP4MemBox) -> [MP4MemBox] {
        MP4MemBoxes.children(of: moov).filter { $0.type == "trak" }
    }

    private func handler(_ trak: MP4MemBox) -> String? {
        guard let mdia = MP4MemBoxes.first("mdia", in: MP4MemBoxes.children(of: trak)),
              let hdlr = MP4MemBoxes.first("hdlr", in: MP4MemBoxes.children(of: mdia)),
              hdlr.raw.count >= 20 else { return nil }
        return String(bytes: hdlr.raw[16..<20], encoding: .ascii)
    }

    private func stbl(of trak: MP4MemBox) -> [MP4MemBox]? {
        guard let mdia = MP4MemBoxes.first("mdia", in: MP4MemBoxes.children(of: trak)),
              let minf = MP4MemBoxes.first("minf", in: MP4MemBoxes.children(of: mdia)),
              let stbl = MP4MemBoxes.first("stbl", in: MP4MemBoxes.children(of: minf)) else { return nil }
        return MP4MemBoxes.children(of: stbl)
    }

    @Test("Repairs a moov-less webcam MP4 with interleaved audio from a matching reference")
    func repairHappyPath() async throws {
        let clip = MP4TestClip(groups: 3)
        let brokenBytes = clip.brokenFile()
        let referenceBytes = clip.referenceFile()

        var deviceBytes = [UInt8](repeating: 0, count: 100_000)
        deviceBytes += brokenBytes
        deviceBytes += [UInt8](repeating: 0, count: 100)
        let brokenOffset = Int64(100_000)

        let device = InMemoryBlockReader(deviceBytes)
        let reference = InMemoryBlockReader(referenceBytes)

        let (data, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: brokenOffset, size: Int64(brokenBytes.count)),
            brokenReader: device,
            reference: MP4RepairSource(offset: 0, size: Int64(referenceBytes.count)),
            referenceReader: reference
        )

        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.videoKeyframes == clip.groups)
        #expect(report.audioFrames == clip.audioFrameCount)
        #expect(report.audioRecovered)
        #expect(report.codecParametersMatch)
        #expect(report.scanCompletedFully)
        #expect(report.notes.allSatisfy { !$0.contains("stopped early") && !$0.contains("skipped") })
        #expect(abs(report.videoDurationSeconds - 3.0) < 0.001)

        let bytes = data.withUnsafeBytes { Array($0) }
        data.wipe()
        let boxes = outputBoxes(bytes)
        #expect(boxes.map(\.type) == ["ftyp", "mdat", "moov"])

        let payloadStart = Int64(MP4TestClip.ftyp.count + 8)
        #expect(u32(boxes[1], 0) == 8 + clip.payloadLength)

        let moov = try #require(child("moov", boxes))
        let allTraks = traks(in: moov)
        #expect(allTraks.count == 2)

        let videoTrak = try #require(allTraks.first { handler($0) == "vide" })
        let stblChildren = try #require(stbl(of: videoTrak))

        let stsz = try #require(child("stsz", stblChildren))
        #expect(u32(stsz, 12) == 0)
        #expect(u32(stsz, 16) == Int64(clip.videoFrameCount))
        for (i, sample) in clip.videoSamples.enumerated() {
            #expect(MP4Endian.u32BE(stsz.raw, 20 + i * 4) == sample.size, "video sample size \(i)")
        }

        let stco = try #require(child("stco", stblChildren))
        #expect(u32(stco, 12) == Int64(clip.videoFrameCount))
        for (i, sample) in clip.videoSamples.enumerated() {
            let abs = MP4Endian.u32BE(stco.raw, 16 + i * 4) ?? -1
            #expect(abs == payloadStart + sample.offset, "video stco offset \(i)")
            let rel = Int(abs)
            #expect(MP4Endian.u32BE(bytes, rel) == sample.firstNalLength, "frame length at offset \(i)")
        }

        let stss = try #require(child("stss", stblChildren))
        #expect(u32(stss, 12) == Int64(clip.groups))
        #expect(u32(stss, 16) == 1)

        let stts = try #require(child("stts", stblChildren))
        #expect(u32(stts, 12) == 1)
        #expect(u32(stts, 16) == Int64(clip.videoFrameCount))
        #expect(u32(stts, 20) == 100)

        let audioTrak = try #require(allTraks.first { handler($0) == "soun" })
        let aStbl = try #require(stbl(of: audioTrak))

        let aStco = try #require(child("stco", aStbl))
        #expect(u32(aStco, 12) == Int64(clip.groups))
        for (i, chunk) in clip.audioChunks.enumerated() {
            #expect(MP4Endian.u32BE(aStco.raw, 16 + i * 4) == payloadStart + chunk.offset)
        }
        let aStsc = try #require(child("stsc", aStbl))
        #expect(u32(aStsc, 12) == 1)
        #expect(u32(aStsc, 20) == Int64(clip.audioFramesPerChunk))

        let aStsz = try #require(child("stsz", aStbl))
        #expect(u32(aStsz, 12) == 0)
        #expect(u32(aStsz, 16) == Int64(clip.audioFrameCount))
        for (i, size) in clip.audioFrameSizes.enumerated() {
            #expect(MP4Endian.u32BE(aStsz.raw, 20 + i * 4) == Int64(size), "audio frame size \(i)")
        }

        let mvhd = try #require(child("mvhd", MP4MemBoxes.children(of: moov)))
        #expect(MP4Endian.u32BE(mvhd.raw, 20) == 1000)
        #expect(MP4Endian.u32BE(mvhd.raw, 24) == 3000)
    }

    @Test("Tolerates a garbage mdat size field (interrupted-write signature)")
    func repairGarbageMdatSize() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile(mdatSizeField: 0x7FFF_F000)
        let reference = clip.referenceFile()

        let (_, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.audioFrames == clip.audioFrameCount)
        #expect(report.scanCompletedFully)
    }

    @Test("Tolerates a zero mdat size field (run-to-EOF)")
    func repairZeroMdatSize() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile(mdatSizeField: 0)
        let reference = clip.referenceFile()

        let (_, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.audioRecovered)
    }

    @Test("Drops unreadable trailing bytes and reports partial coverage")
    func repairTrailingGarbage() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile(trailingGarbage: 8192)
        let reference = clip.referenceFile()

        let (data, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.audioFrames >= clip.audioFramesPerChunk)
        #expect(!report.scanCompletedFully)
        #expect(!report.notes.isEmpty)
        #expect(report.mediaBytesRecovered < report.mediaBytesScanned)

        let bytes = data.withUnsafeBytes { Array($0) }
        data.wipe()
        let mdat = try #require(outputBoxes(bytes).first { $0.type == "mdat" })
        let outputMdatSize = try #require(MP4Endian.u32BE(mdat.raw, 0))
        #expect(outputMdatSize < 8 + clip.payloadLength)
    }

    @Test("Ignores padding bytes after the mdat box (carve overshoot)")
    func repairIgnoresPostMDatPadding() async throws {
        let clip = MP4TestClip(groups: 2)
        var broken = clip.brokenFile()
        broken += (0..<4096).map { UInt8($0 & 0xFF) }
        let reference = clip.referenceFile()

        let (data, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.audioFrames == clip.audioFrameCount)
        #expect(report.scanCompletedFully)

        let bytes = data.withUnsafeBytes { Array($0) }
        data.wipe()
        let mdat = try #require(outputBoxes(bytes).first { $0.type == "mdat" })
        #expect(MP4Endian.u32BE(mdat.raw, 0) == 8 + clip.payloadLength)
    }

    @Test("Recovers video-only when the reference has no audio track")
    func repairVideoOnlyReference() async throws {
        let clip = MP4TestClip(groups: 3)
        let broken = clip.brokenFile()
        let reference = clip.referenceFile(includeAudio: false)

        let (data, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        // With the resync path, the audio regions are skipped and ALL video survives; the
        // trailing audio chunk (no video after it) is an honest early stop.
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.mediaBytesRecovered == clip.videoSamples.reduce(Int64(0)) { $0 + $1.size })
        let media = try #require(outputBoxes(data.withUnsafeBytes { Array($0) }).first { $0.type == "mdat" })
        let expected = clip.videoSamples.flatMap { clip.payload[Int($0.offset)..<Int($0.offset + $0.size)] }
        #expect(media.raw.dropFirst(8).elementsEqual(expected))
        #expect(!report.audioRecovered)
        #expect(!report.scanCompletedFully)
        #expect(report.notes.contains { $0.contains("skipped") })

        let bytes = data.withUnsafeBytes { Array($0) }
        data.wipe()
        let moov = try #require(outputBoxes(bytes).first { $0.type == "moov" })
        #expect(traks(in: moov).count == 1)
        #expect(handler(traks(in: moov)[0]) == "vide")
    }

    @Test("Accepts a moov-first reference layout")
    func repairMoovFirstReference() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile()
        let reference = clip.referenceFile(moovFirst: true)

        let (_, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(report.audioRecovered)
    }

    @Test("Flags an SPS mismatch between the broken file and the reference")
    func repairSPSMismatch() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile()
        let wrongSPS: [UInt8] = [0x67, 0x64, 0x00, 0x20, 0x0A, 0x0B, 0x0C, 0x0D]
        let reference = clip.referenceFile(spsInAVCC: wrongSPS)

        let (_, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)
        #expect(!report.codecParametersMatch)
        #expect(report.notes.contains { $0.contains("SPS mismatch") })
    }

    @Test("Rejects media data that is not parseable as H.264")
    func repairRejectsGarbage() async throws {
        let clip = MP4TestClip(groups: 2)
        let reference = clip.referenceFile()

        var broken = clip.brokenFile(mdatSizeField: 0)
        let mdatType = Array("mdat".utf8)
        var mdatIndex: Int? = nil
        for i in 0...(broken.count - mdatType.count) where Array(broken[i..<i + mdatType.count]) == mdatType {
            mdatIndex = i
            break
        }
        if let idx = mdatIndex {
            for i in (idx + 4)..<broken.count {
                broken[i] = UInt8((i * 89 + 43) & 0xFF)
            }
        }

        await #expect(throws: MP4RepairError.self) {
            _ = try await MP4Repairer().repair(
                broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
                brokenReader: InMemoryBlockReader(broken),
                reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
                referenceReader: InMemoryBlockReader(reference)
            )
        }
    }

    @Test("Rejects a reference without a moov box")
    func repairRejectsMoovlessReference() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile()
        let fakeReference = clip.brokenFile()

        await #expect(throws: MP4RepairError.self) {
            _ = try await MP4Repairer().repair(
                broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
                brokenReader: InMemoryBlockReader(broken),
                reference: MP4RepairSource(offset: 0, size: Int64(fakeReference.count)),
                referenceReader: InMemoryBlockReader(fakeReference)
            )
        }
    }

    @Test("Rejects a broken file with no mdat")
    func repairRejectsNoMdat() async throws {
        let clip = MP4TestClip(groups: 2)
        let reference = clip.referenceFile()
        let noMdat = MP4TestClip.ftyp + MP4TestClip.fullBox("free", Array("nothing here".utf8))

        await #expect(throws: MP4RepairError.self) {
            _ = try await MP4Repairer().repair(
                broken: MP4RepairSource(offset: 0, size: Int64(noMdat.count)),
                brokenReader: InMemoryBlockReader(noMdat),
                reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
                referenceReader: InMemoryBlockReader(reference)
            )
        }
    }

    @Test("Emits one track per kind when the reference duplicates a track")
    func repairDropsDuplicateReferenceTracks() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile()
        let reference = clip.referenceFile(duplicateVideoTrak: true)

        let (data, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference)
        )
        #expect(report.videoFrames == clip.videoFrameCount)

        let bytes = data.withUnsafeBytes { Array($0) }
        data.wipe()
        let moov = try #require(outputBoxes(bytes).first { $0.type == "moov" })
        let allTraks = traks(in: moov)
        #expect(allTraks.count == 2)
        #expect(allTraks.filter { handler($0) == "vide" }.count == 1)
        #expect(allTraks.filter { handler($0) == "soun" }.count == 1)
    }

    @Test("Reports scanning and building progress")
    func repairReportsProgress() async throws {
        let clip = MP4TestClip(groups: 2)
        let broken = clip.brokenFile()
        let reference = clip.referenceFile()

        let phases = ProgressRecorder()
        _ = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(broken.count)),
            brokenReader: InMemoryBlockReader(broken),
            reference: MP4RepairSource(offset: 0, size: Int64(reference.count)),
            referenceReader: InMemoryBlockReader(reference),
            progress: { p in phases.record(p) }
        )
        #expect(phases.sawPhase(.scanning))
        #expect(phases.sawPhase(.building))
    }
}

final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MP4RepairProgress] = []

    func record(_ p: MP4RepairProgress) {
        lock.lock()
        items.append(p)
        lock.unlock()
    }

    func sawPhase(_ phase: MP4RepairPhase) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return items.contains { $0.phase == phase }
    }
}

extension MP4RepairTests {
    @Test func repairsShortPrefixWithTrackAndMovieTimescales() async throws {
        let clip = MP4TestClip(groups: 1)
        let end = MP4TestClip.ftyp.count + 8 + Int(clip.videoSamples[5].offset)
        let broken = Array(clip.brokenFile().prefix(end))
        let reference = clip.referenceFile(includeAudio: false)
        let (data, report) = try await MP4Repairer().repair(
            broken: .init(offset: 0, size: Int64(end)), brokenReader: InMemoryBlockReader(broken),
            reference: .init(offset: 0, size: Int64(reference.count)), referenceReader: InMemoryBlockReader(reference)
        )
        defer { data.wipe() }
        #expect(report.videoFrames == 5)
        let boxes = outputBoxes(data.withUnsafeBytes { Array($0) })
        let moov = try #require(child("moov", boxes))
        let trak = try #require(traks(in: moov).first)
        let trackHeader = try #require(child("tkhd", MP4MemBoxes.children(of: trak)))
        let media = try #require(child("mdia", MP4MemBoxes.children(of: trak)))
        let mediaHeader = try #require(child("mdhd", MP4MemBoxes.children(of: media)))
        #expect(u32(trackHeader, 28) == 167)
        #expect(u32(mediaHeader, 24) == 500)
    }

    @Test func largeMediaSizeIncludesExtendedHeader() {
        let length: Int64 = 4_294_967_296
        let header = MP4Leaf.mdatHeader(payloadLength: length)
        #expect(header.count == 16)
        #expect(MP4Endian.u64BE(header, 8) == length + 16)
    }
}
