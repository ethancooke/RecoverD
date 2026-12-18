import Foundation
import RecoverDCore

enum CameraRawCarver {
    typealias Match = (size: Int64, complete: Bool, ext: String, name: String, preview: ByteRange?)

    static func resolve(extension ext: String, start: Int64, cap: Int64, reader: any RawBlockReader) async throws -> Match? {
        guard start >= 0, cap >= 8, cap <= Int64.max - start else { return nil }
        let available = await reader.totalSize - start
        guard available >= 8 else { return nil }
        let source = Source(start: start, limit: min(cap, available), reader: reader)
        switch ext {
        case "raf": return try await raf(source)
        case "x3f": return try await x3f(source)
        case "tiff", "orf", "rw2", "cr2": return try await tiff(source)
        default: return nil
        }
    }

    private struct Source {
        let start: Int64
        let limit: Int64
        let reader: any RawBlockReader

        func bytes(_ offset: Int64, _ count: Int) async throws -> [UInt8] {
            try Task.checkCancellation()
            guard count > 0, offset >= 0, offset <= limit - Int64(count) else { return [] }
            let data = try await reader.read(at: start + offset, count: count)
            defer { data.wipe() }
            return data.count == count ? data.withUnsafeBytes { Array($0) } : []
        }

        func jpeg(_ offset: Int64, _ length: Int64) async throws -> ByteRange? {
            guard offset >= 8, length >= 12, length <= limit - offset else { return nil }
            let prefix = try await bytes(offset, 4)
            guard prefix.starts(with: [0xFF, 0xD8, 0xFF]), SignatureFileCarver.jpegMarkerBytes.contains(prefix[3]) else { return nil }
            let tailSize = Int(min(16, length))
            let tail = try await bytes(offset + length - Int64(tailSize), tailSize)
            guard let end = tail.lastIndex(of: 0xD9), end > 0, tail[end - 1] == 0xFF else { return nil }
            return ByteRange(offset: offset, length: length - Int64(tailSize - end - 1))
        }
    }

    private struct Order {
        let big: Bool

        func short(_ a: [UInt8], _ i: Int) -> Int {
            big ? Int(a[i]) << 8 | Int(a[i + 1]) : Int(a[i + 1]) << 8 | Int(a[i])
        }

        func long(_ a: [UInt8], _ i: Int) -> Int64 {
            let first = Int64(short(a, i)), second = Int64(short(a, i + 2))
            return big ? first << 16 | second : second << 16 | first
        }
    }

    private static func raf(_ source: Source) async throws -> Match? {
        let h = try await source.bytes(0, 108)
        guard h.starts(with: "FUJIFILMCCD-RAW ".utf8) else { return nil }
        let order = Order(big: true)
        var end: Int64 = 108
        var raw = false
        var complete = true
        var preview: ByteRange?
        for slot in [84, 92, 100] {
            let offset = order.long(h, slot), length = order.long(h, slot + 4)
            guard offset >= end, length > 0, offset < source.limit else {
                complete = false
                continue
            }
            if slot == 84 {
                preview = try await source.jpeg(offset, length)
                if preview == nil { complete = false }
            }
            if slot == 100 {
                guard length >= 32, length <= 512 * 1024 * 1024 else {
                    complete = false
                    continue
                }
                raw = true
            }
            if offset + length > source.limit { complete = false }
            end = min(offset + length, source.limit)
        }
        guard raw || preview != nil else { return nil }
        return (end, complete && raw, "raf", "Fujifilm RAW", preview)
    }

    private static func dimensions(_ width: Int64, _ height: Int64) -> Bool {
        (1...1_000_000).contains(width) && (1...1_000_000).contains(height)
    }

