import Foundation
import ImageIO
import UniformTypeIdentifiers
import RecoverDCore
import RecoverDEngine

extension FileContentReader {
    var embeddedJPEGReader: FileContentReader? {
        guard let range = file.embeddedPreview, range.offset >= 0,
              range.length >= 12, range.length <= 64 * 1024 * 1024,
              range.offset <= totalSize - range.length else { return nil }
        var jpeg = file
        jpeg.extents = nil
        jpeg.byteOffset = range.offset
        jpeg.size = range.length
        jpeg.embeddedPreview = nil
        jpeg.displayName = "Preview.jpg"
        return FileContentReader(file: jpeg, source: self)
    }

    func exportEmbeddedJPEG(to url: URL) async throws {
        guard let reader = embeddedJPEGReader else { throw RecoverDError.invalidRange }
        let bytes = try await reader.readAll()
        defer { bytes.wipe() }
        guard bytes.count == reader.totalSize, bytes.withUnsafeBytes({
            $0.starts(with: [0xFF, 0xD8, 0xFF]) && $0.suffix(2).elementsEqual([0xFF, 0xD9])
        }) else { throw RecoverDError.invalidRange }
        try await ExportManager().export(data: bytes, to: url)
    }

    func decodePhoto(maxBytes: Int64) async throws -> (image: CGImage, partial: Bool, embedded: Bool) {
        if let embedded = embeddedJPEGReader, embedded.totalSize <= maxBytes {
            if file.recoveryQuality == .high, totalSize <= maxBytes,
               let full = try? await decodeImage(maxBytes: maxBytes, pixels: 4096) {
                return (full, false, false)
            }
            try Task.checkCancellation()
            if let image = try? await embedded.decodeImage(maxBytes: maxBytes, pixels: 4096) {
                return (image, false, true)
            }
        }
        try Task.checkCancellation()
        let header = try await read(at: 0, count: 2)
        let jpeg = header.withUnsafeBytes { $0.elementsEqual([0xFF, 0xD8]) }
        header.wipe()
        if jpeg, totalSize <= maxBytes,
           let result = try await JPEGSegmentWalker.inspect(start: 0, limit: totalSize, reader: self),
           !result.complete {
            let image = try await decodeImage(maxBytes: result.end, pixels: 4096, closeJPEG: true)
            return (image, true, false)
        }
        return try await (decodeImage(maxBytes: maxBytes, pixels: 4096), false, false)
    }

    func decodeImage(maxBytes: Int64, pixels: Int, closeJPEG: Bool = false) async throws -> CGImage {
        let content = try await readAll(maxLength: maxBytes)
        defer { content.wipe() }
        try Task.checkCancellation()
        return try content.withUnsafeBytes { bytes in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
            ]
            var data = Data(bytes)
            if closeJPEG { data.append(contentsOf: [0xFF, 0xD9]) }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw RecoverDError.invalidRange }
            return image
        }
    }

    static func exportPartialPhoto(_ image: CGImage, to url: URL) async throws {
        let data = NSMutableData()
        defer { data.resetBytes(in: NSRange(location: 0, length: data.length)) }
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw RecoverDError.invalidRange }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RecoverDError.invalidRange }
        let payload = SecureData(data: data as Data)
        defer { payload.wipe() }
        try await ExportManager().export(data: payload, to: url)
    }
}
