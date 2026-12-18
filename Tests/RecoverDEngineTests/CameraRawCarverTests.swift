import Foundation
import Testing
import RecoverDCore
@testable import RecoverDEngine

struct CameraRawCarverTests {
    private func word(_ value: Int, big: Bool = false, width: Int = 4) -> [UInt8] {
        (0..<width).map { i in
            let shift = 8 * (big ? width - i - 1 : i)
            return UInt8(truncatingIfNeeded: value >> shift)
        }
    }

    private func tiff(_ tags: [(Int, Int, Int, Int)], big: Bool = false) -> [UInt8] {
        var data: [UInt8] = big ? [77, 77, 0, 42] : [73, 73, 42, 0]
        data += word(16, big: big) + word(0) + word(0) + word(tags.count, big: big, width: 2)
        for (tag, type, count, value) in tags {
            data += word(tag, big: big, width: 2) + word(type, big: big, width: 2)
            data += word(count, big: big) + word(value, big: big)
        }
        return data + Array(repeating: 0, count: 512 - data.count)
    }

    private let strips = [(256, 4, 1, 8), (257, 4, 1, 8), (273, 4, 1, 256), (279, 4, 1, 64)]
    private var jpeg: [UInt8] { JPEGWalkerTests.baseJPEG }

    private func resolve(_ data: [UInt8], ext: String = "tiff") async throws -> CameraRawCarver.Match? {
        let reader = InMemoryBlockReader([1, 2, 3] + data)
        return try await CameraRawCarver.resolve(extension: ext, start: 3, cap: Int64(data.count), reader: reader)
    }

    @Test func byteOrderAndTruncation() async throws {
        for big in [true, false] {
            let data = tiff(strips, big: big)
            let result = try #require(await resolve(data))
            #expect(result.size == 320 && result.complete)
            let truncated = try #require(await resolve(Array(data.prefix(270))))
            #expect(truncated.size == 270 && !truncated.complete)
        }
    }

    @Test func rejectsUnusableDirectories() async throws {
        let widthOnly = tiff([(256, 4, 1, 320)])
        #expect(try await resolve(widthOnly) == nil)
        #expect(try await resolve(tiff(strips.dropLast() + [(279, 4, 1, 0xFFFF_FFFF)])) == nil)
        #expect(try await resolve(tiff([(256, 4, 1, 0)] + strips.dropFirst())) == nil)
        #expect(try await resolve(tiff(strips.dropLast() + [(279, 4, 0xFFFF_FFFF, 20)])) == nil)
        #expect(try await resolve(Array("FUJIFILM".utf8) + Array(repeating: 0, count: 130), ext: "raf") == nil)
        #expect(try await resolve(Array("FOVb".utf8) + Array(repeating: 0, count: 130), ext: "x3f") == nil)
    }

    @Test func rawFormatsRequireSpecificEvidence() async throws {
        for (make, ext) in [("NIKON", "nef"), ("SONY", "arw")] {
            let tags = strips + [(271, 2, make.count + 1, 200)]
            var data = tiff(tags)
            data.replaceSubrange(200..<(200 + make.count), with: make.utf8)
            #expect(try await resolve(data)?.ext == "tiff")
            var sensor = tiff(tags + [(262, 3, 1, 32803)])
            sensor.replaceSubrange(200..<(200 + make.count), with: make.utf8)
            #expect(try await resolve(sensor)?.ext == ext)
        }
        #expect(try await resolve(tiff(strips + [(50706, 1, 4, 1025)]))?.ext == "dng")
        var canon = tiff(strips)
        canon.replaceSubrange(8..<16, with: [67, 82, 2, 0] + word(16))
        #expect(try await resolve(canon)?.ext == "cr2")
        var olympus = tiff(strips)
        olympus.replaceSubrange(0..<4, with: "IIRO".utf8)
        #expect(try await resolve(olympus, ext: "orf")?.ext == "orf")
        var panasonic = tiff([(2, 3, 1, 8), (3, 3, 1, 8), (280, 4, 1, 256), (279, 4, 1, 64)])
        panasonic[2] = 85
        let result = try #require(await resolve(panasonic, ext: "rw2"))
        #expect(result.ext == "rw2" && result.size == 320)
    }

    @Test func tracksPreviewAndSensorSubdirectorySeparately() async throws {
        let preview = [(330, 4, 1, 96), (513, 4, 1, 512), (514, 4, 1, jpeg.count), (50706, 1, 4, 1025)]
        var photo = tiff(preview) + jpeg
        let stripsIFD = tiff(strips)
        photo.replaceSubrange(96..<150, with: stripsIFD[16..<70])
        let result = try #require(await resolve(photo))
        #expect(result.preview == ByteRange(offset: 512, length: Int64(jpeg.count)))
        #expect(result.complete && result.ext == "dng" && result.size == photo.count)
        let damaged = try #require(await resolve(tiff(preview) + jpeg))
        #expect(!damaged.complete && damaged.preview == result.preview)
    }

    @Test func fujiDirectoryAndDamagedRaw() async throws {
        var raf = Array("FUJIFILMCCD-RAW ".utf8) + Array(repeating: UInt8(0), count: 68)
        for field in [108, jpeg.count, 108 + jpeg.count, 12, 120 + jpeg.count, 64] {
            raf += word(field, big: true)
        }
        raf += jpeg + Array(repeating: 0, count: 128)
        let result = try #require(await resolve(raf, ext: "raf"))
        #expect(result.size == 184 + jpeg.count && result.complete)
        #expect(result.preview == ByteRange(offset: 108, length: Int64(jpeg.count)))
        let cut = try #require(await resolve(Array(raf.prefix(128 + jpeg.count)), ext: "raf"))
        #expect(!cut.complete && cut.preview == result.preview)
    }

    @Test func x3fRequiresMatchingDirectoryPointer() async throws {
        var data = Array("FOVb".utf8) + word(0x20002) + Array(repeating: 0, count: 20)
        data += word(640) + word(480) + word(0)
        data += "SECi".utf8
        data += word(0x20000) + word(2) + word(18)
        data += word(8) + word(8) + word(0)
        data += jpeg
        while data.count % 4 != 0 { data.append(0) }
        let offset = data.count
        data += Array("SECd".utf8) + word(0x20000) + word(1)
        data += word(40) + word(28 + jpeg.count) + Array("IMAG".utf8) + word(offset)
        let result = try #require(await resolve(data + word(0), ext: "x3f"))
        #expect(result.complete && result.size == data.count)
        #expect(result.preview == ByteRange(offset: 68, length: Int64(jpeg.count)))
        data[data.count - 4] ^= 1
        #expect(try await resolve(data, ext: "x3f") == nil)
    }
}
