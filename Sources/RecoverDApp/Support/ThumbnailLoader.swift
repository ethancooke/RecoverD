import Foundation
import ImageIO
@preconcurrency import AVFoundation
import RecoverDCore
import RecoverDEngine

@MainActor
final class ThumbnailLoader {
    private final class Request {
        let file: RecoverableFile
        let source: @MainActor () async throws -> FileContentReader
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
        var task: Task<Void, Never>?

        init(file: RecoverableFile, source: @escaping @MainActor () async throws -> FileContentReader) {
            self.file = file
            self.source = source
        }

        func finish(_ image: CGImage?) {
            for waiter in waiters.values { waiter.resume(returning: image) }
            waiters.removeAll()
        }
    }

    private let cache = NSCache<NSString, CGImage>()
    private var retryAfter: [FileID: ContinuousClock.Instant] = [:]
    private var requests: [FileID: Request] = [:]
    private var queue: [Request] = []
    private var running = 0
    private var loadingVideo = false

    init() {
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 768
    }

    func cached(_ id: FileID) -> CGImage? {
        cache.object(forKey: id.rawValue as NSString)
    }

    func load(_ file: RecoverableFile, source: @escaping @MainActor () async throws -> FileContentReader) async -> CGImage? {
        guard !Task.isCancelled, file.size > 0, file.fileType == .image || file.fileType == .video,
              !file.isRepairable else { return nil }
        if let time = retryAfter[file.id], time > .now { return nil }
        retryAfter[file.id] = nil
        if let image = cached(file.id) { return image }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let request = requests[file.id] ?? Request(file: file, source: source)
                request.waiters[id] = continuation
                if requests[file.id] == nil {
                    requests[file.id] = request
                    queue.append(request)
                    schedule()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id, for: file.id) }
        }
    }

    private func cancel(_ id: UUID, for fileID: FileID) {
        guard let request = requests[fileID], let waiter = request.waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: nil)
        if request.waiters.isEmpty {
            requests[fileID] = nil
            queue.removeAll { $0 === request }
            request.task?.cancel()
        }
    }

    private func schedule() {
        while running < 2, let index = queue.firstIndex(where: { !loadingVideo || $0.file.fileType == .image }) {
            let request = queue.remove(at: index)
            let file = request.file
            running += 1
            if file.fileType == .video { loadingVideo = true }
            request.task = Task(priority: .utility) {
                defer {
                    running -= 1
                    if file.fileType == .video { loadingVideo = false }
                    schedule()
                }
                do {
                    try Task.checkCancellation()
                    let reader = try await request.source()
                    try Task.checkCancellation()
                    let image = try await reader.decodeThumbnail()
                    try Task.checkCancellation()
                    guard requests[file.id] === request else { return }
                    cache.setObject(image, forKey: file.id.rawValue as NSString, cost: image.bytesPerRow * image.height)
                    requests[file.id] = nil
                    request.finish(image)
                } catch {
                    guard requests[file.id] === request else { return }
                    if !Task.isCancelled && !(error is CancellationError) {
                        retryAfter[file.id] = .now + .seconds(30)
                    }
                    requests[file.id] = nil
                    request.finish(nil)
                }
            }
        }
    }

    func clear() {
        for request in requests.values {
            request.task?.cancel()
            request.finish(nil)
        }
        queue.removeAll()
        requests.removeAll()
        retryAfter.removeAll()
        cache.removeAllObjects()
    }
}

extension FileContentReader {
    func firstAVIFrame(pixels: Int) async throws -> CGImage {
        let frame = try await AVIRecovery.firstJPEGFrame(self)
        defer { frame.wipe() }
        var data = frame.withUnsafeBytes { Data($0) }
        defer { data.resetBytes(in: 0..<data.count) }
        try Task.checkCancellation()
        guard let image = Self.thumbnail(data, pixels: pixels, embeddedOnly: false) else {
            throw RecoverDError.invalidRange
        }
        return image
    }

    func decodeThumbnail() async throws -> CGImage {
        let pixels = 128
        let ext = (file.displayName as NSString).pathExtension.lowercased()
        if file.fileType == .video {
            if ext == "avi", let image = try? await firstAVIFrame(pixels: pixels) { return image }
            try Task.checkCancellation()
            let loader = InMemoryAssetLoader(contentReader: self, fileExtension: ext, byteLimit: 8 * 1024 * 1024)
            defer { withExtendedLifetime(loader) {} }
            let generator = AVAssetImageGenerator(asset: loader.makeAsset())
            generator.maximumSize = CGSize(width: pixels, height: pixels)
            generator.appliesPreferredTrackTransform = true
            return try await withTaskCancellationHandler {
                try await generator.image(at: .zero).image
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
        }

        if let preview = embeddedJPEGReader, preview.totalSize <= 16 * 1024 * 1024,
           let image = try? await preview.decodeThumbnail() { return image }
        try Task.checkCancellation()
        let limit = min(totalSize, 16 * 1024 * 1024)
        let initial = min(limit, 96 * 1024)
        let head = try await readAll(maxLength: initial)
        var data = head.withUnsafeBytes { Data($0) }
        head.wipe()
        defer { data.resetBytes(in: 0..<data.count) }
        try Task.checkCancellation()
        let jpeg = data.starts(with: [0xFF, 0xD8, 0xFF])
        if limit > initial {
            if jpeg, Self.containsExifPreview(data),
               let preview = Self.thumbnail(data, pixels: pixels, embeddedOnly: true) { return preview }
            if !jpeg && ["jpeg", "jpg", "jpe"].contains(ext),
               CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) == nil {
                throw RecoverDError.invalidRange
            }
            data.reserveCapacity(Int(limit) + 2)
            while data.count < limit {
                try Task.checkCancellation()
                let count = min(512 * 1024, Int(limit) - data.count)
                let chunk = try await read(at: Int64(data.count), count: count)
                defer { chunk.wipe() }
                chunk.withUnsafeBytes { data.append(contentsOf: $0) }
                if chunk.count < count { break }
            }
        }
        try Task.checkCancellation()
        if jpeg && !data.suffix(2).elementsEqual([0xFF, 0xD9]) { data.append(contentsOf: [0xFF, 0xD9]) }
        guard let image = Self.thumbnail(data, pixels: pixels, embeddedOnly: false) else {
            throw RecoverDError.invalidRange
        }
        return image
    }

    private static func containsExifPreview(_ data: Data) -> Bool {
        var pos = 2
        while pos + 4 <= data.count, data[pos] == 0xFF {
            let marker = data[pos + 1]
            guard marker != 0xDA && marker != 0xD9 else { return false }
            let length = Int(data[pos + 2]) * 256 + Int(data[pos + 3])
            let end = pos + 2 + length
            guard length >= 2, end <= data.count else { return false }
            if marker == 0xE1, data[(pos + 4)..<end].starts(with: [0x45, 0x78, 0x69, 0x66, 0, 0]),
               let start = data.range(of: Data([0xFF, 0xD8, 0xFF]), in: (pos + 10)..<end),
               data.range(of: Data([0xFF, 0xD9]), in: start.upperBound..<end) != nil {
                return true
            }
            pos = end
        }
        return false
    }

    private static func thumbnail(_ data: Data, pixels: Int, embeddedOnly: Bool) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if !embeddedOnly { options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
