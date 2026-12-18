import Foundation
import RecoverDCore

public enum AVIRecovery {
    public static let inputLimit: Int64 = 128 * 1024 * 1024

    static func size(of file: RecoverableFile, total: Int64, reader: any RawBlockReader) async throws -> (size: Int64, partial: Bool) {
        if file.isLowConfidence {
            let limit = min(file.size, inputLimit)
            var position: Int64 = 12
            var inMovie = false
            var lastFrame: Int64 = 0
            for _ in 0..<65_536 {
                try Task.checkCancellation()
                guard position + 12 <= limit else { break }
                let data = try await reader.read(at: file.byteOffset + position, count: 12)
                defer { data.wipe() }
                guard data.count == 12 else { break }
                let (tag, size, kind) = data.withUnsafeBytes { (fourCC($0, 0), length($0, 4), fourCC($0, 8)) }
                if !inMovie && tag == "LIST" && kind == "movi" {
                    position += 12
                    inMovie = true
                    continue
                }
                let next = position + 8 + Int64(size + size % 2)
                guard next <= limit else { break }
                if inMovie {
                    guard ["dc", "db", "wb"].contains(String(tag.suffix(2))),
                          tag.prefix(2).allSatisfy(\.isNumber) else { break }
                    if tag.hasSuffix("dc") || tag.hasSuffix("db") { lastFrame = next }
                } else if tag != "LIST" && tag != "JUNK" && tag != "PAD " {
                    break
                }
                position = next
            }
            return (lastFrame > 0 ? lastFrame : limit, lastFrame > 0)
        }

        var end = file.byteOffset + file.size
        while total - end >= 12 {
            try Task.checkCancellation()
            let pos = end + (end - file.byteOffset) % 2
            let header = try await reader.read(at: pos, count: 12)
            defer { header.wipe() }
            guard header.count == 12 else { break }
            let size = header.withUnsafeBytes { bytes -> Int64 in
                guard fourCC(bytes, 0) == "RIFF", fourCC(bytes, 8) == "AVIX" else { return 0 }
                return Int64(length(bytes, 4)) + 8
            }
            guard size >= 12, size <= total - pos else { break }
            end = pos + size
        }
        return (end - file.byteOffset, false)
    }

    private typealias Format = (stream: String, width: Int, height: Int, scale: Int, rate: Int)

    private static func motionJPEG(_ bytes: UnsafeRawBufferPointer, frameLimit: Int) throws -> (Format, [Range<Int>]) {
        guard bytes.count >= 12, fourCC(bytes, 0) == "RIFF", fourCC(bytes, 8) == "AVI " else {
            throw RecoverDError.carvingFailed("No AVI header found.")
        }
        var format: Format?
        var frames: [Range<Int>] = []
        var streamNumber = 0

        func visit(_ start: Int, _ end: Int, _ parent: String) throws {
            var pos = start
            var timing: (Int, Int)?
            while pos + 8 <= end, frames.count < frameLimit {
                try Task.checkCancellation()
                let tag = fourCC(bytes, pos)
                let size = length(bytes, pos + 4)
                let data = pos + 8
                let next = data + size
                if tag == "LIST", data + 4 <= end {
                    let kind = fourCC(bytes, data)
                    let bound = kind == "movi" && size <= 4 ? end : min(next, end)
                    switch (parent, kind) {
                    case ("AVI ", "hdrl"), ("AVI ", "movi"), ("movi", "rec "):
                        try visit(data + 4, bound, kind)
                        if kind == "movi" { return }
                    case ("hdrl", "strl"):
                        try visit(data + 4, bound, kind)
                        streamNumber += 1
                    default: break
                    }
                } else if next <= end {
                    if parent == "strl" && tag == "strh" && size >= 56 && fourCC(bytes, data) == "vids" {
                        timing = (length(bytes, data + 20), length(bytes, data + 24))
                    } else if parent == "strl", tag == "strf", size >= 40, format == nil,
                              let (scale, rate) = timing, scale > 0, rate > 0,
                              fourCC(bytes, data + 16).uppercased() == "MJPG" {
                        let width = length(bytes, data + 4)
                        let height = length(bytes, data + 8)
                        guard (1...16384).contains(width), (1...16384).contains(height) else { return }
                        format = (String(format: "%02d", streamNumber), width, height, scale, rate)
                    } else if parent == "movi" || parent == "rec " {
                        guard let format else { return }
                        if tag == format.stream + "dc" || tag == format.stream + "db" {
                            if size >= 16, bytes[data] == 0xFF, bytes[data + 1] == 0xD8, bytes[data + 2] == 0xFF,
                               bytes[next - 2] == 0xFF, bytes[next - 1] == 0xD9 {
                                frames.append(data..<next)
                            }
                        } else if !tag.hasSuffix("wb") && tag != "JUNK" && !tag.hasPrefix("ix") {
                            break
                        }
                    }
                }
                pos = next + size % 2
            }
        }

        let declared = length(bytes, 4) + 8
        try visit(12, declared > 12 ? min(declared, bytes.count) : bytes.count, "AVI ")
        guard let format, !frames.isEmpty else {
            throw RecoverDError.carvingFailed("No complete Motion JPEG frames found with a usable AVI header.")
        }
        return (format, frames)
    }