    private static func x3f(_ source: Source) async throws -> Match? {
        let header = try await source.bytes(0, 40)
        let order = Order(big: false)
        guard header.starts(with: "FOVb".utf8), (2...4).contains(order.short(header, 6)),
              dimensions(order.long(header, 28), order.long(header, 32)) else { return nil }
        var pos: Int64 = 40
        var attempts = 0
        while pos + 28 <= source.limit && attempts < 32 {
            try Task.checkCancellation()
            let count = Int(min(512 * 1024, source.limit - pos))
            let block = try await source.reader.read(at: source.start + pos, count: count)
            defer { block.wipe() }
            guard block.count == count else { return nil }
            let found = block.withUnsafeBytes { buf -> Int? in
                for i in stride(from: 0, through: count - 4, by: 4) {
                    if buf[i] == 83, buf[i + 1] == 69, buf[i + 2] == 67, buf[i + 3] == 100 { return i }
                }
                return nil
            }
            guard let found else { pos += Int64(count); continue }
            let at = pos + Int64(found)
            attempts += 1
            pos = at + 4
            let directory = try await source.bytes(at, 12)
            guard directory.count == 12, (2...4).contains(order.short(directory, 6)) else { continue }
            let entries = Int(order.long(directory, 8))
            guard (1...256).contains(entries) else { continue }
            let table = try await source.bytes(at + 12, entries * 12 + 4)
            guard !table.isEmpty, order.long(table, entries * 12) == at else { continue }
            var preview: ByteRange?
            var image = false
            var valid = true
            for i in stride(from: 0, to: entries * 12, by: 12) {
                let off = order.long(table, i), len = order.long(table, i + 4)
                guard off >= 40, off % 4 == 0, len >= 8, off + len <= at else { valid = false; break }
                let kind = table[(i + 8)..<(i + 12)]
                guard kind.elementsEqual("IMAG".utf8) || kind.elementsEqual("IMA2".utf8), len > 28 else { continue }
                let section = try await source.bytes(off, 28)
                guard section.starts(with: "SECi".utf8),
                      dimensions(order.long(section, 16), order.long(section, 20)) else { valid = false; break }
                image = true
                if order.long(section, 12) == 18, len - 28 > preview?.length ?? 0,
                   let range = try await source.jpeg(off + 28, len - 28) { preview = range }
            }
            if valid && image { return (at + 12 + Int64(table.count), true, "x3f", "Sigma RAW", preview) }
        }
        return nil
    }

    private static func tiff(_ source: Source) async throws -> Match? {
        let header = try await source.bytes(0, 16)
        guard header.count == 16 else { return nil }
        let order = Order(big: header[0] == 0x4D)
        let format: (String, String)
        switch Array(header.prefix(4)) {
        case [73, 73, 42, 0], [77, 77, 0, 42]:
            format = header[8..<12].elementsEqual([67, 82, 2, 0]) ? ("cr2", "Canon RAW") : ("tiff", "TIFF image")
        case [73, 73, 82, 79], [73, 73, 82, 83], [77, 77, 79, 82]: format = ("orf", "Olympus RAW")
        case [73, 73, 85, 0]: format = ("rw2", "Panasonic RAW")
        default: return nil
        }
        var pending = [order.long(header, 4)]
        if format.0 == "cr2" { pending.append(order.long(header, 12)) }
        var visited = Set<Int64>()
        var state = ImageState()
        var budget = 4 * 1024 * 1024
        while let at = pending.popLast() {
            guard visited.count < 64 else { state.complete = false; break }
            guard at != 0, visited.insert(at).inserted else { continue }
            guard at >= 8 else { state.complete = false; continue }
            let count = try await source.bytes(at, 2)
            guard !count.isEmpty else { state.complete = false; continue }
            let n = order.short(count, 0)
            guard (1...4096).contains(n) else { state.complete = false; continue }
            let body = try await source.bytes(at + 2, n * 12 + 4)
            guard !body.isEmpty else { state.complete = false; continue }
            let end = at + 2 + Int64(body.count)
            state.end = max(state.end, end)
            let next = order.long(body, n * 12)
            if next != 0 { pending.append(next) }
            var fields: [Int: [Int64]] = [:]
            for i in stride(from: 0, to: n * 12, by: 12) {
                let tag = order.short(body, i), type = order.short(body, i + 2)
                let count = Int(order.long(body, i + 4))
                let unit: Int
                switch type {
                case 1, 2, 6, 7: unit = 1
                case 3, 8: unit = 2
                case 4, 9, 11, 13: unit = 4
                case 5, 10, 12, 16, 17, 18: unit = 8
                default: continue
                }
                guard count > 0 else { continue }
                let size = count * unit
                let off = order.long(body, i + 8)
                if size > 4 {
                    guard off >= 8, off + Int64(size) <= source.limit else { state.complete = false; continue }
                    state.end = max(state.end, off + Int64(size))
                }
                if tag == 50706, type == 1, count == 4, body[i + 8] == 1 { state.dng = true }
                if tag == 46, format.0 == "rw2", type == 7, size > 4 {
                    if let range = try await source.jpeg(off, Int64(size)) { state.keep(range) }
                    continue
                }
                if tag == 271, type == 2, count <= 128, at == order.long(header, 4) {
                    let string = size <= 4 ? Array(body[(i + 8)..<(i + 8 + size)]) : try await source.bytes(off, size)
                    state.make = String(decoding: string.prefix(while: { $0 != 0 }), as: UTF8.self).uppercased()
                    continue
                }
                switch tag {
                case 2, 3, 256, 257, 259, 262, 273, 279, 280, 324, 325, 330, 513, 514, 34665, 34853, 40965: break
                default: continue
                }
                guard type == 3 || type == 4 || type == 13 else { continue }
                guard size <= budget, count <= 262144 else { state.complete = false; continue }
                budget -= size
                let data = size <= 4 ? Array(body[(i + 8)..<(i + 8 + size)]) : try await source.bytes(off, size)
                guard data.count == size else { state.complete = false; continue }
                let values = stride(from: 0, to: size, by: unit).map { p in
                    unit == 2 ? Int64(order.short(data, p)) : order.long(data, p)
                }
                if [330, 34665, 34853, 40965].contains(tag) {
                    if pending.count + values.count <= 64 { pending.append(contentsOf: values) }
                    else { state.complete = false }
                } else {
                    fields[tag] = values
                }
            }
            try await state.record(fields, rw2: format.0 == "rw2", directory: at..<end, source: source)
        }
        guard state.payload || state.preview != nil else { return nil }
        let type = state.format(default: format)
        return (state.end, state.complete && state.payload, type.0, type.1, state.preview)
    }

