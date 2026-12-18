import Foundation

public enum FileSortKey: String, CaseIterable, Sendable {
    case found = "Discovery order"
    case largest = "Largest first"
    case smallest = "Smallest first"
    case name = "Name"
    case type = "Type"
}

public enum RecoveryQualityFilter: String, CaseIterable, Sendable {
    case recommended = "High + partial"
    case all = "All matches"
    case high = "High confidence"
    case partial = "Partial"
    case uncertain = "Uncertain"

    public func includes(_ quality: RecoveryQuality) -> Bool {
        switch self {
        case .recommended: quality != .uncertain
        case .all: true
        case .high: quality == .high
        case .partial: quality == .partial
        case .uncertain: quality == .uncertain
        }
    }
}

public struct FileListing: Sendable, Hashable {
    public var search = ""
    public var types: Set<RecoverableFileType> = []
    public var hideLive = false
    public var quality: RecoveryQualityFilter = .recommended
    public var sort: FileSortKey = .found

    public init() {}

    public var isFiltered: Bool {
        quality != .recommended || hideLive || !types.isEmpty || !FileSearchQuery(search).isEmpty
    }

    public func results(in files: [RecoverableFile]) async throws -> [RecoverableFile] {
        try await filtered(in: files).matches
    }

    public func filtered(in files: [RecoverableFile]) async throws -> (matches: [RecoverableFile], uncertain: Int) {
        try Task.checkCancellation()
        let query = FileSearchQuery(search)
        let filter = FileTypeFilter(types)
        var uncertain = 0
        var matches = try files.filter { file in
            try Task.checkCancellation()
            guard !hideLive || file.allocationStatus != .live, filter.matches(file), query.matches(file) else {
                return false
            }
            if file.recoveryQuality == .uncertain { uncertain += 1 }
            return quality.includes(file.recoveryQuality)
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
        return (matches, uncertain)
    }
}
