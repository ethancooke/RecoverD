import Foundation
import RecoverDCore

struct SignatureScanner {
    struct Hit {
        let index: Int
        let offset: Int64
        var brand: String?
        var riff: RecoverableFile?
    }

    let carver = SignatureFileCarver()
    private let signatures: [FileSignature]
    private var heads = [Int16](repeating: -1, count: 65536)
    private var links: [Int16]
    private let mp3: Int?

    init(options: CarveOptions) {
        signatures = carver.signatures(for: options)
        links = Array(repeating: -1, count: signatures.count)
        mp3 = signatures.firstIndex { $0.fileExtension == "mp3" }
        for (index, signature) in signatures.enumerated() {
            let prefix = Int(signature.magic[0]) << 8 | Int(signature.magic[1])
            links[index] = heads[prefix]
            heads[prefix] = Int16(index)
        }
    }

    subscript(_ hit: Hit) -> FileSignature { signatures[hit.index] }

    func hits(in bytes: UnsafeRawBufferPointer, base: Int64, total: Int64, overlap: Int, device: DeviceID, cursor: inout Int) -> [Hit] {
        var result: [Hit] = []
        var i = cursor
        let limit = base + Int64(bytes.count) < total ? bytes.count - overlap / 2 : bytes.count - 1
        scan: while i < limit {
            let first = bytes[i]
            if first == 0 || first == 0xFF, i + 8 <= bytes.count {
                let word = bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                if word == 0 || word == UInt64.max {
                    i += 6
                    continue
                }
            }
            let pos = i
            let second = bytes[i + 1]
            i += 1
            let absolute = base + Int64(pos)
            if first == 0xFF, second & 0xE6 == 0xE2, let mp3, AudioCarver.isMP3Header(bytes, at: pos) {
                result.append(Hit(index: mp3, offset: absolute))
                if result.count == 4096 { break }
                continue
            }
            var link = heads[Int(first) << 8 | Int(second)]
            while link >= 0 {
                let index = Int(link)
                link = links[index]
                let signature = signatures[index]
                let end = pos + signature.magic.count
                guard end <= bytes.count, bytes[pos..<end].elementsEqual(signature.magic) else { continue }
                if let allowed = signature.headerFollowSet {
                    guard end < bytes.count, allowed.contains(bytes[end]) else { continue }
                }
                var hit = Hit(index: index, offset: absolute)
                switch signature.container {
                case .riff:
                    guard pos + 12 <= bytes.count,
                          let file = parseRIFFFile(in: bytes, at: pos, absolute: absolute, total: total,
                                                   signature: signature, carver: carver, deviceID: device) else { continue }
                    hit.riff = file
                case .isoBMFF:
                    guard pos >= 4, pos + 8 <= bytes.count else { continue }
                    let size = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: pos - 4, as: UInt32.self))
                    let brand = bytes[end..<(end + 4)]
                    guard (16...4096).contains(size), brand.allSatisfy({ (0x20...0x7E).contains($0) }) else { continue }
                    hit = Hit(index: index, offset: absolute - 4, brand: String(decoding: brand, as: UTF8.self))
                case .tiff:
                    if pos >= 6, bytes[(pos - 6)..<pos].elementsEqual("Exif\0\0".utf8) { continue }
                default:
                    if signature.fileExtension == "ogg" {
                        guard end + 2 <= bytes.count, bytes[end] == 0, bytes[end + 1] & 2 != 0 else { continue }
                    }
                }
                result.append(hit)
                if result.count == 4096 { break scan }
                break
            }
        }
        cursor = i
        return result
    }
}

/// Parses a RIFF header at `rel` within `buf` (which must hold at least `rel + 12` bytes) into a
/// `RecoverableFile`, or returns nil if the form type isn't recognized (a false positive). The
/// file is sized from the RIFF payload-size field when that value is sane, otherwise capped.
private func parseRIFFFile(in buf: UnsafeRawBufferPointer, at rel: Int, absolute: Int64,
                           total: Int64, signature: FileSignature,
                           carver: SignatureFileCarver, deviceID: DeviceID) -> RecoverableFile? {
    let formBytes = [buf[rel + 8], buf[rel + 9], buf[rel + 10], buf[rel + 11]]
    guard let formString = String(bytes: formBytes, encoding: .ascii),
          let form = SignatureFileCarver.riffForm(formString) else { return nil }

    // Payload size is a little-endian UInt32 at offset 4; the whole file is that + 8 (RIFF header).
    let payload = UInt32(buf[rel + 4]) | (UInt32(buf[rel + 5]) << 8)
        | (UInt32(buf[rel + 6]) << 16) | (UInt32(buf[rel + 7]) << 24)
    let declared = Int64(payload) + 8
    let cap = min(signature.maxExpectedSize, total - absolute)
    let size = (declared >= 16 && declared <= cap) ? declared : cap

    return carver.makeContainerFile(fileExtension: form.fileExtension, fileType: form.fileType,
                                    displayName: form.displayName, offset: absolute, size: size,
                                    confidence: declared >= 16 && declared <= cap ? 0.85 : 0.3,
                                    deviceID: deviceID)
}
