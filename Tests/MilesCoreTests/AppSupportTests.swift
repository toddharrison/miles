import Foundation
import Testing
@testable import MilesCore

/// Small reads the app's sidebar, grid badges, sort menu and Settings window need (UI-13, UI-16, UI-17).
@Suite("App support queries")
struct AppSupportTests {
    @Test func aliasesAndImplicationsAreListed() throws {
        let env = try ScannerTests.Env(); defer { env.close() }
        env.fs.addFile("/Fake/photos/a.jpg", size: 1)
        try env.scan()
        let id = try #require(try env.library.files().first?.id)
        try env.library.addTag("animal:cat", toFile: id)
        try env.library.setAlias("animal:kitty", for: "animal:cat")
        try env.library.addImplication("animal:cat", implies: "animal")
        #expect(try env.library.aliases() == [TagAlias(alias: try TagName("animal:kitty"), tag: try TagName("animal:cat"))])
        #expect(try env.library.implications() == [TagImplication(tag: try TagName("animal:cat"), implies: try TagName("animal"))])
        try env.library.removeAlias("animal:kitty")
        try env.library.removeImplication("animal:cat", implies: "animal")
        #expect(try env.library.aliases().isEmpty && env.library.implications().isEmpty)
    }

    @Test func duplicateSummaryAndBadgeSets() async throws {
        let e = try DuplicateTests.Env()
        e.add("a.jpg", DuplicateTests.bytes("one", count: 100)); e.add("b.jpg", DuplicateTests.bytes("one", count: 100))
        e.add("c.jpg", DuplicateTests.bytes("two", count: 30))
        try await e.hashEverything()
        let summary = try e.library.duplicateSummary()
        #expect(summary.exactGroups == 1 && summary.exactBytes == 100 && summary.nearGroups == 0)
        #expect(try e.library.fileIDsWithOpenDuplicates() == Set([try e.id("a.jpg"), try e.id("b.jpg")]))

        try e.library.setDuplicateGroupReviewed(try e.group(containing: "a.jpg").id, reviewed: true)
        #expect(try e.library.duplicateSummary().exactGroups == 0)
        #expect(try e.library.fileIDsWithOpenDuplicates().isEmpty)

        #expect(try e.library.fileIDsWithSuggestions().isEmpty)
        try e.write { db in
            try db.execute(sql: "INSERT INTO namespace (name) VALUES ('subject')")
            try db.execute(sql: "INSERT INTO tag (namespaceID, name, createdAt) VALUES ((SELECT id FROM namespace WHERE name = 'subject'), 'dog', ?)", arguments: [Date()])
            try db.execute(sql: """
                INSERT INTO file_tag (fileID, tagID, source, confidence, status, createdAt, layer)
                VALUES (?, (SELECT id FROM tag WHERE name = 'dog'), 'ai', 0.5, 'suggested', ?, 3)
                """, arguments: [try e.id("c.jpg"), Date()])
        }
        #expect(try e.library.fileIDsWithSuggestions() == [try e.id("c.jpg")])
    }

    @Test func theSortMenuReplacesTheSortTermAndKeepsTheRest() throws {
        #expect(QueryText.withSort("cat dog", QuerySort(key: .size, descending: true)) == "cat dog sort:-size")
        #expect(QueryText.withSort("cat sort:date \"a b\"", QuerySort(key: .name, descending: false)) == "cat \"a b\" sort:name")
        #expect(QueryText.withSort("cat SORT:-size", nil) == "cat")
        #expect(QueryText.withSort("", QuerySort(key: .date, descending: true)) == "sort:-date")
        #expect(QueryText.withSort("\"sort:x\" cat", nil) == "\"sort:x\" cat", "quoted text is not a sort term")
        #expect(QueryText.sort(in: "cat sort:-size") == QuerySort(key: .size, descending: true))
        #expect(QueryText.sort(in: "cat (") == nil)
    }
}
