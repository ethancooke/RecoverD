import Foundation
import Testing
@testable import RecoverDEngine
@testable import RecoverDCore

/// End-to-end repair against a REAL webcam clip (ffmpeg + Logitech C920 on this Mac).
/// Gated like the other integration suites so the default `swift test` pass is unaffected:
///
///   RECOVERD_INTEGRATION=1 \
///   RECOVERD_TEST_CLIP=/path/to/c920-reference.mov \
///   RECOVERD_TEST_OUTPUT=/path/to/repaired.mov \
///   swift test --filter MP4RepairRealClip
///
/// The broken variant is the file truncated immediately before its `moov` atom — the
/// interrupted-recording signature: all media data present, index never written.
@Suite(
    "MP4 repair (real webcam clip)",
    .disabled(if: ProcessInfo.processInfo.environment["RECOVERD_INTEGRATION"] == nil)
)
struct MP4RepairRealClipTests {

    private func truncatedBeforeMoov(_ bytes: [UInt8]) -> [UInt8]? {
        func u32(_ i: Int) -> Int {
            (Int(bytes[i]) << 24) | (Int(bytes[i+1]) << 16) | (Int(bytes[i+2]) << 8) | Int(bytes[i+3])
        }
        var pos = 0
        while pos + 8 <= bytes.count {
            guard let type = String(bytes: bytes[(pos+4)..<(pos+8)], encoding: .ascii) else { return nil }
            if type == "moov" { return Array(bytes[0..<pos]) }
            let size = u32(pos)
            guard size >= 8, pos + size <= bytes.count else { return nil }
            pos += size
        }
        return nil
    }

    @Test("Repairs a real C920 recording truncated before its moov atom")
    func repairsRealWebcamClip() async throws {
        let env = ProcessInfo.processInfo.environment
        let clipPath = try #require(env["RECOVERD_TEST_CLIP"], "Set RECOVERD_TEST_CLIP to a real recording")
        let referenceBytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: clipPath)))
        let brokenBytes = try #require(
            truncatedBeforeMoov(referenceBytes),
            "the reference clip has no moov atom to truncate at"
        )

        let (data, report) = try await MP4Repairer().repair(
            broken: MP4RepairSource(offset: 0, size: Int64(brokenBytes.count)),
            brokenReader: InMemoryBlockReader(brokenBytes),
            reference: MP4RepairSource(offset: 0, size: Int64(referenceBytes.count)),
            referenceReader: InMemoryBlockReader(referenceBytes)
        )

        #expect(report.videoFrames >= 90, "expected ~95 real video frames, got \(report.videoFrames)")
        #expect(report.videoKeyframes >= 1)
        #expect(report.audioRecovered, "real AAC interleaved audio should be recoverable")
        // ffmpeg's mdat opens with a muxer-written encoder-tag blob that ffmpeg's own tables
        // declare as the first audio chunk (54 samples); it is skipped by the AAC-start gate,
        // and the final partial chunk stalls honestly, so ~247 of 312 frames come back.
        #expect(report.audioFrames >= 240,
                "expected ~247 real audio frames, got \(report.audioFrames)")
        #expect(report.mediaBytesRecovered > 0)

        if let outPath = env["RECOVERD_TEST_OUTPUT"] {
            let bytes = data.withUnsafeBytes { Array($0) }
            try Data(bytes).write(to: URL(fileURLWithPath: outPath))
        }
        data.wipe()
    }
}
