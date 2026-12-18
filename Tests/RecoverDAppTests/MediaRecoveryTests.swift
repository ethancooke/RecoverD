import Foundation
@preconcurrency import AVFoundation
import Testing
import RecoverDCore
import RecoverDEngine
@testable import RecoverDApp

@Suite(.enabled(if: ProcessInfo.processInfo.environment["RECOVERD_FFMPEG"] == "1"))
struct MediaRecoveryTests {
    private func ffmpeg(_ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-nostdin", "-v", "error", "-xerror"] + arguments
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw RecoverDError.invalidRange }
        return output
    }

    private func hashes(_ url: URL) throws -> [Substring] {
        let result = try ffmpeg(["-i", url.path, "-map", "0:v:0", "-f", "framemd5", "-"])
        return String(decoding: result, as: UTF8.self).split(separator: "\n")
            .filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: ",").last }
    }

    @Test(arguments: ["mp4", "avi", "jpg"])
    func recoverTwoThirds(_ ext: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original." + ext)
        let saved = root.appendingPathComponent("saved." + ext)
        let video = ["-an", "-c:v", "libx264", "-bf", "0", "-g", "12", "-x264-params", "aud=1"]
        let encoding: [String] = switch ext {
        case "mp4": ["-t", "3"] + video
        case "avi": ["-t", "2", "-c:v", "mjpeg", "-q:v", "4"]
        default: ["-frames:v", "1", "-q:v", "3", "-update", "1"]
        }
        let size = ext == "jpg" ? "640x480" : "320x240:rate=12"
        _ = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=" + size] + encoding + [original.path])
        let source = try await URLBlockReader(url: original)
        let limit = await source.totalSize * 2 / 3
        let device = DeviceInfo(id: DeviceID(ext), displayName: ext, bsdName: "", devicePath: "", rawPath: "",
                                totalSize: limit, blockSize: 512, isRemovable: true, isExternal: true)
        let file = RecoverableFile(id: FileID(ext), displayName: "cut." + ext, fileType: ext == "jpg" ? .image : .video,
                                   size: limit, byteOffset: 0, sourceDeviceID: device.id)
        let cut = FileContentReader(file: file, source: source)
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: cut)
        for await progress in await engine.subscribeProgress() {
            if [.complete, .failed, .cancelled].contains(progress.phase) { break }
        }
        let result = await engine.snapshot()
        await engine.clear()
        let candidate = try #require(result.files.first { $0.byteOffset == 0 })
        #expect(candidate.isLowConfidence)
        let carved = FileContentReader(file: candidate, source: cut)
        if ext == "mp4" {
            var intact = file
            intact.size = await source.totalSize
            let preview = try await FileContentReader(file: intact, source: source).decodeThumbnail()
            #expect(preview.width > 0 && preview.width <= 128)
        } else {
            let preview = try await carved.decodeThumbnail()
            #expect(preview.width > 0 && preview.width <= 128)
        }
        let count: Int
        switch ext {
        case "jpg":
            let photo = try await carved.decodePhoto(maxBytes: 64 * 1024 * 1024)
            #expect(photo.partial)
            try await FileContentReader.exportPartialPhoto(photo.image, to: saved)
            let output = ["-pix_fmt", "rgb24", "-f", "rawvideo", "-"]
            let a = try ffmpeg(["-i", original.path] + output)
            let b = try ffmpeg(["-i", saved.path] + output)
            #expect(b.count == 640 * 480 * 3)
            let top = 640 * 240 * 3
            let error = zip(a.prefix(top), b.prefix(top)).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            #expect(error < 10 * top)
            return
        case "avi":
            let still = try await carved.firstAVIFrame(pixels: 2048)
            #expect(still.width == 320 && still.height == 240)
            let (data, frames) = try await AVIRecovery.salvage(carved)
            defer { data.wipe() }
            count = frames
            try await ExportManager().export(data: data, to: saved)
        default:
            #expect(candidate.isRepairable)
            let reference = root.appendingPathComponent("reference.mp4")
            _ = try ffmpeg(["-f", "lavfi", "-i", "smptebars=size=320x240:rate=12", "-t", "2"] + video + [reference.path])
            let good = try await URLBlockReader(url: reference)
            let (data, report) = try await MP4Repairer().repair(
                broken: .init(offset: 0, size: candidate.size), brokenReader: carved,
                reference: .init(offset: 0, size: await good.totalSize), referenceReader: good
            )
            defer { data.wipe() }
            count = report.videoFrames
            try await ExportManager().export(data: data, to: saved)
        }
        let expected = try hashes(original)
        let actual = try hashes(saved)
        #expect(actual.count == count)
        #expect(count >= expected.count / 2)
        #expect(count < expected.count)
        #expect(expected.starts(with: actual))
    }

    @Test(arguments: ["avi", "mp4"])
    func validatesPlaybackAgainstNativeAsset(_ ext: String) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        let codec = ext == "avi" ? "mjpeg" : "libx264"
        _ = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=12", "-t", "1", "-c:v", codec, url.path])
        let reader = try await URLBlockReader(url: url)
        let file = RecoverableFile(id: FileID(ext), displayName: url.lastPathComponent, fileType: .video,
                                   size: await reader.totalSize, byteOffset: 0, sourceDeviceID: DeviceID(ext))
        let content = FileContentReader(file: file, source: reader)
        let loader = InMemoryAssetLoader(contentReader: content, fileExtension: ext.uppercased())
        defer { withExtendedLifetime(loader) {} }
        let native = AVURLAsset(url: url)
        let tracks = try? await native.loadTracks(withMediaType: .video)
        let decodable = try? await tracks?.first?.load(.isDecodable)
        let playable = try? await native.load(.isPlayable)
        if ext == "avi", playable != true || decodable != true {
            await #expect(throws: (any Error).self) { _ = try await loader.playableAsset() }
            let still = try await content.firstAVIFrame(pixels: 2048)
            #expect(still.width == 320 && still.height == 240)
        } else {
            let asset = try await loader.playableAsset()
            let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
            #expect(frame.width == 320 && frame.height == 240)
        }
    }
}

