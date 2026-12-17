import Testing
@testable import RecoverDCore

@Suite("FileTypeFilter")
struct FileTypeFilterTests {

    private func file(named name: String, type: RecoverableFileType) -> RecoverableFile {
        RecoverableFile(
            id: FileID(name),
            displayName: name,
            fileType: type,
            size: 64,
            byteOffset: 0,
            sourceDeviceID: DeviceID("test-device")
        )
    }

    @Test("Inactive filter keeps every file type")
    func inactiveMatchesAll() {
        let filter = FileTypeFilter()
        #expect(!filter.isActive)
        let files = [
            file(named: "IMG.jpg", type: .image),
            file(named: "clip.mp4", type: .video),
            file(named: "doc.pdf", type: .document),
        ]
        #expect(filter.filter(files).count == 3)
        #expect(filter.matches(files[0]))
    }

    @Test("Photos toggle keeps all image formats and drops the rest")
    func photosToggle() {
        let filter = FileTypeFilter([.image])
        #expect(filter.isActive)
        #expect(filter.matches(file(named: "IMG_001.jpg", type: .image)))
        #expect(filter.matches(file(named: "snap.heic", type: .image)))
        #expect(filter.matches(file(named: "scan.tiff", type: .image)))
        #expect(filter.matches(file(named: "raw.RAF", type: .image)))
        #expect(!filter.matches(file(named: "clip.mp4", type: .video)))
        #expect(!filter.matches(file(named: "doc.pdf", type: .document)))
    }

    @Test("Photos and videos toggles combine")
    func photosAndVideosCombine() {
        let filter = FileTypeFilter([.image, .video])
        #expect(filter.matches(file(named: "IMG.jpg", type: .image)))
        #expect(filter.matches(file(named: "clip.mov", type: .video)))
        #expect(!filter.matches(file(named: "song.mp3", type: .audio)))
        #expect(!filter.matches(file(named: "notes.txt", type: .text)))
    }

    @Test("filter preserves discovery order")
    func filterPreservesOrder() {
        let files = [
            file(named: "v.mp4", type: .video),
            file(named: "i.jpg", type: .image),
            file(named: "t.txt", type: .text),
            file(named: "v2.mov", type: .video),
        ]
        let names = FileTypeFilter([.image, .video]).filter(files).map(\.displayName)
        #expect(names == ["v.mp4", "i.jpg", "v2.mov"])
    }

    @Test("Type filter composes with search filter")
    func composesWithSearch() {
        let files = [
            file(named: "BC_clip.mp4", type: .video),
            file(named: "BC_photo.jpg", type: .image),
            file(named: "BC_song.mp3", type: .audio),
            file(named: "zz.mp4", type: .video),
        ]
        let combined = FileSearchQuery("BC").filter(FileTypeFilter([.video, .image]).filter(files))
        #expect(combined.map(\.displayName) == ["BC_clip.mp4", "BC_photo.jpg"])
    }
}
