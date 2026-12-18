import Foundation
import RecoverDCore

enum AudioCarver {
    typealias Match = (size: Int64, complete: Bool)

    struct Window {
        let reader: any RawBlockReader
        let start: Int64
        let limit: Int
        private var base = 0
        private var block: SecureData?

        init(_ reader: any RawBlockReader, start: Int64, limit: Int) {
            self.reader = reader
            self.start = start
            self.limit = limit
        }

        mutating func inspect<T>(_ pos: Int, _ length: Int, _ body: (UnsafeRawBufferPointer) -> T?) async throws -> T? {
            try Task.checkCancellation()
            guard pos >= 0, length > 0, pos <= limit - length else { return nil }
            if block == nil || pos < base || pos - base > (block?.count ?? 0) - length {
                block?.wipe()
                base = pos
                let count = min(limit - pos, max(length, pos == 0 ? 4096 : 128 * 1024))
                block = try await reader.read(at: start + Int64(pos), count: count)
            }
            guard let block, block.count >= pos - base + length else { return nil }
            return block.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[(pos - base)...])) }
        }
    }

    static func resolve(extension ext: String, start: Int64, cap: Int64,
                        reader: any RawBlockReader) async throws -> Match? {
        guard start >= 0, cap > 0, start <= Int64.max - cap else { return nil }
        let available = min(cap, await reader.totalSize - start)
        guard available > 0 else { return nil }
        let input = Window(reader, start: start, limit: Int(available))
        switch ext {
        case "mp3": return try await mp3(input)
        case "ogg": return try await ogg(input)
        case "flac": return try await flac(input)
        default: return nil
        }
    }

    private static let mpeg1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    private static let mpeg2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
    private static let sampleRates = [44100, 48000, 32000]

    @inline(__always)
    private static func layerIII(_ b: UnsafeRawBufferPointer, _ i: Int) -> (length: Int, rate: Int)? {
        guard i >= 0, i <= b.count - 4, b[i] == 0xff, b[i+1] & 0xe6 == 0xe2 else { return nil }
        let version = Int(b[i+1] >> 3 & 3)
        let bitrate = Int(b[i+2] >> 4)
        let frequency = Int(b[i+2] >> 2 & 3)
        guard version != 1, bitrate > 0, bitrate < 15, frequency < 3, b[i+3] & 3 != 2 else { return nil }
        let rate = sampleRates[frequency] >> (version == 3 ? 0 : version == 2 ? 1 : 2)
        let numerator = version == 3 ? 144000 * mpeg1[bitrate] : 72000 * mpeg2[bitrate]
        return (numerator / rate + Int(b[i+2] >> 1 & 1), rate)
    }

    @inline(__always)
    static func isMP3Header(_ buf: UnsafeRawBufferPointer, at i: Int) -> Bool {
        guard let first = layerIII(buf, i) else { return false }
        let next = i + first.length
        return next > buf.count - 4 || layerIII(buf, next)?.rate == first.rate
    }

    private static func mp3(_ source: Window) async throws -> Match? {
        var input = source
        guard let start = try await input.inspect(0, 10, { b -> Int? in
            guard b[0] == 73, b[1] == 68, b[2] == 51 else { return 0 }
            guard (2...4).contains(b[3]), b[4] != 255, b[5] & (0xff >> b[3]) == 0,
                  b[6..<10].allSatisfy({ $0 < 128 }) else { return nil }
            let size = b[6..<10].reduce(0) { ($0 << 7) | Int($1) }
            return 10 + size + (b[3] == 4 && b[5] & 16 != 0 ? 10 : 0)
        }) else { return nil }

        var pos = start
        var rate: Int?
        var count = 0
        var expected: Int?
        var torn = false
        while let frame = try await input.inspect(pos, 4, { layerIII($0, 0) }) {
            guard rate == nil || rate == frame.rate else { break }
            guard frame.length <= input.limit - pos else { torn = true; break }
            if count == 0 {
                expected = try await input.inspect(pos, frame.length) { b -> Int? in
                    let mono = b[3] >> 6 == 3
                    let x = 4 + (b[1] & 0x18 == 0x18 ? (mono ? 17 : 32) : (mono ? 9 : 17))
                    guard frame.length >= x + 16 else { return nil }
                    let marker = b[x..<(x+4)]
                    guard marker.elementsEqual("Xing".utf8) || marker.elementsEqual("Info".utf8),
                          b[x+7] & 2 != 0 else { return nil }
                    let offset = x + (b[x+7] & 1 == 1 ? 12 : 8)
                    let bytes = b[offset..<(offset+4)].reduce(0) { ($0 << 8) | Int($1) }
                    return bytes > frame.length ? bytes : nil
                }
            }
            if let expected, pos - start + frame.length > expected { torn = true; break }
            pos += frame.length
            count += 1
            rate = frame.rate
            if expected == pos - start { break }
        }
        guard count >= (start > 0 ? 2 : 3) else { return nil }
        let complete = !torn && (expected == nil || expected == pos - start)
        if try await input.inspect(pos, 128, { $0.prefix(3).elementsEqual("TAG".utf8) }) == true {
            pos += 128
        }
        return (Int64(pos), complete)
    }

    private static let oggTable: [UInt32] = (0..<256).map { n in
        var v = UInt32(n) << 24
        for _ in 0..<8 { v = v << 1 ^ (v >> 31 == 0 ? 0 : 0x04c11db7) }
        return v
    }

    private struct Page {
        let length: Int
        let flags: UInt8
        let serial: UInt32
        let number: UInt32
        let unfinished: Bool
    }

    private static func page(_ bytes: UnsafeRawBufferPointer) -> Page? {
        guard bytes.count >= 27, bytes.prefix(4).elementsEqual("OggS".utf8),
              bytes[4] == 0, bytes[5] <= 7 else { return nil }
        let header = 27 + Int(bytes[26])
        guard header <= bytes.count else { return nil }
        let size = bytes[27..<header].reduce(header) { $0 + Int($1) }
        guard size <= bytes.count else { return nil }
        func little(_ i: Int) -> UInt32 {
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))
        }
        var crc: UInt32 = 0
        for i in 0..<size {
            let byte = (22..<26).contains(i) ? 0 : bytes[i]
            crc = crc << 8 ^ oggTable[Int(crc >> 24) ^ Int(byte)]
        }
        guard crc == little(22) else { return nil }
        return Page(length: size, flags: bytes[5], serial: little(14), number: little(18),
                    unfinished: header > 27 && bytes[header - 1] == 255)
    }

    private static func ogg(_ source: Window) async throws -> Match? {
        var input = source
        var streams: [UInt32: Page] = [:]
        var pos = 0
        var pages = 0
        var opening = true
        while pos <= input.limit - 27 {
            guard let p = try await input.inspect(pos, min(65307, input.limit - pos), page) else { break }
            if p.flags & 2 != 0 {
                guard opening, streams.count < 256, streams[p.serial] == nil, p.number == 0,
                      p.length > 28, p.flags & 1 == 0 else { break }
            } else {
                opening = false
                guard let previous = streams[p.serial], p.number == previous.number &+ 1,
                      previous.unfinished == (p.flags & 1 != 0) else { break }
            }
            pos += p.length
            pages += 1
            if p.flags & 4 != 0 {
                guard !p.unfinished else { return (Int64(pos), false) }
                streams[p.serial] = nil
                if streams.isEmpty { return (Int64(pos), true) }
            } else {
                streams[p.serial] = p
            }
        }
        return pages >= 2 ? (Int64(pos), false) : nil
    }
}