extension MediaRecoveryTests {
    @Test func defaultDeepScanExportsExactMediaFromMixedImage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let exports = root.appendingPathComponent("exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tone = ["-f", "lavfi", "-i", "sine=frequency=440:duration=4"]
        let picture = ["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25"]
        let formats: [(String, [String])] = [
            ("test.gif", picture + ["-t", "1"]),
            ("test.mp3", tone + ["-c:a", "libmp3lame"]),
            ("untagged.mp3", tone + ["-c:a", "libmp3lame", "-id3v2_version", "0", "-write_xing", "0"]),
            ("test.flac", tone + ["-c:a", "flac"]),
            ("test.ogg", tone + ["-c:a", "libopus"]),
            ("test.mpg", picture + ["-t", "1", "-c:v", "mpeg2video", "-f", "mpeg"]),
            ("test.tiff", picture + ["-frames:v", "1", "-update", "1", "-pix_fmt", "rgb24"])
        ]
        var image = Data(repeating: 0, count: 4096)
        var originals: [Int64: Data] = [:]
        for (name, arguments) in formats {
            let url = root.appendingPathComponent(name)
            _ = try ffmpeg(arguments + [url.path])
            let source = try Data(contentsOf: url)
            originals[Int64(image.count)] = source
            image.append(source)
            image.append(Data(repeating: 0xAB, count: 512))
        }
        let imageURL = root.appendingPathComponent("fixture.img")
        let payload = SecureData(data: image)
        defer { payload.wipe() }
        try await ExportManager().export(data: payload, to: imageURL)
        let source = try await URLBlockReader(url: imageURL)
        let device = DeviceInfo(id: DeviceID("mix"), displayName: "mixed", bsdName: "", devicePath: "", rawPath: "",
                                totalSize: Int64(image.count), blockSize: 512, isRemovable: true, isExternal: true)
        let engine = ScanEngine()
        await engine.startScan(device: device, mode: .deep, reader: source)
        for await progress in await engine.subscribeProgress() {
            if [.complete, .failed, .cancelled].contains(progress.phase) { break }
        }
        let result = await engine.snapshot()
        await engine.clear()
        #expect(result.errors.isEmpty)
        let matches = try await FileListing().results(in: result.files)
        #expect(matches.count == originals.count)
        let urls = try await ExportManager().export(files: matches, from: source, to: exports)
        for (match, url) in zip(matches, urls) {
            let original = originals.removeValue(forKey: match.byteOffset)
            let expected = try #require(original)
            let actual = try Data(contentsOf: url)
            #expect(actual == expected)
            _ = try ffmpeg(["-i", url.path, "-f", "null", "-"])
        }
        #expect(originals.isEmpty)
    }
}
