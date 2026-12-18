import Foundation
import RecoverDCore

enum ArchiveCarver {
    static func resolve(extension ext: String, start: Int64, cap: Int64, reader: any RawBlockReader) async throws
        -> (size: Int64, complete: Bool)? {
        if ext == "zip" {
            let zip = try await resolveZIP(start: start, cap: cap, reader: reader)
            return zip.map { ($0.size, $0.complete) }
        }
        guard ext == "gif", var input = await ArchiveWindow(start: start, cap: cap, reader: reader) else { return nil }
        return try await gif(&input)
    }

    static func resolveZIP(start: Int64, cap: Int64, reader: any RawBlockReader) async throws
        -> (size: Int64, complete: Bool, subtype: String?)? {
        guard let input = await ArchiveWindow(start: start, cap: cap, reader: reader) else { return nil }
        var walker = ZIPWalker(input: input)
        return try await walker.resolve()
    }

    private static func gif(_ input: inout ArchiveWindow) async throws -> (Int64, Bool)? {
        func tableSize(_ packed: UInt8) -> Int {
            packed & 0x80 == 0 ? 0 : 6 << Int(packed & 7)
        }
        guard let header = try await input.bytes(at: 0, count: 13, { b in
            (b.prefix(6).elementsEqual("GIF87a".utf8) || b.prefix(6).elementsEqual("GIF89a".utf8),
             b.u16(6), b.u16(8), b[10])
        }), header.0, header.1 > 0, header.2 > 0 else { return nil }
        let global = tableSize(header.3)
        var cursor = 13 + global
        var partial: (Int64, Bool)?
        while let kind = try await input.bytes(at: cursor, count: 1, { $0[0] }) {
            switch kind {
            case 0x3B:
                return partial == nil ? nil : (Int64(cursor + 1), true)
            case 0x21:
                guard let ext = try await input.bytes(at: cursor, count: 3, { ($0[1], $0[2]) }) else { return partial }
                switch ext.0 {
                case 0xF9:
                    guard ext.1 == 4, try await input.bytes(at: cursor + 7, count: 1, { $0[0] }) == 0 else { return partial }
                    cursor += 8
                    continue
                case 0x01 where ext.1 != 12, 0xFF where ext.1 != 11:
                    return partial
                default:
                    cursor += 2
                }
            case 0x2C:
                guard let image = try await input.bytes(at: cursor, count: 10, { b in
                    (b.u16(1), b.u16(3), b.u16(5), b.u16(7), b[9])
                }), image.2 > 0, image.3 > 0, image.0 + image.2 <= header.1, image.1 + image.3 <= header.2,
                      global > 0 || tableSize(image.4) > 0 else { return partial }
                cursor += 10 + tableSize(image.4)
                guard let bits = try await input.bytes(at: cursor, count: 1, { $0[0] }),
                      (2...8).contains(bits) else { return partial }
                cursor += 1
            default:
                return partial
            }
            let first = cursor
            while true {
                guard let block = try await input.bytes(at: cursor, count: 1, { b in
                    var position = 0
                    while position < b.count {
                        let length = Int(b[position])
                        position += length + 1
                        if length == 0 { return (position, true) }
                    }
                    return (position, false)
                }) else { return partial }
                cursor += block.0
                if block.1 { break }
            }
            if kind == 0x2C {
                guard cursor > first + 1 else { return partial }
                partial = (Int64(cursor), false)
            }
        }
        return partial
    }
}

struct ArchiveWindow {
    let start: Int64
    let length: Int
    let reader: any RawBlockReader
    private var buffer: SecureData?
    private var origin = 0

    init?(start: Int64, cap: Int64, reader: any RawBlockReader) async {
        let total = await reader.totalSize
        guard start >= 0, start < total, cap > 0 else { return nil }
        self.reader = reader
        self.start = start
        self.length = Int(min(cap, total - start, 4 * 1024 * 1024 * 1024))
    }

    mutating func bytes<T>(at position: Int, count: Int, _ body: (UnsafeRawBufferPointer) -> T) async throws -> T? {
        try Task.checkCancellation()
        guard position >= 0, count > 0, count <= length - position else { return nil }
        if position < origin || position + count > origin + (buffer?.count ?? 0) {
            origin = position
            buffer = try await reader.read(at: start + Int64(position), count: min(length - position, max(count, 65536)))
        }
        let offset = position - origin
        guard let buffer, buffer.count >= offset + count else { return nil }
        return buffer.withUnsafeBytes { b in
            guard b.count >= offset + count else { return nil }
            return body(UnsafeRawBufferPointer(rebasing: b[offset..<min(b.count, length - origin)]))
        }
    }
}

