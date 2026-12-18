import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import RecoverDCore
import RecoverDEngine
@testable import RecoverDApp

private actor ThumbnailSource: RawBlockReader {
    let blockSize = 512
    let totalSize: Int64
    private let data: Data
    private let delay: Duration
    private(set) var reads = 0
    private(set) var bytes = 0
    private(set) var peak = 0
    private var active = 0

    init(_ data: Data, delay: Duration = .zero) {
        self.data = data
        self.totalSize = Int64(data.count)
        self.delay = delay
    }

    func read(at offset: Int64, count: Int) async throws -> SecureData {
        active += 1
        defer { active -= 1 }
        peak = max(peak, active)
        reads += 1
        bytes += count
        if delay > .zero { try await Task.sleep(for: delay) }
        return SecureData(data: data.dropFirst(Int(offset)).prefix(count))
    }
}

@MainActor
struct ThumbnailTests {
    private func jpeg(embedded: Bool) throws -> Data {
        let width = 1024
        let height = 768
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let memory = try #require(context.data)
        let pixels = memory.bindMemory(to: UInt32.self, capacity: width * height)
        var value: UInt32 = 42
        for index in 0..<(width * height) {
            value = value &* 1664525 &+ 1013904223
            pixels[index] = value
        }
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 4))
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let options: [CFString: Any] = [kCGImageDestinationEmbedThumbnail: embedded,
                                        kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func file(_ index: Int, _ size: Int) -> RecoverableFile {
        RecoverableFile(id: FileID("item-\(index)"), displayName: "DCIM/\(index).JPG", fileType: .image,
                        size: Int64(size), byteOffset: 0, sourceDeviceID: DeviceID("camera"))
    }

    @Test func usesEmbeddedThumbnailAndReusesCache() async throws {
        let data = try jpeg(embedded: true)
        let source = ThumbnailSource(data)
        let loader = ThumbnailLoader()
        let photo = file(0, data.count)
        let image = await loader.load(photo) { FileContentReader(file: photo, source: source) }
        let preview = try #require(image)
        #expect(preview.width > 0 && preview.width <= 128)
        let sample = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        sample.draw(preview, in: CGRect(x: -4, y: 0, width: 8, height: 8))
        let pixel = try #require(sample.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixel[0] > 200 && pixel[1] < 60)
        #expect(data.count > 96 * 1024)
        #expect(await source.bytes == 96 * 1024)
        let repeated = await loader.load(photo) { throw RecoverDError.deviceUnavailable }
        #expect(repeated === image)
        loader.clear()
        #expect(loader.cached(photo.id) == nil)
    }

    @Test func photoWithoutEmbeddedPreviewAndMissingEndMarker() async throws {
        var data = Data(try jpeg(embedded: false).dropLast(2))
        while data[2] == 0xFF, (0xE0...0xEF).contains(data[3]) {
            let length = Int(data[4]) * 256 + Int(data[5])
            data.removeSubrange(2..<(4 + length))
        }
        let source = ThumbnailSource(data)
        var photo = file(0, data.count)
        photo.extents = stride(from: 0, to: data.count, by: 512).map {
            ByteRange(offset: Int64($0), length: Int64(min(512, data.count - $0)))
        }
        let preview = try await FileContentReader(file: photo, source: source).decodeThumbnail()
        #expect(preview.width == 128)
        #expect(preview.height == 96)
        let totalRead = await source.bytes
        #expect(totalRead == data.count)
        #expect(await source.reads <= 4)
    }

    @Test func visibleRequestsShareReadsAndLimitConcurrency() async throws {
        let data = try jpeg(embedded: true)
        let source = ThumbnailSource(data, delay: .milliseconds(12))
        let loader = ThumbnailLoader()
        let results = (0..<24_850).map { file($0, data.count) }
        let jobs = (0..<16).map { index in
            let photo = results[index % 8]
            return Task { await loader.load(photo) { FileContentReader(file: photo, source: source) } }
        }
        for job in jobs { #expect(await job.value != nil) }
        #expect(await source.peak == 2)
        #expect(await source.reads == 8)
        #expect(loader.cached(results[8].id) == nil)
    }

    @Test func invalidCameraEntryStopsAfterHeader() async {
        let data = Data(repeating: 0, count: 1024 * 1024)
        let source = ThumbnailSource(data)
        let loader = ThumbnailLoader()
        let photo = file(0, data.count)
        for _ in 0..<2 {
            let image = await loader.load(photo) { FileContentReader(file: photo, source: source) }
            #expect(image == nil)
        }
        #expect(await source.reads == 1)
        #expect(await source.bytes == 96 * 1024)
    }

    @Test func damagedAVIHasNoPlayableTrackOrFrame() async {
        var data = Data("RIFF....AVI ".utf8)
        data.append(Data(repeating: 0, count: 512))
        var video = file(0, data.count)
        video.displayName = "damaged.AVI"
        video.fileType = .video
        let content = FileContentReader(file: video, source: ThumbnailSource(data))
        let loader = InMemoryAssetLoader(contentReader: content, fileExtension: "AVI")
        let asset = try? await loader.playableAsset()
        #expect(asset == nil)
        let still = try? await content.firstAVIFrame(pixels: 2048)
        #expect(still == nil)
    }

    @Test func cancelledRowsDoNotPoisonCacheAndClearStopsWork() async throws {
        let data = try jpeg(embedded: true)
        let source = ThumbnailSource(data, delay: .seconds(5))
        let loader = ThumbnailLoader()
        let photos = (0..<8).map { file($0, data.count) }
        let jobs = photos.map { photo in
            Task { await loader.load(photo) { FileContentReader(file: photo, source: source) } }
        }
        let end = ContinuousClock.now + .seconds(2)
        while await source.reads < 2, ContinuousClock.now < end { await Task.yield() }
        jobs[0].cancel()
        #expect(await jobs[0].value == nil)
        loader.clear()
        for job in jobs { #expect(await job.value == nil) }
        #expect(await source.reads <= 3)
        let photo = photos[0]
        let retried = await loader.load(photo) { FileContentReader(file: photo, source: ThumbnailSource(data)) }
        #expect(retried != nil)
    }
}

extension ThumbnailTests {
    @Test func cameraPreviewCanBeSavedWithoutOtherFileBytes() async throws {
        let data = try jpeg(embedded: false)
        var raw = file(0, data.count + 512)
        raw.displayName = "frame.dng"
        raw.byteOffset = 32
        raw.embeddedPreview = ByteRange(offset: 256, length: Int64(data.count))
        let source = ThumbnailSource(Data(repeating: 1, count: 288) + data + Data(repeating: 2, count: 256))
        let reader = FileContentReader(file: raw, source: source)
        let thumbnail = try await reader.decodeThumbnail()
        #expect(thumbnail.width == 128)
        let preview = try await reader.decodePhoto(maxBytes: 8 * 1024 * 1024)
        #expect(preview.embedded && !preview.partial)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try await reader.exportEmbeddedJPEG(to: url)
        #expect(try Data(contentsOf: url) == data)
        raw.embeddedPreview = ByteRange(offset: Int64(data.count), length: 1024)
        #expect(FileContentReader(file: raw, source: source).embeddedJPEGReader == nil)
    }
}