    public static func firstJPEGFrame(_ reader: FileContentReader) async throws -> SecureData {
        let input = try await reader.readAll(maxLength: 1024 * 1024)
        defer { input.wipe() }
        try Task.checkCancellation()
        return try input.withUnsafeBytes { bytes in
            let (_, frames) = try motionJPEG(bytes, frameLimit: 1)
            let range = frames[0]
            let out = UnsafeMutableRawBufferPointer.allocate(byteCount: range.count, alignment: 16)
            out.copyBytes(from: bytes[range])
            return SecureData(owning: out)
        }
    }

    public static func salvage(_ reader: FileContentReader) async throws -> (data: SecureData, frames: Int) {
        let input = try await reader.readAll(maxLength: inputLimit)
        defer { input.wipe() }
        try Task.checkCancellation()
        return try input.withUnsafeBytes { bytes in
            let (format, frames) = try motionJPEG(bytes, frameLimit: 250_000)
            let peak = frames.map(\.count).max() ?? 0
            let interval = min(0xFFFF_FFFF, (1_000_000 * format.scale + format.rate / 2) / format.rate)
            let dimensions = format.width | (format.height << 16)
            let main = words([interval, 0, 0, 16, frames.count, 0, 1, peak, format.width, format.height, 0, 0, 0, 0])
            let stream = Array("vidsMJPG".utf8) + words([0, 0, 0, format.scale, format.rate, 0, frames.count, peak, 0xFFFF_FFFF, 0, 0, dimensions])
            var bitmap = words([40, format.width, format.height, 0x0018_0001])
            bitmap += Array("MJPG".utf8) + words([format.width * format.height * 3, 0, 0, 0, 0])
            let streamList = chunk("LIST", Array("strl".utf8) + chunk("strh", stream) + chunk("strf", bitmap))
            let headerList = chunk("LIST", Array("hdrl".utf8) + chunk("avih", main) + streamList)
            let movieSize = frames.reduce(4) { $0 + 8 + $1.count + $1.count % 2 }
            let indexSize = 16 * frames.count
            let size = 12 + headerList.count + 8 + movieSize + 8 + indexSize
            let out = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
            var transferred = false
            defer { if !transferred { SecureData(owning: out).wipe() } }
            var cursor = 0
            func write(_ data: [UInt8]) {
                out[cursor..<(cursor + data.count)].copyBytes(from: data)
                cursor += data.count
            }
            write(Array("RIFF".utf8) + words([size - 8]) + Array("AVI ".utf8))
            write(headerList)
            write(Array("LIST".utf8) + words([movieSize]) + Array("movi".utf8))
            var index: [UInt8] = []
            index.reserveCapacity(indexSize)
            let base = cursor - 4
            for frame in frames {
                try Task.checkCancellation()
                index += Array("00dc".utf8) + words([16, cursor - base, frame.count])
                write(Array("00dc".utf8) + words([frame.count]))
                out[cursor..<(cursor + frame.count)].copyBytes(from: bytes[frame])
                cursor += frame.count
                if frame.count % 2 != 0 { write([0]) }
            }
            write(chunk("idx1", index))
            guard cursor == size else { throw RecoverDError.invalidRange }
            transferred = true
            return (SecureData(owning: out), frames.count)
        }
    }

    private static func length(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Int {
        Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }

    private static func fourCC(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> String {
        String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
    }

    private static func words(_ values: [Int]) -> [UInt8] {
        values.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    }

    private static func chunk(_ tag: String, _ body: [UInt8]) -> [UInt8] {
        Array(tag.utf8) + words([body.count]) + body
    }
}