    private struct ImageState {
        var payload = false
        var end: Int64 = 0
        var complete = true
        var make = ""
        var dng = false
        var raw = false
        var preview: ByteRange?

        mutating func keep(_ range: ByteRange) {
            if range.length > preview?.length ?? 0 { preview = range }
        }

        func format(default original: (String, String)) -> (String, String) {
            guard original.0 == "tiff" else { return original }
            if dng { return ("dng", "Digital Negative") }
            if raw && make.hasPrefix("NIKON") { return ("nef", "Nikon RAW") }
            if raw && make.hasPrefix("SONY") { return ("arw", "Sony RAW") }
            return original
        }

        mutating func record(_ fields: [Int: [Int64]], rw2: Bool, directory: Range<Int64>, source: Source) async throws {
            let width = fields[256]?.first ?? (rw2 ? fields[2]?.first : nil) ?? 0
            let height = fields[257]?.first ?? (rw2 ? fields[3]?.first : nil) ?? 0
            let compression = fields[259]?.first ?? 1
            let sensor = [32803, 34892].contains(fields[262]?.first ?? 0) || [34713, 32767].contains(compression)
            if sensor { raw = true }
            if let off = fields[513]?.first, let length = fields[514]?.first {
                if let jpg = try await source.jpeg(off, length) {
                    keep(jpg)
                    end = max(end, off + length)
                } else { complete = false }
            }
            let strip = rw2 ? fields[280] ?? fields[273] : fields[273]
            let pairs = [(strip, fields[279]), (fields[324], fields[325])]
            for (offsets, lengths) in pairs {
                guard offsets != nil || lengths != nil else { continue }
                guard let offsets, let lengths, dimensions(width, height) else { complete = false; continue }
                if offsets.count != lengths.count { complete = false }
                for (off, length) in zip(offsets, lengths) {
                    guard off >= 8, off < source.limit, length > 0, length <= width * height * 16 + 65536,
                          !directory.overlaps(off..<(off + length)) else {
                        complete = false
                        continue
                    }
                    payload = true
                    end = max(end, min(source.limit, off + length))
                    if off + length > source.limit { complete = false }
                    if offsets.count == 1, !sensor, [6, 7].contains(compression),
                       let jpg = try await source.jpeg(off, length) { keep(jpg) }
                }
            }
        }
    }
}
