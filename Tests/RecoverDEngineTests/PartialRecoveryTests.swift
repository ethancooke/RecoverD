import Foundation
import Testing
@testable import RecoverDEngine
@testable import RecoverDCore

struct PartialRecoveryTests {
    func scan(_ bytes: [UInt8], mode: ScanMode = .deep) async -> ScanResult {
        let device = DeviceInfo(id: DeviceID("synthetic"), displayName: "Test", bsdName: "", devicePath: "",
                                rawPath: "", totalSize: Int64(bytes.count), blockSize: 512,
                                isRemovable: true, isExternal: true)
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: mode, reader: InMemoryBlockReader(bytes))
        for await progress in await engine.subscribeProgress() {
            if [.complete, .failed, .cancelled].contains(progress.phase) { break }
        }
        let result = await engine.snapshot()
        await engine.clear()
        return result
    }

    @Test func partialJPEGStopsAtNextPhoto() async throws {
        let jpeg = JPEGWalkerTests.baseJPEG
        let cut = Array(jpeg.dropLast(2))
        let input = cut + jpeg
        let result = await scan(input)
        let first = try #require(result.files.first { $0.byteOffset == 0 })
        let second = try #require(result.files.first { $0.byteOffset == cut.count })
        #expect(first.size == cut.count)
        #expect(first.isLowConfidence)
        #expect(second.size == jpeg.count)
        #expect(!second.isLowConfidence)
        let completeEnd = try await JPEGSegmentWalker.walkEnd(
            start: 0, limit: Int64(input.count), reader: InMemoryBlockReader(input)
        )
        #expect(completeEnd == nil)
    }

    @Test func missingMovieIndexDoesNotBorrowFromNextClip() async throws {
        let clip = MP4TestClip(groups: 1)
        let first = clip.brokenFile()
        let second = clip.referenceFile()
        let result = await scan(first + second)
        let broken = try #require(result.files.first { $0.byteOffset == 0 })
        #expect(broken.size == first.count)
        #expect(broken.isRepairable)
        let intact = try #require(result.files.first { $0.byteOffset == first.count })
        #expect(intact.size == second.count)
        #expect(!intact.isRepairable)
        #expect(!intact.isLowConfidence)
    }

    @Test func truncatedIndexAndEmptyMovie() async throws {
        let clip = MP4TestClip(groups: 1)
        let result = await scan(Array(clip.referenceFile().dropLast(16)))
        let broken = try #require(result.files.first { $0.byteOffset == 0 })
        #expect(broken.isRepairable)
        #expect(broken.size == clip.brokenFile().count)
        let empty = await scan(MP4TestClip.ftyp + [UInt8](repeating: 0, count: 1024))
        #expect(!empty.files.contains { $0.isRepairable })
    }

    @Test func corruptFilesystemStillAllowsDeepScan() async {
        var disk = [UInt8](repeating: 0, count: 512)
        disk.replaceSubrange(3..<11, with: "EXFAT   ".utf8)
        disk += MP4TestClip(groups: 1).brokenFile()
        let deep = await scan(disk)
        #expect(deep.errors.contains { $0.code == "filesystem" })
        #expect(deep.files.contains { $0.byteOffset == 512 && $0.isRepairable })
        let quick = await scan(disk, mode: .quick)
        #expect(quick.errors.contains { $0.code == "scan" })
        #expect(quick.files.isEmpty)
    }

    private func words(_ values: [Int]) -> [UInt8] {
        values.flatMap { n in (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
    }

    private func chunk(_ tag: String, _ body: [UInt8]) -> [UInt8] {
        var bytes = Array(tag.utf8) + words([body.count]) + body
        if body.count % 2 == 1 { bytes.append(0) }
        return bytes
    }

    private func avi(_ frames: [UInt8], codec: String = "MJPG") -> [UInt8] {
        let header = Array(("vids" + codec).utf8) + words([0, 0, 0, 1, 12, 0, 3, 0, 0, 0, 0, 0])
        let bitmap = words([40, 8, 8, 0x0018_0001]) + Array(codec.utf8) + words([0, 0, 0, 0, 0])
        let stream = Array("strl".utf8) + chunk("strh", header) + chunk("strf", bitmap)
        let headers = chunk("LIST", Array("hdrl".utf8) + chunk("LIST", stream))
        let movie = chunk("LIST", Array("movi".utf8) + frames)
        return chunk("RIFF", Array("AVI ".utf8) + headers + movie)
    }

    @Test func salvageOnlyCompleteMotionJPEGFrames() async throws {
        let frame = chunk("00dc", JPEGWalkerTests.baseJPEG)
        let audio = chunk("01wb", [8, 9, 10])
        let bytes = Array(avi(frame + audio + frame + frame).dropLast(12))
        let result = await scan(bytes)
        let file = try #require(result.files.first { $0.byteOffset == 0 })
        #expect(file.isLowConfidence)
        #expect(file.size == bytes.count + 12 - frame.count)
        let (data, count) = try await AVIRecovery.salvage(.init(file: file, source: InMemoryBlockReader(bytes)))
        defer { data.wipe() }
        #expect(count == 2)
        let output = data.withUnsafeBytes { Data($0) }
        #expect(output.suffix(40).starts(with: "idx1".utf8))
        #expect(output.range(of: Data("01wb".utf8)) == nil)
        let again = await scan(Array(output))
        #expect(again.files.contains { $0.byteOffset == 0 && $0.size == output.count && !$0.isLowConfidence })
    }

    @Test func rejectsOtherCodecsAndIncompleteJPEGs() async throws {
        let frame = chunk("00dc", JPEGWalkerTests.baseJPEG)
        for bytes in [avi(frame, codec: "XVID"), avi(chunk("00dc", Array(JPEGWalkerTests.baseJPEG.dropLast(2))))] {
            let result = await scan(bytes)
            let file = try #require(result.files.first { $0.byteOffset == 0 })
            await #expect(throws: RecoverDError.self) {
                _ = try await AVIRecovery.salvage(.init(file: file, source: InMemoryBlockReader(bytes)))
            }
        }
    }

    @Test func followsAVIXButStopsAtNextAVI() async throws {
        let movie = avi(chunk("00dc", JPEGWalkerTests.baseJPEG))
        let extra = chunk("RIFF", Array("AVIX".utf8) + chunk("LIST", Array("movi".utf8)))
        let result = await scan(movie + extra + movie)
        let file = try #require(result.files.first { $0.byteOffset == 0 })
        #expect(file.size == movie.count + extra.count)
    }
}

extension PartialRecoveryTests {
    @Test func rejectsOptionalSignatureDecoys() async {
        var disk = [UInt8](repeating: 0, count: 4096)
        for (index, marker) in ["FUJIFILM", "FOVb", "GIF8", "PK\u{03}\u{04}", "ID3\u{04}", "fLaC", "OggS", "II*\0\u{08}\0\0\0\u{01}"].enumerated() {
            let pos = index * 512
            disk.replaceSubrange(pos..<(pos + marker.utf8.count), with: marker.utf8)
        }
        let result = await scan(disk)
        #expect(result.files.isEmpty)
        #expect(result.errors.isEmpty)
    }

    @Test func embeddedFramesRemainAvailableWithoutCrowdingDefaultResults() async throws {
        let frame = chunk("00dc", JPEGWalkerTests.baseJPEG)
        let result = await scan(avi(frame + frame))
        let visible = try await FileListing().filtered(in: result.files)
        #expect(visible.matches.map(\.fileType) == [.video])
        #expect(visible.uncertain == 2)
        var listing = FileListing()
        listing.quality = .uncertain
        let frames = try await listing.results(in: result.files)
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.signatureMatch == "Embedded JPEG" })
    }
}
