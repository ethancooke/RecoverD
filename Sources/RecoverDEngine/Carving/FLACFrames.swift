import Foundation
import RecoverDCore

extension AudioCarver {
    private struct StreamInfo {
        let maxBlock: Int
        let maxBytes: Int
        let channels: Int
        let depth: Int
        let samples: Int
        let rate: Int

        init?(_ b: UnsafeRawBufferPointer) {
            guard b.prefix(4).elementsEqual("fLaC".utf8), b[4] & 127 == 0,
                  b[5] == 0, b[6] == 0, b[7] == 34 else { return nil }
            let minimum = Int(b[8]) << 8 | Int(b[9])
            maxBlock = Int(b[10]) << 8 | Int(b[11])
            let largest = Int(b[15]) << 16 | Int(b[16]) << 8 | Int(b[17])
            let packed = UInt64(bigEndian: b.loadUnaligned(fromByteOffset: 18, as: UInt64.self))
            rate = Int(packed >> 44)
            channels = Int(packed >> 41 & 7) + 1
            depth = Int(packed >> 36 & 31) + 1
            samples = Int(packed & 0xfffffffff)
            guard minimum >= 16, minimum <= maxBlock, rate > 0, depth >= 4 else { return nil }
            maxBytes = largest == 0 ? maxBlock * channels * ((depth + 7) / 8) + 4096 : largest
        }
    }

    static func flac(_ source: Window) async throws -> Match? {
        var input = source
        guard let info = try await input.inspect(0, 42, StreamInfo.init) else { return nil }
        var pos = 4
        var metadata = 0
        while true {
            guard metadata < 1024, let header = try await input.inspect(pos, 4, { b in
                UInt32(bigEndian: b.loadUnaligned(as: UInt32.self))
            }) else { return nil }
            let type = header >> 24 & 127
            guard type != 127, type != 0 || pos == 4 else { return nil }
            pos += 4 + Int(header & 0xffffff)
            metadata += 1
            if header >> 31 == 1 { break }
        }
        var samples = 0
        var frames = 0
        var variable: Bool?
        while pos < input.limit {
            let length = min(info.maxBytes, input.limit - pos)
            guard let frame = try await input.inspect(pos, length, { b -> Frame? in
                var bits = Bits(bytes: UnsafeRawBufferPointer(rebasing: b[..<length]))
                return bits.frame(info: info)
            }), frame.variable == (variable ?? frame.variable),
                  frame.number == (frame.variable ? samples : frames),
                  info.samples == 0 || samples + frame.block <= info.samples else { break }
            variable = frame.variable
            samples += frame.block
            frames += 1
            pos += frame.length
            if samples == info.samples { return (Int64(pos), true) }
        }
        return frames > 0 ? (Int64(pos), false) : nil
    }

    private static let footerTable: [UInt16] = (0..<256).map { n in
        var v = UInt16(n) << 8
        for _ in 0..<8 { v = v << 1 ^ (v >> 15 == 0 ? 0 : 0x8005) }
        return v
    }

    private struct Frame {
        let length: Int
        let block: Int
        let number: Int
        let variable: Bool
    }

    private struct Bits {
        let bytes: UnsafeRawBufferPointer
        var bit = 0

        mutating func read(_ count: Int) -> Int {
            guard bit + count <= bytes.count * 8 else { return -1 }
            var value = 0
            for _ in 0..<count {
                value = value << 1 | Int(bytes[bit >> 3] >> (7 - (bit & 7)) & 1)
                bit += 1
            }
            return value
        }

        mutating func unary() -> Int {
            let start = bit
            while bit < bytes.count * 8 {
                let shift = bit & 7
                let zeros = (bytes[bit >> 3] << shift).leadingZeroBitCount
                if zeros < 8 {
                    bit += zeros + 1
                    return bit - start - 1
                }
                bit += 8 - shift
            }
            return -1
        }