extension UnsafeRawBufferPointer {
    fileprivate func u16(_ at: Int) -> Int {
        Int(UInt16(littleEndian: loadUnaligned(fromByteOffset: at, as: UInt16.self)))
    }

    fileprivate func u32(_ at: Int) -> Int {
        Int(UInt32(littleEndian: loadUnaligned(fromByteOffset: at, as: UInt32.self)))
    }

    fileprivate func u64(_ at: Int) -> Int {
        Int(clamping: UInt64(littleEndian: loadUnaligned(fromByteOffset: at, as: UInt64.self)))
    }
}

private struct ZIPWalker {
    var input: ArchiveWindow

    private struct Member: Equatable {
        let flags: Int
        let method: Int
        let nameHash: Int
        var crc: Int
        var compressed: Int
        var original: Int
    }

    private struct Header {
        var member: Member
        let offset: Int
        let end: Int
        let zip64: Bool
        let part: String?
    }

    mutating func resolve() async throws -> (size: Int64, complete: Bool, subtype: String?)? {
        var cursor = 0
        var members: [Int: Member] = [:]
        var parts: Set<String> = []
        while members.count < 262144, var record = try await header(at: cursor, central: false) {
            if record.member.flags & 8 != 0 {
                guard let end = try await descriptor(for: &record) else { break }
                members[cursor] = record.member
                cursor = end
            } else {
                guard record.member.compressed <= input.length - record.end else { break }
                members[cursor] = record.member
                cursor = record.end + record.member.compressed
            }
            if let part = record.part { parts.insert(part) }
        }
        guard !members.isEmpty else { return nil }
        let localEnd = cursor
        let count = members.count
        while !members.isEmpty {
            guard let entry = try await header(at: cursor, central: true),
                  members.removeValue(forKey: entry.offset) == entry.member else { return (Int64(localEnd), false, nil) }
            cursor = entry.end
        }
        guard let end = try await endOfDirectory(at: cursor, offset: localEnd, count: count) else {
            return (Int64(cursor), false, nil)
        }
        let packages = parts.intersection(["docx", "xlsx", "pptx"])
        let subtype = parts.contains("types") && packages.count == 1 && !parts.contains("macro") ? packages.first : nil
        return (Int64(end), true, subtype)
    }

    private mutating func header(at pos: Int, central: Bool) async throws -> Header? {
        let fixed = central ? 46 : 30
        let delta = central ? 2 : 0
        let signature = central ? 0x02014B50 : 0x04034B50
        guard let lengths = try await input.bytes(at: pos, count: fixed, { b in
            (b.u32(0), b.u16(26 + delta), b.u16(28 + delta), central ? b.u16(32) : 0)
        }), lengths.0 == signature, lengths.1 > 0, lengths.1 <= 4096 else { return nil }
        let required = fixed + lengths.1 + lengths.2
        let end = pos + required + lengths.3
        guard end <= input.length else { return nil }
        return try await input.bytes(at: pos, count: required, { b -> Header? in
            let version = b.u16(4 + delta)
            let flags = b.u16(6 + delta)
            let method = b.u16(8 + delta)
            guard (10...63).contains(version), flags & 0xC010 == 0,
                  (0...10).contains(method) || (12...14).contains(method) || (18...20).contains(method)
                  || (93...99).contains(method), !central || b.u16(34) == 0 else { return nil }
            let name = UnsafeRawBufferPointer(rebasing: b[fixed..<(fixed + lengths.1)])
            guard !name.contains(0) else { return nil }
            var hash = Hasher()
            hash.combine(bytes: name)
            var compressed = b.u32(18 + delta)
            var original = b.u32(22 + delta)
            var offset = central ? b.u32(42) : pos
            let zip64 = compressed == 0xFFFF_FFFF || original == 0xFFFF_FFFF
            if zip64 || offset == 0xFFFF_FFFF {
                var field = fixed + lengths.1
                while field + 4 <= required, b.u16(field) != 1 {
                    field += 4 + b.u16(field + 2)
                }
                guard field + 4 <= required else { return nil }
                let stop = field + 4 + b.u16(field + 2)
                guard stop <= required else { return nil }
                field += 4
                if original == 0xFFFF_FFFF {
                    guard field + 8 <= stop else { return nil }
                    original = b.u64(field)
                    field += 8
                }
                if compressed == 0xFFFF_FFFF {
                    guard field + 8 <= stop else { return nil }
                    compressed = b.u64(field)
                    field += 8
                }
                if offset == 0xFFFF_FFFF {
                    guard field + 8 <= stop else { return nil }
                    offset = b.u64(field)
                }
            }
            guard method != 0 || flags & 9 != 0 || compressed == original else { return nil }
            let member = Member(flags: flags, method: method, nameHash: hash.finalize(),
                                crc: b.u32(14 + delta), compressed: compressed, original: original)
            let part: String?
            if name.elementsEqual("[Content_Types].xml".utf8) { part = "types" }
            else if name.elementsEqual("word/document.xml".utf8) { part = "docx" }
            else if name.elementsEqual("xl/workbook.xml".utf8) { part = "xlsx" }
            else if name.elementsEqual("ppt/presentation.xml".utf8) { part = "pptx" }
            else if name.suffix(15).elementsEqual("/vbaProject.bin".utf8) { part = "macro" }
            else { part = nil }
            return Header(member: member, offset: offset, end: end, zip64: zip64, part: part)
        }) ?? nil
    }

