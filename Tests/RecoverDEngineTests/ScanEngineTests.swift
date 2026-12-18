import Foundation
import Testing
@testable import RecoverDEngine
@testable import RecoverDCore

/// In-memory `RawBlockReader` for tests — no files, no privileges required.
actor InMemoryBlockReader: RawBlockReader {
    private let bytes: [UInt8]
    private let totalSizeBytes: Int64
    private let blockSizeBytes: Int

    init(_ bytes: [UInt8], blockSize: Int = 512) {
        self.bytes = bytes
        self.totalSizeBytes = Int64(bytes.count)
        self.blockSizeBytes = blockSize
    }

    var totalSize: Int64 { get async { totalSizeBytes } }
    var blockSize: Int { get async { blockSizeBytes } }

    func read(at offset: Int64, count: Int) async throws -> SecureData {
        guard count > 0, offset >= 0, offset < Int64(bytes.count) else {
            return SecureData(data: Data())
        }
        let start = Int(offset)
        let end = min(start + count, bytes.count)
        return SecureData(bytes: Array(bytes[start..<end]))
    }
}

@Suite("ScanEngine")
struct ScanEngineTests {

    @Test("Deep scan carves a planted JPEG signature")
    func carveFindsJPEG() async throws {
        let size = 1_000_000
        var bytes = [UInt8](repeating: 0, count: size)
        let offset = 100_000
        // A minimally valid header: SOI + APP0 marker (`FF D8 FF E0`) so it passes follow-byte
        // validation, then an EOI (`FF D9`) 5_000 bytes later to bound the carve.
        bytes[offset] = 0xFF
        bytes[offset + 1] = 0xD8
        bytes[offset + 2] = 0xFF
        bytes[offset + 3] = 0xE0
        let jpegLength = 5_000
        bytes[offset + jpegLength - 2] = 0xFF
        bytes[offset + jpegLength - 1] = 0xD9

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("test"),
            displayName: "test",
            bsdName: "x",
            devicePath: "/x",
            rawPath: "/x",
            totalSize: Int64(size),
            blockSize: 512,
            isRemovable: true,
            isExternal: true
        )

        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)

        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }

        let snapshot = await engine.snapshot()
        #expect(snapshot.files.count >= 1)
        let carved = try #require(snapshot.files.first { $0.byteOffset == Int64(offset) })
        #expect(carved.fileType == .image)
        // The carve is bounded by the planted EOI, not the 64 MB max.
        #expect(carved.size == Int64(jpegLength))
        await engine.clear()
    }

    @Test("Carved JPEG extends past an embedded thumbnail's EOI to the outer EOI")
    func carveJPEGSkipsThumbnailEOI() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)
        let offset = 10_000

        // Outer image header: SOI + APP1 (EXIF).
        bytes.replaceSubrange(offset..<offset + 4, with: [0xFF, 0xD8, 0xFF, 0xE1])
        // Nested EXIF thumbnail: a complete `FF D8 … FF D9` 2_000 bytes in.
        let thumbStart = offset + 2_000
        bytes.replaceSubrange(thumbStart..<thumbStart + 4, with: [0xFF, 0xD8, 0xFF, 0xE0])
        let thumbEOI = thumbStart + 500
        bytes.replaceSubrange(thumbEOI..<thumbEOI + 2, with: [0xFF, 0xD9])
        // Outer EOI much later — this is the real end of the file.
        let outerEOI = offset + 50_000
        bytes.replaceSubrange(outerEOI..<outerEOI + 2, with: [0xFF, 0xD9])

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )

        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }

        let snapshot = await engine.snapshot()
        let carved = try #require(snapshot.files.first { $0.byteOffset == Int64(offset) })
        // Size must reach the outer EOI, not stop at the thumbnail's EOI.
        #expect(carved.size == Int64(outerEOI + 2 - offset))
        await engine.clear()
    }

    @Test func defaultDeepScanIncludesAllSignatureGroups() {
        let carver = SignatureFileCarver()
        #expect(carver.signatures(for: CarveOptions()).count == carver.signatures.count)
        let core = carver.signatures(for: CarveOptions(tryHarder: false, includeRAW: false))
        #expect(core.allSatisfy { $0.category == .core })
    }

    @Test("Fujifilm RAF is sized from its header directory, not the cap")
    func carveRAFFromDirectory() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)
        let off = 10_000
        bytes.replaceSubrange(off..<off + 16, with: Array("FUJIFILMCCD-RAW ".utf8))
        func be32(_ at: Int, _ v: Int) {
            bytes[at] = UInt8((v >> 24) & 0xFF); bytes[at + 1] = UInt8((v >> 16) & 0xFF)
            bytes[at + 2] = UInt8((v >> 8) & 0xFF); bytes[at + 3] = UInt8(v & 0xFF)
        }
        // JPEG at 200 len 500; CFA header at 700 len 100; CFA data at 800 len 40_000 (the end).
        be32(off + 0x54, 200);  be32(off + 0x58, 500)
        be32(off + 0x5C, 700);  be32(off + 0x60, 100)
        be32(off + 0x64, 800);  be32(off + 0x68, 40_000)
        bytes.replaceSubrange(off + 200..<off + 204, with: [0xFF, 0xD8, 0xFF, 0xE0])
        bytes.replaceSubrange(off + 698..<off + 700, with: [0xFF, 0xD9])
        let expected = 800 + 40_000

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }
        let raf = try #require(await engine.snapshot().files.first { $0.byteOffset == Int64(off) })
        #expect(raf.fileType == .image)
        #expect(raf.embeddedPreview == ByteRange(offset: 200, length: 500))
        #expect(raf.recoveryQuality == .high)
        #expect(raf.size == Int64(expected)) // furthest offset+length, not the 256 MB cap
        await engine.clear()
    }

    @Test("RIFF carving sizes from the header, types AVI/WAV, and drops bogus forms")
    func carveRIFFContainers() async throws {
        let size = 300_000
        var bytes = [UInt8](repeating: 0, count: size)

        func writeRIFF(at offset: Int, form: String, payload: UInt32) {
            bytes.replaceSubrange(offset..<offset + 4, with: Array("RIFF".utf8))
            bytes[offset + 4] = UInt8(payload & 0xFF)
            bytes[offset + 5] = UInt8((payload >> 8) & 0xFF)
            bytes[offset + 6] = UInt8((payload >> 16) & 0xFF)
            bytes[offset + 7] = UInt8((payload >> 24) & 0xFF)
            bytes.replaceSubrange(offset + 8..<offset + 12, with: Array(form.utf8))
        }

        let aviOffset = 10_000, aviPayload: UInt32 = 40_000           // file = payload + 8
        let wavOffset = 60_000, wavPayload: UInt32 = 5_000
        let bogusOffset = 80_000                                       // unrecognized form → dropped
        writeRIFF(at: aviOffset, form: "AVI ", payload: aviPayload)
        writeRIFF(at: wavOffset, form: "WAVE", payload: wavPayload)
        writeRIFF(at: bogusOffset, form: "XXXX", payload: 1_000)

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )

        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }
        let files = await engine.snapshot().files

        let avi = try #require(files.first { $0.byteOffset == Int64(aviOffset) })
        #expect(avi.fileType == .video)
        #expect(avi.size == Int64(aviPayload) + 8)

        let wav = try #require(files.first { $0.byteOffset == Int64(wavOffset) })
        #expect(wav.fileType == .audio)
        #expect(wav.size == Int64(wavPayload) + 8)

        // The unrecognized RIFF form is not carved at all.
        #expect(!files.contains { $0.byteOffset == Int64(bogusOffset) })
        await engine.clear()
    }

    @Test("TIFF carve: sizes a valid IFD, rejects noise + embedded EXIF")
    func carveTIFFValidatesAndSizes() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)

        func writeValidTIFF(at o: Int) {
            bytes.replaceSubrange(o..<(o + 10), with: [73,73,42,0,8,0,0,0,4,0])
            for (i, entry) in [(0,8), (1,8), (17,64), (23,64)].enumerated() {
                let start = o + 10 + i * 12
                bytes.replaceSubrange(start..<(start + 12), with: [UInt8(entry.0),1,4,0,1,0,0,0,UInt8(entry.1),0,0,0])
            }
        }

        let valid = 20_000
        writeValidTIFF(at: valid)

        // Bare II*\0 with a zero IFD pointer — noise, must be rejected by IFD validation.
        let noise = 50_000
        bytes.replaceSubrange(noise..<noise + 4, with: [0x49, 0x49, 0x2A, 0x00])

        // TIFF header embedded in JPEG EXIF (preceded by "Exif\0\0") — skipped before validation.
        let exifTiff = 80_000
        bytes.replaceSubrange(exifTiff - 6..<exifTiff, with: Array("Exif".utf8) + [0x00, 0x00])
        writeValidTIFF(at: exifTiff)

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }
        let files = await engine.snapshot().files

        let carved = try #require(files.first { $0.byteOffset == Int64(valid) })
        #expect(carved.fileType == .image)
        #expect(carved.size == 128) // sized from the IFD, not the 128 MB cap
        #expect(!files.contains { $0.byteOffset == Int64(noise) })   // invalid IFD rejected
        #expect(!files.contains { $0.byteOffset == Int64(exifTiff) }) // EXIF skipped
        await engine.clear()
    }

    @Test("Matroska sizes from the Segment; MPEG packs collapse to one stream")
    func carveMatroskaAndMPEG() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)

        // Minimal valid Matroska: EBML header (4-byte data) + Segment with a 100-byte content.
        let mkvOffset = 20_000
        bytes.replaceSubrange(mkvOffset..<mkvOffset + 9,
            with: [0x1A, 0x45, 0xDF, 0xA3, 0x84, 0, 0, 0, 0])        // header: size VINT 0x84 ⇒ 4
        bytes.replaceSubrange(mkvOffset + 9..<mkvOffset + 14,
            with: [0x18, 0x53, 0x80, 0x67, 0xE4])                    // Segment, size VINT 0xE4 ⇒ 100
        let mkvLen = 9 + 5 + 100                                     // header + seg id+size + content

        // Three MPEG pack headers in a row (as in a real stream) — only the first should carve.
        let mpegOffset = 60_000
        for k in 0..<3 {
            let packet: [UInt8] = [0,0,1,0xBA,0x21,0,1,0,1,0xC3,0x33,0x67,0,0,1,0xE0,7,0xEE,0x0F]
            let pos = mpegOffset + k * 2048
            bytes.replaceSubrange(pos..<(pos + packet.count), with: packet)
        }
        bytes.replaceSubrange((mpegOffset + 6144)..<(mpegOffset + 6148), with: [0,0,1,0xB9])

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }
        let files = await engine.snapshot().files

        let mkv = try #require(files.first { $0.byteOffset == Int64(mkvOffset) })
        #expect(mkv.fileType == .video)
        #expect(mkv.size == Int64(mkvLen)) // sized from the EBML Segment, not the cap

        // The three pack headers belong to one stream → exactly one MPEG file.
        let mpegFiles = files.filter { $0.signatureMatch == "MPEG video" }
        #expect(mpegFiles.count == 1)
        #expect(mpegFiles.first?.size == 6148)
        #expect(mpegFiles.first?.byteOffset == Int64(mpegOffset))
        await engine.clear()
    }

    @Test("Deep scan carves ISO-BMFF: backs up to box start, walks boxes for size, types by brand")
    func carveISOBMFF() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)

        func writeBE32(_ offset: Int, _ value: UInt32) {
            bytes[offset] = UInt8((value >> 24) & 0xFF)
            bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
            bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
            bytes[offset + 3] = UInt8(value & 0xFF)
        }
        func writeASCII(_ offset: Int, _ s: String) {
            bytes.replaceSubrange(offset..<offset + s.utf8.count, with: Array(s.utf8))
        }
        // An ISO-BMFF file: ftyp(24) + free(16) + mdat(100) = 140 bytes total.
        func writeISO(at o: Int, brand: String) -> Int {
            writeBE32(o, 24);       writeASCII(o + 4, "ftyp"); writeASCII(o + 8, brand)
            writeBE32(o + 24, 16);  writeASCII(o + 28, "free")
            writeBE32(o + 40, 100); writeASCII(o + 44, "mdat")
            return 140
        }
        let mp4Offset = 20_000, mp4Len = writeISO(at: mp4Offset, brand: "isom")
        let m4aOffset = 60_000, m4aLen = writeISO(at: m4aOffset, brand: "M4A ")

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }
        let files = await engine.snapshot().files

        // The carve starts at the box (4 bytes before `ftyp`), is sized by the box walk, and the
        // brand picks the type: isom → video, M4A → audio.
        let mp4 = try #require(files.first { $0.byteOffset == Int64(mp4Offset) })
        #expect(mp4.fileType == .video)
        #expect(mp4.size == Int64(mp4Len))

        let m4a = try #require(files.first { $0.byteOffset == Int64(m4aOffset) })
        #expect(m4a.fileType == .audio)
        #expect(m4a.size == Int64(m4aLen))
        await engine.clear()
    }

    @Test("ISO-BMFF carve confidence reflects whether a moov atom is present")
    func carveISOBMFFConfidence() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)
        func be32(_ o: Int, _ v: UInt32) {
            bytes[o] = UInt8(v >> 24); bytes[o + 1] = UInt8((v >> 16) & 0xFF)
            bytes[o + 2] = UInt8((v >> 8) & 0xFF); bytes[o + 3] = UInt8(v & 0xFF)
        }
        func ascii(_ o: Int, _ s: String) { bytes.replaceSubrange(o..<o + s.utf8.count, with: Array(s.utf8)) }

        // With moov: ftyp(24) + moov(40) + mdat(100).
        let withMoov = 20_000
        be32(withMoov, 24);       ascii(withMoov + 4, "ftyp"); ascii(withMoov + 8, "isom")
        be32(withMoov + 24, 40);  ascii(withMoov + 28, "moov")
        be32(withMoov + 32, 16); ascii(withMoov + 36, "mvhd")
        be32(withMoov + 48, 16); ascii(withMoov + 52, "trak")
        be32(withMoov + 64, 100); ascii(withMoov + 68, "mdat")
        // Without moov: ftyp(24) + mdat(100) — a fragment.
        let noMoov = 60_000
        be32(noMoov, 24);      ascii(noMoov + 4, "ftyp"); ascii(noMoov + 8, "isom")
        be32(noMoov + 24, 100); ascii(noMoov + 28, "mdat")

        let reader = InMemoryBlockReader(bytes)
        let device = DeviceInfo(
            id: DeviceID("t"), displayName: "t", bsdName: "x", devicePath: "/x", rawPath: "/x",
            totalSize: Int64(size), blockSize: 512, isRemovable: true, isExternal: true
        )
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: reader)
        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }
        let files = await engine.snapshot().files

        #expect(try #require(files.first { $0.byteOffset == Int64(withMoov) }).isLowConfidence == false)
        #expect(try #require(files.first { $0.byteOffset == Int64(noMoov) }).isLowConfidence == true)
        let moovless = try #require(files.first { $0.byteOffset == Int64(noMoov) })
        #expect(moovless.repairHint == .mp4MissingMoov)
        #expect(moovless.isRepairable)
        #expect(try #require(files.first { $0.byteOffset == Int64(withMoov) }).repairHint == nil)
        await engine.clear()
    }

    @Test("Parser-recovered MP4s without a moov get the repair hint")
    func verifyISOIndexFlagsDeletedMoovless() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)
        func be32(_ o: Int, _ v: UInt32) {
            bytes[o] = UInt8(v >> 24); bytes[o + 1] = UInt8((v >> 16) & 0xFF)
            bytes[o + 2] = UInt8((v >> 8) & 0xFF); bytes[o + 3] = UInt8(v & 0xFF)
        }
        func ascii(_ o: Int, _ s: String) {
            bytes.replaceSubrange(o..<o + s.utf8.count, with: Array(s.utf8))
        }

        // A deleted entry whose tail (the moov) never survived: ftyp(24) + mdat(108).
        let moovlessAt = 40_000
        be32(moovlessAt, 24);       ascii(moovlessAt + 4, "ftyp"); ascii(moovlessAt + 8, "isom")
        be32(moovlessAt + 24, 108); ascii(moovlessAt + 28, "mdat")

        let file = RecoverableFile(
            id: FileID("fat:900:_WK.MP4"),
            displayName: "_WK.MP4",
            originalPath: "_WK.MP4",
            fileType: .video,
            size: 132,
            byteOffset: Int64(moovlessAt),
            allocationStatus: .deleted,
            sourceDeviceID: DeviceID("t"),
            confidence: 0.5
        )

        let engine = ScanEngine()
        let verified = await engine.verifyISOIndexState([file], reader: InMemoryBlockReader(bytes))
        let flagged = try #require(verified.first)
        #expect(flagged.repairHint == .mp4MissingMoov)
        #expect(flagged.isRepairable)
        #expect(flagged.confidence == 0.4)
        #expect(flagged.isLowConfidence)
        #expect(flagged.allocationStatus == .deleted)
        await engine.clear()
    }

    @Test("Index checks follow fragmented MP4 extents and leave intact or unrelated data alone")
    func verifyISOIndexLeavesHealthyAlone() async throws {
        let size = 200_000
        var bytes = [UInt8](repeating: 0, count: size)
        func be32(_ o: Int, _ v: UInt32) {
            bytes[o] = UInt8(v >> 24); bytes[o + 1] = UInt8((v >> 16) & 0xFF)
            bytes[o + 2] = UInt8((v >> 8) & 0xFF); bytes[o + 3] = UInt8(v & 0xFF)
        }
        func ascii(_ o: Int, _ s: String) {
            bytes.replaceSubrange(o..<o + s.utf8.count, with: Array(s.utf8))
        }

        // Intact layout: ftyp(24) + moov(40) + mdat(100).
        let intactAt = 60_000
        be32(intactAt, 24);       ascii(intactAt + 4, "ftyp"); ascii(intactAt + 8, "isom")
        be32(intactAt + 24, 40);  ascii(intactAt + 28, "moov")
        be32(intactAt + 32, 16); ascii(intactAt + 36, "mvhd")
        be32(intactAt + 48, 16); ascii(intactAt + 52, "trak")
        be32(intactAt + 64, 100); ascii(intactAt + 68, "mdat")

        // Not ISO bytes under an MP4 name: a RIFF header.
        let riffAt = 80_000
        ascii(riffAt, "RIFF"); ascii(riffAt + 4, "WAVE")

        // Moov-less region for the fragmentation case.
        let moovlessAt = 40_000
        be32(moovlessAt, 24);       ascii(moovlessAt + 4, "ftyp"); ascii(moovlessAt + 8, "isom")
        be32(moovlessAt + 24, 108); ascii(moovlessAt + 28, "mdat")

        func entry(_ name: String, at offset: Int64, length: Int64,
                   extents: [ByteRange]? = nil) -> RecoverableFile {
            RecoverableFile(
                id: FileID("fat:\(offset):\(name)"),
                displayName: name,
                originalPath: name,
                fileType: .video,
                size: length,
                byteOffset: offset,
                allocationStatus: .deleted,
                sourceDeviceID: DeviceID("t"),
                confidence: 0.5,
                extents: extents
            )
        }

        let files = [
            entry("INTACT.MP4", at: Int64(intactAt), length: 164),
            entry("clip.mp4", at: Int64(riffAt), length: 100),
            entry("FRAG.MP4", at: Int64(moovlessAt), length: 132,
                  extents: [ByteRange(offset: Int64(moovlessAt), length: 66),
                           ByteRange(offset: Int64(moovlessAt) + 66, length: 40),
                           ByteRange(offset: Int64(moovlessAt) + 200, length: 26)])
        ]

        let engine = ScanEngine()
        let verified = await engine.verifyISOIndexState(files, reader: InMemoryBlockReader(bytes))
        #expect(verified.count == 3)
        #expect(verified[2].repairHint == .mp4MissingMoov)
        for file in verified.prefix(2) {
            #expect(file.repairHint == nil, "\(file.displayName) should not be flagged")
            #expect(file.confidence == 0.5)
            #expect(file.recoveryQuality == .partial)
        }
        await engine.clear()
    }

    @Test("Only unique exact size matches associate a deleted name with a carved MP4")
    func joinCarvedWithDeletedEntries() async throws {
        func deletedEntry(_ name: String, size: Int64, hint: RepairHint? = nil) -> RecoverableFile {
            RecoverableFile(id: FileID("fat:65536:\(name)"), displayName: name,
                            originalPath: name, fileType: .video, size: size, byteOffset: 999_999,
                            allocationStatus: .deleted, sourceDeviceID: DeviceID("t"),
                            confidence: 0.3, repairHint: hint)
        }
        func carvedEntry(_ name: String, size: Int64, type: RecoverableFileType,
                        hint: RepairHint? = nil) -> RecoverableFile {
            RecoverableFile(id: FileID("carved:\(name)"), displayName: name,
                            fileType: type, size: size, byteOffset: 5000,
                            allocationStatus: .orphaned, sourceDeviceID: DeviceID("t"),
                            confidence: 0.4, signatureMatch: "MP4 video", repairHint: hint)
        }

        let files = [
            deletedEntry("_WK.MP4", size: 132),
            carvedEntry("recovered_5000.mp4", size: 132, type: .video, hint: .mp4MissingMoov),
            carvedEntry("recovered_9000.jpg", size: 132, type: .image),
            deletedEntry("GONE.MP4", size: 132, hint: .mp4MissingMoov),
            carvedEntry("recovered_7000.mp4", size: 132, type: .video, hint: .mp4MissingMoov),
            carvedEntry("recovered_8000.mp4", size: 9_000, type: .video),
        ]

        let engine = ScanEngine()
        let ambiguous = engine.joinCarvedVideosWithDeletedEntries(files)
        #expect(ambiguous[1].displayName == "recovered_5000.mp4")
        var differentSizes = files
        differentSizes[4].size = 133
        let joined = engine.joinCarvedVideosWithDeletedEntries(differentSizes)
        let near = engine.joinCarvedVideosWithDeletedEntries([files[0], differentSizes[4]])
        #expect(near[1].displayName == "recovered_7000.mp4")
        let duplicateNames = engine.joinCarvedVideosWithDeletedEntries([files[0], files[1], deletedEntry("B.MP4", size: 132)])
        #expect(duplicateNames[1].displayName == "recovered_5000.mp4")

        #expect(try #require(joined.first { $0.id.rawValue == "carved:recovered_5000.mp4" }).displayName == "_WK.MP4")
        // A carved image never joins; a deleted entry that already has a repair hint is not
        // a join target; a size mismatch joins nothing.
        #expect(try #require(joined.first { $0.id.rawValue == "carved:recovered_9000.jpg" }).displayName == "recovered_9000.jpg")
        #expect(try #require(joined.first { $0.id.rawValue == "carved:recovered_7000.mp4" }).displayName == "recovered_7000.mp4")
        #expect(try #require(joined.first { $0.id.rawValue == "carved:recovered_8000.mp4" }).displayName == "recovered_8000.mp4")
        await engine.clear()
    }

    @Test("Quick scan with unknown FS yields no files and still completes")
    func quickScanUnknownFS() async throws {
        let reader = InMemoryBlockReader([UInt8](repeating: 0, count: 4096))
        let device = DeviceInfo(
            id: DeviceID("blank"),
            displayName: "blank",
            bsdName: "x",
            devicePath: "/x",
            rawPath: "/x",
            totalSize: 4096,
            blockSize: 512,
            isRemovable: true,
            isExternal: true,
            detectedFileSystems: ["unknown"]
        )

        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .quick, reader: reader)

        let stream = await engine.subscribeProgress()
        for await update in stream where update.phase == .complete { break }

        let snapshot = await engine.snapshot()
        #expect(snapshot.files.isEmpty)
        await engine.clear()
    }
}
