import Foundation
import ImageIO
import RecoverDEngine

extension FileContentReader {
    func decodeImage(maxBytes: Int64, pixels: Int) async throws -> CGImage {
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
            guard let source = CGImageSourceCreateWithData(Data(bytes) as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw RecoverDError.invalidRange }
            return image
        }
    }
}
