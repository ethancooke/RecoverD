import Foundation

public struct FileSearchQuery: Sendable, Hashable {
    public let rawText: String
    public let terms: [String]

    public init(_ rawText: String) {
        self.rawText = rawText
        self.terms = rawText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
    }

    public var isEmpty: Bool { terms.isEmpty }

    public func matches(_ file: RecoverableFile) -> Bool {
        guard !isEmpty else { return true }
        return terms.allSatisfy { matchesTerm(file, term: $0) }
    }

    public func filter(_ files: [RecoverableFile]) -> [RecoverableFile] {
        guard !isEmpty else { return files }
        return files.filter { matches($0) }
    }

    private func matchesTerm(_ file: RecoverableFile, term: String) -> Bool {
        if contains(file.displayName, term: term) { return true }
        if let path = file.originalPath, contains(path, term: term) { return true }
        return false
    }

    private func contains(_ string: String, term: String) -> Bool {
        string.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
