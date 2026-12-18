import Testing
import RecoverDCore
@testable import RecoverDEngine

struct ArchiveCarverTests {
    private let screen = Array("GIF89a".utf8) + [1,0,1,0,0x80,0,0,0,0,0,255,255,255]
    private let frame: [UInt8] = [0x2C,0,0,0,0,1,0,1,0,0,2,2,0x44,1,0]

    private func gif(_ bytes: [UInt8], length: Int? = nil) async throws -> (size: Int64, complete: Bool)? {
        try await ArchiveCarver.resolve(extension: "gif", start: 0, cap: Int64(length ?? bytes.count),
                                        reader: InMemoryBlockReader(bytes))
    }

    @Test func gifSkipsEmbeddedTrailerAndCountsAllFrames() async throws {
        let comment: [UInt8] = [0x21,0xFE,4,0x3B,0x3B,0x3B,0x3B,0]
        let control: [UInt8] = [0x21,0xF9,4,0,1,0,0,0]
        var bytes = screen + comment + frame
        bytes += control + frame
        bytes.append(0x3B)
        let result = try await gif(bytes + bytes)
        #expect(result?.complete == true)
        #expect(result?.size == Int64(bytes.count))
        let partial = try await gif(bytes, length: bytes.count - 4)
        #expect(partial?.complete == false)
        #expect(partial?.size == Int64(screen.count + comment.count + frame.count))
    }

    @Test func gifSubBlocksCrossWindow() async throws {
        let block = [UInt8(255)] + [UInt8](repeating: 0x3B, count: 255)
        let comment = Array(repeating: block, count: 257).flatMap { $0 }
        var bytes = screen + [0x21,0xFE]
        bytes += comment
        bytes.append(0)
        bytes += frame
        bytes.append(0x3B)
        let result = try await gif(bytes)
        #expect(result?.size == Int64(bytes.count))
        #expect(result?.complete == true)
    }

    @Test func rejectsMalformedGIF() async throws {
        let badHeader = try await gif(Array("GIF8".utf8) + [UInt8](repeating: 0, count: 30))
        let noImage = try await gif(screen + [0x3B])
        let invalidPalette = try await gif(screen + [0x2C,0,0,0,0,1,0,1,0,0x87,0x3B])
        #expect(badHeader == nil)
        #expect(noImage == nil)
        #expect(invalidPalette == nil)
    }

