import Foundation
import RecoverDCore

enum MP4Endian {
    static func u16BE(_ b: [UInt8], _ i: Int) -> Int? {
        guard i >= 0, i + 2 <= b.count else { return nil }
        return Int(b[i]) << 8 | Int(b[i + 1])
    }

    static func u32BE(_ b: [UInt8], _ i: Int) -> Int64? {
        guard i >= 0, i + 4 <= b.count else { return nil }
        return Int64(b[i]) << 24 | Int64(b[i + 1]) << 16 | Int64(b[i + 2]) << 8 | Int64(b[i + 3])
    }

    static func u64BE(_ b: [UInt8], _ i: Int) -> Int64? {
        guard i >= 0, i + 8 <= b.count else { return nil }
        var v: Int64 = 0
        for j in 0..<8 { v = (v << 8) | Int64(b[i + j]) }
        return v
    }

    static func u32(_ v: Int64) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    static func u64(_ v: Int64) -> [UInt8] {
        (0..<8).map { UInt8((v >> (56 - 8 * $0)) & 0xFF) }
    }
}

struct MP4Box {
    let type: String
    let start: Int64
    let headerLength: Int
    let size: Int64
    let sizeWasImplausible: Bool

    var payloadStart: Int64 { start + Int64(headerLength) }
    var payloadEnd: Int64 { start + size }
    var payloadRange: Range<Int64> { payloadStart..<max(payloadStart, payloadEnd) }
}

enum MP4BoxWalk {

    static func isPlausibleType(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    static func topLevelBoxes(
        from start: Int64, to end: Int64, reader: any RawBlockReader, maxBoxes: Int = 64
    ) async throws -> [MP4Box] {
        var boxes: [MP4Box] = []
        var pos = start
        guard start >= 0, end >= start else { return [] }
        while end - pos >= 8, boxes.count < maxBoxes {
            try Task.checkCancellation()
            let header = try await reader.read(at: pos, count: Int(min(16, end - pos)))
            defer { header.wipe() }
            guard header.count >= 8 else { break }
            let raw = header.withUnsafeBytes { Array($0) }
            guard let size32 = MP4Endian.u32BE(raw, 0),
                  isPlausibleType(Array(raw[4..<8])),
                  let type = String(bytes: raw[4..<8], encoding: .ascii) else { break }

            if pos != start && type == "ftyp" { break }
            var headerLength = 8
            var size = size32
            if size32 == 1 {
                guard let large = MP4Endian.u64BE(raw, 8) else { break }
                headerLength = 16
                size = large
            } else if size32 == 0 {
                size = end - pos
            }

            var implausible = size32 == 0
            if size < Int64(headerLength) || size > end - pos {
                if type == "mdat" {
                    size = end - pos
                    implausible = true
                } else {
                    break
                }
            }

            boxes.append(MP4Box(type: type, start: pos, headerLength: headerLength,
                                size: size, sizeWasImplausible: implausible))
            if type == "mdat", size32 == 0 { break }
            if size <= 0 { break }
            pos += size
        }
        return boxes
    }
}

struct MP4MemBox {
    let type: String
    let raw: [UInt8]

    var payload: Range<Int> { 8..<max(8, raw.count) }
}

enum MP4MemBoxes {

    static func children(of box: MP4MemBox) -> [MP4MemBox] {
        var result: [MP4MemBox] = []
        var pos = 8
        while pos + 8 <= box.raw.count {
            guard let size32 = MP4Endian.u32BE(box.raw, pos),
                  size32 >= 8,
                  pos + Int(size32) <= box.raw.count,
                  let type = String(bytes: box.raw[(pos + 4)..<(pos + 8)], encoding: .ascii) else { break }
            let size = size32 == 1
                ? (MP4Endian.u64BE(box.raw, pos + 8) ?? Int64(box.raw.count - pos))
                : size32
            let boxSize = min(Int(size), box.raw.count - pos)
            guard boxSize >= 8 else { break }
            result.append(MP4MemBox(type: type, raw: Array(box.raw[pos..<(pos + boxSize)])))
            pos += boxSize
        }
        return result
    }

    static func first(_ type: String, in boxes: [MP4MemBox]) -> MP4MemBox? {
        boxes.first { $0.type == type }
    }
}