        mutating func channel(block: Int, depth: Int) -> Bool {
            guard read(1) == 0 else { return false }
            let kind = read(6)
            let flag = read(1)
            guard flag >= 0 else { return false }
            let wasted = flag == 1 ? unary() + 1 : 0
            let precision = depth - wasted
            guard precision > 0, wasted >= flag else { return false }
            switch kind {
            case 0: bit += precision
            case 1: bit += precision * block
            case 8...12, 32...63:
                let order = kind >= 32 ? kind - 31 : kind - 8
                guard block > order else { return false }
                bit += order * precision
                if kind >= 32 {
                    let width = read(4) + 1
                    guard (1...15).contains(width) else { return false }
                    bit += 5 + width * order
                }
                let method = read(2)
                let partitionOrder = read(4)
                guard (0...1).contains(method), partitionOrder >= 0 else { return false }
                let partitions = 1 << partitionOrder
                let count = block >> partitionOrder
                guard count * partitions == block, count > order else { return false }
                for i in 0..<partitions {
                    let n = count - (i == 0 ? order : 0)
                    let parameter = read(4 + method)
                    guard parameter >= 0 else { return false }
                    if parameter == (1 << (4 + method)) - 1 {
                        let width = read(5)
                        guard width >= 0 else { return false }
                        bit += n * width
                    } else {
                        for _ in 0..<n {
                            guard unary() >= 0 else { return false }
                            bit += parameter
                        }
                    }
                }
            default: return false
            }
            return bit <= bytes.count * 8
        }

        mutating func frame(info: StreamInfo) -> Frame? {
            guard bytes.count >= 8, bytes[0] == 255, bytes[1] & 0xfe == 0xf8, bytes[3] & 1 == 0 else { return nil }
            let variable = bytes[1] & 1 == 1
            let assignment = Int(bytes[3] >> 4)
            let channels = assignment < 8 ? assignment + 1 : 2
            let depth = [info.depth, 8, 12, 0, 16, 20, 24, 32][Int(bytes[3] >> 1 & 7)]
            guard assignment <= 10, channels == info.channels, depth == info.depth else { return nil }
            bit = 32
            let first = read(8)
            let extra = UInt8(truncatingIfNeeded: ~first).leadingZeroBitCount
            guard extra != 1, extra <= (variable ? 7 : 6) else { return nil }
            var number = first & (127 >> extra)
            for _ in 1..<max(1, extra) {
                let code = read(8)
                guard code & 192 == 128 else { return nil }
                number = number << 6 | (code & 63)
            }
            let blockCode = Int(bytes[2] >> 4)
            let block: Int
            switch blockCode {
            case 0: return nil
            case 1: block = 192
            case 2...5: block = 144 << blockCode
            case 6: block = read(8) + 1
            case 7: block = read(16) + 1
            default: block = 1 << blockCode
            }
            guard block > 0, block <= info.maxBlock else { return nil }
            let rateCode = Int(bytes[2] & 15)
            let rate: Int
            switch rateCode {
            case 12: rate = read(8) * 1000
            case 13: rate = read(16)
            case 14: rate = read(16) * 10
            case 15: return nil
            default: rate = [info.rate, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000][rateCode]
            }
            guard rate == info.rate else { return nil }
            var header: UInt8 = 0
            for byte in bytes.prefix(bit >> 3) {
                header ^= byte
                for _ in 0..<8 { header = header << 1 ^ (header >> 7 == 0 ? 0 : 7) }
            }
            guard read(8) == Int(header) else { return nil }
            for i in 0..<channels {
                let side = (assignment == 8 || assignment == 10) && i == 1 || assignment == 9 && i == 0
                guard channel(block: block, depth: depth + (side ? 1 : 0)) else { return nil }
            }
            guard read((8 - bit % 8) % 8) == 0 else { return nil }
            let length = bit / 8 + 2
            guard length <= bytes.count else { return nil }
            var crc: UInt16 = 0
            for byte in bytes.prefix(length) {
                crc = crc << 8 ^ footerTable[Int(crc >> 8) ^ Int(byte)]
            }
            guard crc == 0 else { return nil }
            return Frame(length: length, block: block, number: number, variable: variable)
        }
    }
}
