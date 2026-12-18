import Testing
@testable import RecoverDCore

struct FileListingTests {
    private let device = DeviceID("sample")
    private var files: [RecoverableFile] {
        [
            RecoverableFile(id: FileID("10"), displayName: "clip10.mov", originalPath: "Été/clip10.mov",
                            fileType: .video, size: 40, byteOffset: 0, allocationStatus: .deleted, sourceDeviceID: device, confidence: 0.85),
            RecoverableFile(id: FileID("1"), displayName: "clip1.mov", fileType: .video, size: 20,
                            byteOffset: 40, allocationStatus: .live, sourceDeviceID: device, confidence: 0.85),
            RecoverableFile(id: FileID("2"), displayName: "clip2.jpg", originalPath: "Été/clip2.jpg",
                            fileType: .image, size: 20, byteOffset: 60, sourceDeviceID: device, confidence: 0.85)
        ]
    }

    @Test func naturalNameAndStableSorts() async throws {
        var listing = FileListing()
        let orders: [(FileSortKey, [String])] = [
            (.found, ["10", "1", "2"]), (.smallest, ["1", "2", "10"]),
            (.largest, ["10", "1", "2"]), (.name, ["1", "2", "10"]), (.type, ["2", "10", "1"])
        ]
        for (key, ids) in orders {
            listing.sort = key
            let results = try await listing.results(in: files)
            #expect(results.map(\.id.rawValue) == ids)
        }
    }

    @Test func combineScopeTypesAndPath() async throws {
        var listing = FileListing()
        #expect(!listing.isFiltered)
        listing.hideLive = true
        #expect(listing.isFiltered)
        let hidden = try await listing.results(in: files)
        #expect(hidden.map(\.id.rawValue) == ["10", "2"])
        listing.search = "ete CLIP"
        listing.types = [.image]
        let matches = try await listing.results(in: files)
        #expect(matches.map(\.id.rawValue) == ["2"])
        listing.search = "nothing"
        let empty = try await listing.results(in: files)
        #expect(empty.isEmpty)
    }

    @Test func cancelledQueryStops() async {
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FileListing().results(in: files)
        }
        await #expect(throws: CancellationError.self) { try await request.value }
    }
}

extension FileListingTests {
    @Test func qualityDefaultsAndCountsAreScopedToOtherFilters() async throws {
        var input = files
        input[0].recoveryQuality = .partial
        input[2].recoveryQuality = .uncertain
        var listing = FileListing()
        let initial = try await listing.filtered(in: input)
        #expect(initial.matches.map(\.id.rawValue) == ["10", "1"])
        #expect(initial.uncertain == 1)
        listing.quality = .all
        #expect(try await listing.results(in: input) == input)
        listing.quality = .uncertain
        #expect(try await listing.results(in: input) == [input[2]])
        listing.types = [.video]
        #expect(try await listing.filtered(in: input).uncertain == 0)
        listing.quality = .partial
        #expect(try await listing.results(in: input) == [input[0]])
        listing.quality = .high
        #expect(try await listing.results(in: input) == [input[1]])
        listing.hideLive = true
        #expect(try await listing.results(in: input).isEmpty)
    }

    @Test func distinguishesDeletedEntriesFromUnboundedCarves() {
        func estimated(_ status: AllocationStatus) -> RecoverableFile {
            RecoverableFile(id: FileID("sample"), displayName: "item", size: 512, byteOffset: 0,
                            allocationStatus: status, sourceDeviceID: device, confidence: 0.5)
        }
        #expect(estimated(.orphaned).recoveryQuality == .uncertain)
        #expect(estimated(.deleted).recoveryQuality == .partial)
        #expect(estimated(.orphaned).isLowConfidence)
    }
}