    private struct Descriptor {
        let crc: Int
        let compressed: Int
        let original: Int
        let end: Int
    }

    private mutating func descriptor(for header: inout Header) async throws -> Int? {
        let wide = header.zip64
        let size = wide ? 20 : 12
        let start = header.end
        guard header.member.compressed <= input.length - start else { return nil }
        var pos = start + header.member.compressed
        let stop = min(input.length, pos + (header.member.compressed == 0 ? 64 * 1024 * 1024 : size + 8))
        while stop - pos >= size + 4 {
            let count = min(stop - pos, 65536)
            let origin = pos
            guard let result = try await input.bytes(at: origin, count: count, { b -> Descriptor? in
                for index in 0...(count - size - 4) {
                    let signed = b[index] == 0x50 && b.u32(index) == 0x08074B50
                    let next = index + size
                    if !signed && b[next] != 0x50 { continue }
                    if !signed && b.u32(next) != 0x04034B50 && b.u32(next) != 0x02014B50 { continue }
                    let at = index + (signed ? 4 : 0)
                    let compressed = wide ? b.u64(at + 4) : b.u32(at + 4)
                    guard compressed == origin + index - start else {
                        if !signed { return nil }
                        continue
                    }
                    let original = wide ? b.u64(at + 12) : b.u32(at + 8)
                    return Descriptor(crc: b.u32(at), compressed: compressed, original: original, end: origin + at + size)
                }
                return Descriptor(crc: 0, compressed: 0, original: 0, end: 0)
            }), let descriptor = result else { return nil }
            if descriptor.end > 0 {
                guard header.member.method != 0 || header.member.flags & 1 != 0
                        || descriptor.compressed == descriptor.original else { return nil }
                header.member.crc = descriptor.crc
                header.member.compressed = descriptor.compressed
                header.member.original = descriptor.original
                return descriptor.end
            }
            pos += count - size - 3
        }
        return nil
    }

    private mutating func endOfDirectory(at position: Int, offset: Int, count: Int) async throws -> Int? {
        let size = position - offset
        var pos = position
        let zip64 = try await input.bytes(at: pos, count: 4, { $0.u32(0) }) == 0x06064B50
        if zip64 {
            guard let size64 = try await input.bytes(at: pos, count: 56, { b in
                b.u32(16) == 0 && b.u32(20) == 0 && b.u64(24) == count && b.u64(32) == count
                    && b.u64(40) == size && b.u64(48) == offset ? b.u64(4) : 0
            }), size64 >= 44, size64 <= input.length - pos - 12 else { return nil }
            pos += size64 + 12
            guard try await input.bytes(at: pos, count: 20, { b in
                b.u32(0) == 0x07064B50 && b.u32(4) == 0 && b.u64(8) == position && b.u32(16) == 1
            }) == true else { return nil }
            pos += 20
        }
        guard let comment = try await input.bytes(at: pos, count: 22, { b -> Int in
            func matches(_ actual: Int, _ expected: Int, _ sentinel: Int) -> Bool {
                actual == expected || (zip64 && actual == sentinel)
            }
            guard b.u32(0) == 0x06054B50, b.u32(4) == 0,
                  matches(b.u16(8), count, 0xFFFF), matches(b.u16(10), count, 0xFFFF),
                  matches(b.u32(12), size, 0xFFFF_FFFF), matches(b.u32(16), offset, 0xFFFF_FFFF) else { return -1 }
            return b.u16(20)
        }), comment >= 0, pos + 22 + comment <= input.length else { return nil }
        return pos + 22 + comment
    }
}
