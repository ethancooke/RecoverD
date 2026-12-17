import Testing
@testable import RecoverDCore

@Suite("FileSearchQuery")
struct FileSearchQueryTests {

    private func file(
        named name: String,
        path: String? = nil,
        type: RecoverableFileType = .other
    ) -> RecoverableFile {
        RecoverableFile(
            id: FileID(name),
            displayName: name,
            originalPath: path,
            fileType: type,
            size: 128,
            byteOffset: 0,
            sourceDeviceID: DeviceID("test-device")
        )
    }

    @Test("Substring match is case-insensitive and matches anywhere in the name")
    func substringCaseInsensitive() {
        let query = FileSearchQuery("BC")
        #expect(query.matches(file(named: "ABCD")))
        #expect(query.matches(file(named: "BCon")))
        #expect(query.matches(file(named: "LMNOBC")))
        #expect(query.matches(file(named: "lowercasebc")))
        #expect(query.matches(file(named: "BC")))
        #expect(query.matches(file(named: "bc-report.pdf")))
        #expect(!query.matches(file(named: "XYZEFG")))
        #expect(!query.matches(file(named: "B")))
    }

    @Test("Query case does not matter")
    func queryCaseIsIrrelevant() {
        let lower = FileSearchQuery("bc")
        #expect(lower.matches(file(named: "ABCD")))
        let mixed = FileSearchQuery("bC")
        #expect(mixed.matches(file(named: "LMNOBC")))
    }

    @Test("Matching ignores diacritics in both directions")
    func diacriticInsensitive() {
        #expect(FileSearchQuery("cafe").matches(file(named: "café-2024.jpg")))
        #expect(FileSearchQuery("CAFE").matches(file(named: "Café Paris.doc")))
        #expect(FileSearchQuery("café").matches(file(named: "cafe.jpg")))
    }

    @Test("Multiple whitespace-separated terms must all match")
    func multipleTermsAllRequired() {
        let query = FileSearchQuery("lmno bc")
        #expect(query.matches(file(named: "LMNOBC.jpg")))
        #expect(query.matches(file(named: "bc_part2_LMNO.txt")))
        #expect(!query.matches(file(named: "LMNO.jpg")))
        #expect(!query.matches(file(named: "BC.jpg")))
    }

    @Test("Terms can span the display name and the original path")
    func termsSpanNameAndPath() {
        let query = FileSearchQuery("invoices bc")
        let hit = file(named: "carved-0001.pdf", path: "/Users/bc/Documents/Invoices/Q1.pdf")
        #expect(query.matches(hit))
        let nameOnly = file(named: "BC.jpg")
        #expect(!query.matches(nameOnly))
    }

    @Test("Matching includes the original path")
    func pathMatch() {
        let query = FileSearchQuery("invoices")
        let deep = file(named: "carved-0001.pdf", path: "/Users/bc/Documents/Invoices/Q1.pdf")
        #expect(query.matches(deep))
        let shallow = file(named: "carved-0001.pdf")
        #expect(!query.matches(shallow))
    }

    @Test("Empty or whitespace-only query matches everything")
    func emptyQueryMatchesAll() {
        #expect(FileSearchQuery("").isEmpty)
        #expect(FileSearchQuery("   ").isEmpty)
        #expect(FileSearchQuery(" \n\t ").isEmpty)

        let files = [file(named: "ABCD"), file(named: "zzz")]
        #expect(FileSearchQuery("  ").filter(files).count == 2)
        #expect(FileSearchQuery("  ").matches(files[0]))
    }

    @Test("filter keeps matching files in their original order")
    func filterPreservesOrder() {
        let files = [
            file(named: "LMNOBC"),
            file(named: "zzz"),
            file(named: "BCon"),
            file(named: "plain"),
        ]
        let matches = FileSearchQuery("BC").filter(files)
        #expect(matches.map(\.displayName) == ["LMNOBC", "BCon"])
    }

    @Test("Extra whitespace between terms is ignored")
    func splitsOnWhitespace() {
        let query = FileSearchQuery("  bc\tlmno  ")
        #expect(query.terms == ["bc", "lmno"])
        #expect(query.matches(file(named: "LMNOBC.jpg")))
    }
}