    private func le(_ value: Int, _ size: Int = 4) -> [UInt8] {
        (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private func zip(_ names: [String], descriptor: Bool = false, signed: Bool = true,
                     zip64: Bool = false, comment: String = "") -> (bytes: [UInt8], directory: Int, eocd: Int) {
        var bytes = [UInt8]()
        var directory = [UInt8]()
        for name in names {
            let offset = bytes.count
            let data = Array("abc".utf8)
            let width = zip64 ? 8 : 4
            let version = le(zip64 ? 45 : 20, 2)
            let method = le(descriptor ? 8 : 0, 2) + le(0, 2) + le(0)
            let sizes = le(3, width) + le(3, width)
            let extra = zip64 ? le(1, 2) + le(16, 2) + sizes : []
            let crc = le(0x352441C2)
            let body = crc + (zip64 ? [UInt8](repeating: 255, count: 8) : sizes)
            let lengths = le(name.utf8.count, 2) + le(extra.count, 2)
            bytes += le(0x04034B50) + version + method
            bytes += descriptor ? [UInt8](repeating: 0, count: 12) : body
            bytes += lengths + Array(name.utf8) + extra + data
            if descriptor {
                if signed { bytes += le(0x08074B50) }
                bytes += crc + sizes
            }
            directory += le(0x02014B50) + version + version + method + body + lengths
            directory += [UInt8](repeating: 0, count: 10) + le(offset)
            directory += Array(name.utf8) + extra
        }
        let start = bytes.count
        bytes += directory
        if zip64 {
            let position = bytes.count
            bytes += le(0x06064B50) + le(44, 8) + le(45, 2) + le(45, 2) + le(0, 8)
            bytes += le(names.count, 8) + le(names.count, 8) + le(directory.count, 8) + le(start, 8)
            bytes += le(0x07064B50) + le(0) + le(position, 8) + le(1)
        }
        let eocd = bytes.count
        bytes += le(0x06054B50) + le(0) + le(names.count, 2) + le(names.count, 2)
        bytes += le(directory.count) + le(start) + le(comment.utf8.count, 2) + Array(comment.utf8)
        return (bytes, start, eocd)
    }

    private func resolve(_ bytes: [UInt8]) async throws -> (size: Int64, complete: Bool, subtype: String?)? {
        let reader = InMemoryBlockReader([0xFF] + bytes + [UInt8](repeating: 0, count: 20))
        return try await ArchiveCarver.resolveZIP(start: 1, cap: Int64(bytes.count), reader: reader)
    }

    @Test func zipWithMultipleMembersAndComment() async throws {
        let archive = zip(["[Content_Types].xml","word/document.xml","a.txt","b.txt"], comment: "PK\u{5}\u{6}")
        let result = try await resolve(archive.bytes + archive.bytes)
        #expect(result?.size == Int64(archive.bytes.count))
        #expect(result?.complete == true)
        #expect(result?.subtype == "docx")
    }

    @Test func streamedZIPWithAndWithoutDescriptorSignature() async throws {
        for signed in [true, false] {
            let archive = zip(["a.txt","b.txt"], descriptor: true, signed: signed)
            let result = try await resolve(archive.bytes + [0xFF,0xFF])
            #expect(result?.size == Int64(archive.bytes.count))
            #expect(result?.complete == true)
            #expect(result?.subtype == nil)
        }
    }

    @Test func zip64AndMacroContainer() async throws {
        let archive = zip(["[Content_Types].xml", "xl/workbook.xml", "xl/vbaProject.bin"], zip64: true)
        let result = try await resolve(archive.bytes)
        #expect(result?.size == Int64(archive.bytes.count))
        #expect(result?.complete == true)
        #expect(result?.subtype == nil)
    }

    @Test func corruptDirectoryAndMissingEnd() async throws {
        let archive = zip(["a","b"], comment: "abc")
        var bytes = archive.bytes
        bytes[archive.directory + 42] = 1
        let offsetMismatch = try await resolve(bytes)
        #expect(offsetMismatch?.complete == false)
        #expect(offsetMismatch?.size == Int64(archive.directory))
        bytes = archive.bytes
        bytes[archive.eocd + 16] ^= 1
        let badEnd = try await resolve(bytes)
        #expect(badEnd?.complete == false)
        #expect(badEnd?.size == Int64(archive.eocd))
        let truncated = try await resolve(Array(archive.bytes.dropLast()))
        #expect(truncated?.complete == false)
        #expect(truncated?.size == Int64(archive.eocd))
    }

    @Test func rejectsSignatureOnlyAndBogusLengths() async throws {
        let decoy = try await resolve(le(0x04034B50) + [UInt8](repeating: 0, count: 1000))
        #expect(decoy == nil)
        var broken = zip(["item.txt"], zip64: true).bytes
        broken.replaceSubrange(50..<58, with: [UInt8](repeating: 0xFF, count: 8))
        let huge = try await resolve(broken)
        #expect(huge == nil)
    }
}

extension ArchiveCarverTests {
    @Test func deepScanSkipsInternalZIPEntriesAndStopsAtNextArchive() async throws {
        let first = zip(["[Content_Types].xml", "word/document.xml", "item", "other"]).bytes
        let second = zip(["photo.jpg", "photo2.jpg"]).bytes
        let disk = first + second + screen + frame + [0x3B, 1, 2, 3]
        let result = await PartialRecoveryTests().scan(disk)
        #expect(result.files.count == 3)
        #expect(result.files.map(\.size) == [Int64(first.count), Int64(second.count), Int64(screen.count + frame.count + 1)])
        #expect(result.files.map(\.fileType) == [.document, .archive, .image])
        #expect(result.files.first?.displayName.hasSuffix(".docx") == true)
        #expect(result.files.allSatisfy { $0.recoveryQuality == .high })
    }

    @Test func scannerOverlapAndFillRunsPreserveExactOffsets() {
        let scanner = SignatureScanner(options: CarveOptions())
        let sample = screen + frame + [0x3B]
        for fill: UInt8 in [0, 255] {
            for start in 188...257 {
                var bytes = Array(repeating: fill, count: 448)
                bytes.replaceSubrange(start..<(start + sample.count), with: sample)
                var offsets: [Int64] = []
                for base in [0, 192] {
                    var cursor = base == 0 ? 0 : 32
                    let hits = bytes.withUnsafeBytes { raw in
                        scanner.hits(in: UnsafeRawBufferPointer(rebasing: raw[base..<(base + 256)]),
                                     base: Int64(base), total: 448, overlap: 64, device: DeviceID("test"), cursor: &cursor)
                    }
                    offsets += hits.filter { scanner[$0].fileExtension == "gif" }.map(\.offset)
                }
                #expect(offsets == [Int64(start)])
            }
        }
    }
}
