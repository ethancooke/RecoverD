import Foundation
import Testing
import RecoverDCore
import RecoverDEngine
@testable import RecoverDApp

@MainActor
@Suite(.serialized)
struct RecoverySessionTests {
    private func session(for image: URL) -> RecoverySessionViewModel {
        let session = RecoverySessionViewModel()
        session.chooseImage(image)
        return session
    }

    @Test func scanPreviewAndClear() async throws {
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).img")
        let payload = SecureData(bytes: [0xff, 0xd8, 0xff, 0xe0] + Array(repeating: 0, count: 4096) + [0xff, 0xd9])
        defer { payload.wipe() }
        try await ExportManager().export(data: payload, to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let session = session(for: image)
        #expect(session.phase == .idle)
        #expect(session.canStart)
        session.scanMode = .deep
        session.startScan()
        #expect(session.isScanning)
        #expect(!session.canStart)
        let deadline = ContinuousClock.now + .seconds(5)
        while session.isScanning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.phase == .complete)
        #expect(session.lastError == nil)
        let file = try #require(session.result?.files.first)
        #expect(file.fileType == .image)
        session.openPreview(for: file)
        let reader = try await session.contentReader(for: file)
        let bytes = try await reader.readAll()
        defer { bytes.wipe() }
        #expect(bytes == payload)
        await session.clear()
        #expect(session.phase == .idle)
        #expect(session.result == nil)
        #expect(session.previewFile == nil)
        #expect(session.canStart)
    }

    @Test func stopDuringPreparation() async {
        let session = session(for: URL(filePath: #filePath))
        session.startScan()
        await session.cancel()
        #expect(session.phase == .cancelled)
        #expect(!session.isScanning)
        await session.clear()
        #expect(session.phase == .idle)
        #expect(session.lastError == nil)
        #expect(session.preparation == nil)
    }

    @Test func internalDrivesAreNeverScanTargets() {
        let session = RecoverySessionViewModel()
        let device = DeviceInfo(id: DeviceID("boot"), displayName: "Internal", bsdName: "boot",
                                devicePath: "", rawPath: "", totalSize: 1024, blockSize: 512,
                                isRemovable: false, isExternal: false)
        session.devices = [device]
        session.selectedID = device.id
        session.showInternalDevices = true
        #expect(!session.canStart)
        session.startScan()
        #expect(session.phase == .idle)
    }

    @Test func mountedFilesExportUnderTheirFilename() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("source/Photos")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let payload = SecureData(bytes: [1, 2, 3])
        defer { payload.wipe() }
        try await ExportManager().export(data: payload, to: folder.appendingPathComponent("sample.bin"))

        let session = RecoverySessionViewModel()
        let id = DeviceID("sample")
        let mount = root.appendingPathComponent("source")
        let partition = PartitionInfo(id: id, bsdName: "", rawPath: "", size: 3, offset: 0, mountPoint: mount)
        session.devices = [DeviceInfo(id: id, displayName: "Sample", bsdName: "", devicePath: "",
                                      rawPath: "", totalSize: 3, blockSize: 512, isRemovable: true,
                                      isExternal: true, partitions: [partition])]
        let files = await MountedVolumeScanner(mountPoint: mount, deviceID: id).scan()
        let file = try #require(files.first)
        try await session.export(file, to: destination)
        let saved = try Data(contentsOf: destination.appendingPathComponent("sample.bin"))
        #expect(saved == Data([1, 2, 3]))
    }
}
