import Foundation

public struct FileTypeFilter: Sendable, Hashable {
    public var enabledTypes: Set<RecoverableFileType>

    public init(_ enabledTypes: Set<RecoverableFileType> = []) {
        self.enabledTypes = enabledTypes
    }

    public var isActive: Bool { !enabledTypes.isEmpty }

    public func matches(_ file: RecoverableFile) -> Bool {
        !isActive || enabledTypes.contains(file.fileType)
    }

    public func filter(_ files: [RecoverableFile]) -> [RecoverableFile] {
        guard isActive else { return files }
        return files.filter { matches($0) }
    }
}
