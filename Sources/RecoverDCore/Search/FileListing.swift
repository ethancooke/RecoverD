import Foundation

public enum FileSortKey: String, CaseIterable, Sendable {
    case found = "Discovery order"
    case largest = "Largest first"
    case smallest = "Smallest first"
    case name = "Name"
    case type = "Type"
}

public struct FileListing: Sendable, Hashable {
    public var search = ""
    public var types: Set<RecoverableFileType> = []
    public var hideLive = false
    public var sort: FileSortKey = .found

    public init() {}

    public var isFiltered: Bool {
        hideLive || !types.isEmpty || !FileSearchQuery(search).isEmpty
    }

    public func results(in files: [RecoverableFile]) async throws -> [RecoverableFile] {
        try Task.checkCancellation()
        let query = FileSearchQuery(search)
        let filter = FileTypeFilter(types)
        var matches = files
        if hideLive || filter.isActive || !query.isEmpty {
            matches = try files.filter {
                try Task.checkCancellation()
                return (!hideLive || $0.allocationStatus != .live) && filter.matches($0) && query.matches($0)
            }
        }
        switch sort {
        case .found: break
        case .largest: matches.sort { $0.size > $1.size }
        case .smallest: matches.sort { $0.size < $1.size }
        case .name:
            try matches.sort {
                try Task.checkCancellation()
                return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
        case .type: matches.sort { $0.fileType.displayName < $1.fileType.displayName }
        }
        return matches
    }
}
