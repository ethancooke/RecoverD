import RecoverDCore

enum MPEGProgramCarver {
    static func resolve(start: Int64, cap: Int64, reader: any RawBlockReader) async throws -> (size: Int64, complete: Bool)? {
        guard start >= 0, cap >= 20 else { return nil }
        let total = await reader.totalSize
        guard start < total else { return nil }
        let limit = min(cap, total - start)
        var position: Int64 = 0
        var lastPacket: Int64 = 0
        var completed = false
        var stopped = false
        var awaitingPacket = false
        var version: UInt8?

        while !stopped, limit - position >= 4 {
            try Task.checkCancellation()
            let count = Int(min(limit - position, position == 0 ? 4096 : 256 * 1024))
            let block = try await reader.read(at: start + position, count: count)
            defer { block.wipe() }
            guard block.count > 0, block.count <= count else { break }
            let base = position
            let windowEnd = base + Int64(block.count)
            let bound = block.count < count ? windowEnd : limit
            block.withUnsafeBytes { bytes in
                while windowEnd - position >= 4 {
                    if position > base, windowEnd < bound, windowEnd - position < 48 { break }
                    let header = UnsafeRawBufferPointer(rebasing: bytes[Int(position - base)...])
                    guard header[0] == 0, header[1] == 0, header[2] == 1,
                          position != 0 || header[3] == 0xBA else { stopped = true; return }

                    switch header[3] {
                    case 0xB9:
                        if lastPacket > 0 && !awaitingPacket {
                            lastPacket = position + 4
                            completed = true
                        }
                        stopped = true
                        return
                    case 0xBA:
                        guard !awaitingPacket, let size = packSize(header) else { stopped = true; return }
                        let kind = header[4] >> 6
                        guard version == nil || version == kind else { stopped = true; return }
                        if lastPacket > 0, header.count >= size + 4,
                           header[size..<(size + 4)].elementsEqual([0, 0, 1, 0xBB]),
                           clockStartsAtZero(header) {
                            stopped = true
                            return
                        }
                        version = kind
                        awaitingPacket = true
                        position += Int64(size)
                    case 0xBB...0xFF:
                        guard header.count >= 6 else { stopped = true; return }
                        let length = Int(header[4]) * 256 + Int(header[5])
                        guard length > 0, bound - position >= Int64(6 + length) else { stopped = true; return }
                        let end = position + Int64(6 + length)
                        let body = UnsafeRawBufferPointer(rebasing: header[6..<min(header.count, 6 + length)])
                        switch header[3] {
                        case 0xBB:
                            guard length >= 6, length % 3 == 0, body.count >= 6,
                                  body[0] & 0x80 != 0, body[2] & 1 != 0, body[4] & 0x20 != 0 else {
                                stopped = true
                                return
                            }
                        case 0xBD, 0xC0...0xEF:
                            guard validMediaHeader(body, length: length) else { stopped = true; return }
                            lastPacket = end
                            awaitingPacket = false
                        case 0xBC, 0xBE, 0xBF, 0xF0...0xFF:
                            if lastPacket > 0 { lastPacket = end }
                            awaitingPacket = false
                        default:
                            stopped = true
                            return
                        }
                        position = end
                    default:
                        stopped = true
                        return
                    }
                    if lastPacket == 0 && position > 256 * 1024 { stopped = true; return }
                }
            }
            if position == base || block.count < count { break }
        }
        return lastPacket > 0 ? (lastPacket, completed) : nil
    }

    private static func clockStartsAtZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
        bytes[4..<9].elementsEqual([0x21, 0, 1, 0, 1]) || bytes[4..<10].elementsEqual([0x44, 0, 4, 0, 4, 1])
    }

    private static func packSize(_ bytes: UnsafeRawBufferPointer) -> Int? {
        guard bytes.count >= 12 else { return nil }
        if bytes[4] & 0xF1 == 0x21 {
            guard bytes[6] & 1 == 1, bytes[8] & 1 == 1, bytes[9] & 0x80 == 0x80,
                  bytes[11] & 1 == 1, bytes[9] != 0x80 || bytes[10] != 0 || bytes[11] != 1 else { return nil }
            return 12
        }
        guard bytes.count >= 14, bytes[4] & 0xC4 == 0x44, bytes[6] & 4 == 4,
              bytes[8] & 4 == 4, bytes[9] & 1 == 1, bytes[12] & 3 == 3, bytes[13] & 0xF8 == 0xF8,
              bytes[10] != 0 || bytes[11] != 0 || bytes[12] != 3 else { return nil }
        let size = 14 + Int(bytes[13] & 7)
        guard size <= bytes.count, bytes[14..<size].allSatisfy({ $0 == 0xFF }) else { return nil }
        return size
    }

    private static func validMediaHeader(_ bytes: UnsafeRawBufferPointer, length: Int) -> Bool {
        guard !bytes.isEmpty else { return false }
        func timestamp(_ offset: Int, prefix: UInt8) -> Bool {
            offset + 5 <= bytes.count && bytes[offset] & 0xF1 == prefix
                && bytes[offset + 2] & 1 == 1 && bytes[offset + 4] & 1 == 1
        }
        if bytes[0] & 0xC0 == 0x80 {
            guard bytes.count >= 3, 3 + Int(bytes[2]) < length else { return false }
            switch bytes[1] >> 6 {
            case 0: return true
            case 2: return bytes[2] >= 5 && timestamp(3, prefix: 0x21)
            case 3: return bytes[2] >= 10 && timestamp(3, prefix: 0x31) && timestamp(8, prefix: 0x11)
            default: return false
            }
        }
        var cursor = 0
        while cursor < min(16, bytes.count), bytes[cursor] == 0xFF { cursor += 1 }
        if cursor < bytes.count, bytes[cursor] & 0xC0 == 0x40 { cursor += 2 }
        guard cursor < bytes.count else { return false }
        switch bytes[cursor] >> 4 {
        case 2: return cursor + 5 < length && timestamp(cursor, prefix: 0x21)
        case 3: return cursor + 10 < length && timestamp(cursor, prefix: 0x31) && timestamp(cursor + 5, prefix: 0x11)
        default: return cursor + 1 < length && bytes[cursor] == 0x0F
        }
    }
}
