import Foundation
import RecoverDCore
import Testing
@testable import RecoverDEngine

struct AudioCarverTests {
    private func carve(_ ext: String, _ media: [UInt8], tail: [UInt8] = []) async throws -> AudioCarver.Match? {
        let source = InMemoryBlockReader([0, 0, 0] + media + tail)
        return try await AudioCarver.resolve(extension: ext, start: 3, cap: Int64(media.count + tail.count), reader: source)
    }

    private func mp3Frame(padding: Bool = false) -> [UInt8] {
        [0xff, 0xfb, padding ? 0x92 : 0x90, 0x64] + [UInt8](repeating: 0, count: padding ? 414 : 413)
    }

    @Test func untaggedLayerIIIWalksFramesAndChecksSync() async throws {
        let bytes = mp3Frame() + mp3Frame(padding: true) + mp3Frame()
        #expect(bytes.withUnsafeBytes { AudioCarver.isMP3Header($0, at: 0) })
        let intact = try await carve("mp3", bytes, tail: [UInt8](repeating: 123, count: 512))
        #expect(intact?.size == Int64(bytes.count))
        #expect(intact?.complete == true)
        let torn = try await carve("mp3", bytes + mp3Frame().prefix(50))
        #expect(torn?.size == Int64(bytes.count))
        #expect(torn?.complete == false)
        var noise = bytes
        noise[417] = 0
        #expect(!noise.withUnsafeBytes { AudioCarver.isMP3Header($0, at: 0) })
        #expect(try await carve("mp3", noise) == nil)
    }

    @Test func id3RequiresAudioAndPreservesTrailingTag() async throws {
        let header: [UInt8] = [73, 68, 51, 4, 0, 0, 0, 0, 1, 0]
        let id3 = header + [UInt8](repeating: 0, count: 128)
        let end = Array("TAG".utf8) + [UInt8](repeating: 0, count: 125)
        let tagged = id3 + mp3Frame() + mp3Frame() + end
        let result = try await carve("mp3", tagged, tail: [1, 2, 3])
        #expect(result?.size == Int64(tagged.count))
        #expect(try await carve("mp3", id3) == nil)
        var invalid = tagged
        invalid[9] |= 128
        #expect(try await carve("mp3", invalid) == nil)
    }

    private func page(_ flags: UInt8, _ index: UInt8, stream: UInt8 = 1) -> [UInt8] {
        var bytes: [UInt8] = [79, 103, 103, 83, 0, flags, 0, 0, 0, 0, 0, 0, 0, 0, stream, 0, 0, 0,
                              index, 0, 0, 0, 0, 0, 0, 0, 1, 3, 0xf8, 0xff, 0xfe]
        var crc: UInt32 = 0
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc << 1 ^ (crc >> 31 == 0 ? 0 : 0x04c11db7) }
        }
        for i in 0..<4 { bytes[22+i] = UInt8(truncatingIfNeeded: crc >> (i * 8)) }
        return bytes
    }

    @Test func oggChecksPagesAndStopsBeforeAdjacentFile() async throws {
        let prefix = page(2, 0) + page(0, 1)
        let intact = prefix + page(4, 2)
        let match = try await carve("ogg", intact, tail: intact)
        #expect(match?.size == Int64(intact.count))
        #expect(match?.complete == true)
        #expect(try await carve("ogg", page(0, 1) + page(4, 2)) == nil)
        var bad = page(4, 2)
        bad[28] ^= 1
        for tail in [bad, page(4, 3), page(4, 2, stream: 2), Array(page(4, 2).dropLast())] {
            let result = try await carve("ogg", prefix, tail: tail)
            #expect(result?.size == Int64(prefix.count))
            #expect(result?.complete == false)
        }
    }

    @Test func flacValidatesMetadataFramesAndSampleCount() async throws {
        let metadata: [UInt8] = [102, 76, 97, 67, 128, 0, 0, 34, 4, 0, 4, 0, 0, 0, 11, 0, 0, 12,
                                 10, 196, 64, 240, 0, 0, 8, 157] + [UInt8](repeating: 0, count: 16)
        let frames: [UInt8] = [
            255, 248, 169, 8, 0, 80, 0, 0, 0, 3, 159,
            255, 248, 169, 8, 1, 87, 0, 0, 0, 111, 231,
            255, 248, 105, 8, 2, 156, 234, 0, 0, 0, 197, 175
        ]
        let intact = metadata + frames
        let result = try await carve("flac", intact, tail: [0, 0, 0, 0])
        #expect(result?.size == Int64(intact.count))
        #expect(result?.complete == true)
        var invalid = intact
        invalid[7] = 35
        #expect(try await carve("flac", invalid) == nil)
        invalid = intact
        invalid[metadata.count + 5] ^= 1
        #expect(try await carve("flac", invalid) == nil)
        invalid = intact
        invalid[invalid.count - 1] ^= 1
        for broken in [invalid, Array(intact.dropLast(4))] {
            let partial = try await carve("flac", broken)
            #expect(partial?.size == Int64(metadata.count + 22))
            #expect(partial?.complete == false)
        }
    }
}

extension AudioCarverTests {
    @Test func deepScanSeparatesRecordingsWithoutCountingIndividualFrames() async throws {
        let mp3 = mp3Frame() + mp3Frame() + mp3Frame(padding: true) + mp3Frame()
        let ogg = page(2, 0) + page(0, 1) + page(4, 2)
        let torn = page(2, 0) + page(0, 1)
        let disk = [UInt8](repeating: 0xFF, count: 63) + mp3 + ogg + torn
        let result = await PartialRecoveryTests().scan(disk)
        #expect(result.files.map(\.size) == [Int64(mp3.count), Int64(ogg.count), Int64(torn.count)])
        #expect(result.files.map(\.recoveryQuality) == [.high, .high, .partial])
    }
}
