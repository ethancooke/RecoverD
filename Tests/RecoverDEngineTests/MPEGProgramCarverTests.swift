import Testing
@testable import RecoverDEngine

struct MPEGProgramCarverTests {
    private let mpeg1: [UInt8] = [0, 0, 1, 0xBA, 0x21, 0, 1, 0, 1, 0xC3, 0x33, 0x67]
    private let mpeg2: [UInt8] = [0, 0, 1, 0xBA, 0x44, 0, 4, 0, 4, 1, 1, 0x89, 0xC3, 0xFA, 0xFF, 0xFF]
    private let system: [UInt8] = [0, 0, 1, 0xBB, 0, 9, 0xC3, 0x33, 0x67, 0, 0x21, 0xFF, 0xE0, 0xE0, 0xE6]
    private let end: [UInt8] = [0, 0, 1, 0xB9]

    private func packet(_ id: UInt8, body: [UInt8]) -> [UInt8] {
        [0, 0, 1, id, UInt8(body.count >> 8), UInt8(body.count & 255)] + body
    }

    private func resolve(_ bytes: [UInt8], cap: Int? = nil) async throws -> (size: Int64, complete: Bool)? {
        let reader = InMemoryBlockReader([0x44, 0x55, 0x66] + bytes)
        return try await MPEGProgramCarver.resolve(start: 3, cap: Int64(cap ?? bytes.count), reader: reader)
    }

    @Test func onlyTrustEndCodesAtPacketBoundaries() async throws {
        let pes = packet(0xE0, body: [0x31, 0, 3, 0x7B, 0xB1, 0x11, 0, 1, 0x5F, 0x93] + end + [1, 2])
        let first = mpeg1 + system + pes + mpeg1 + pes + end
        let result = try #require(try await resolve(first + mpeg1 + pes + end))
        #expect(result.size == first.count)
        #expect(result.complete)
    }

    @Test func handlesDVDPrivateStreamsAndStuffing() async throws {
        let navigation = packet(0xBF, body: [1, 2, 3, 4, 5])
        let audio = packet(0xBD, body: [0x80, 0x80, 5, 0x21, 0, 1, 0, 1, 0x80, 1])
        let padding = packet(0xBE, body: [0xFF, 0xFF])
        let movie = mpeg2 + system + navigation + mpeg2 + audio + padding + end
        let result = try #require(try await resolve(movie))
        #expect(result.size == movie.count)
        #expect(result.complete)
    }

    @Test func aNewSystemHeaderAtClockZeroStartsAnotherRecording() async throws {
        let media = packet(0xE0, body: [0x80, 0, 0, 0, 0, 1, 0xB3])
        let movie = mpeg2 + system + media
        let result = try #require(try await resolve(movie + movie + end))
        #expect(result.size == movie.count)
        #expect(!result.complete)
    }

    @Test func excludesTruncatedPacketsAndUnrelatedFiles() async throws {
        let pes = packet(0xE0, body: [0x0F, 0, 0, 1, 0xB3, 0x14, 0x00, 0xF0])
        let movie = mpeg1 + system + pes
        for tail in [[], [0xFF, 0xD8, 0xFF, 0xE0] + end, mpeg1 + Array(pes.dropLast()), [0, 0, 1, 0xE0, 0, 0]] {
            let result = try #require(try await resolve(movie + tail))
            #expect(result.size == movie.count)
            #expect(!result.complete)
        }
        let bounded = try #require(try await resolve(movie + pes + end, cap: movie.count + 6))
        #expect(bounded.size == movie.count)
        #expect(!bounded.complete)
    }

    @Test func rejectsInvalidMarkerBitsAndEmptyOrFakePacks() async throws {
        let pes = packet(0xE0, body: [0x80, 0, 0, 1, 2, 3])
        for i in [4, 6, 8, 9, 12, 13, 14] {
            var badHeader = mpeg2
            badHeader[i] = 0
            #expect(try await resolve(badHeader + pes + end) == nil)
        }
        let padding = packet(0xBE, body: [0xFF, 0xFF, 0xFF])
        #expect(try await resolve(mpeg1 + system + padding + end) == nil)
        #expect(try await resolve(mpeg1 + packet(0xE0, body: [0x80, 0x80, 5, 0, 0, 0, 0, 0, 0]) + end) == nil)
        #expect(try await resolve(mpeg1 + packet(0xE0, body: [0, 0, 0, 0, 0]) + end) == nil)
    }

    @Test func packetHeaderCanCrossReadWindow() async throws {
        let first = packet(0xE0, body: [0x0F] + [UInt8](repeating: 42, count: 4075))
        let more = packet(0xC0, body: [0xFF, 0xFF, 0x40, 0x02, 0x0F, 0xFF, 0xFB])
        let movie = mpeg1 + first + more + end
        let result = try #require(try await resolve(movie))
        #expect(result.size == movie.count)
        #expect(result.complete)
    }
}
