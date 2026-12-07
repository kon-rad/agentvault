import XCTest
@testable import AgentVaultCore

final class RepositoryCodePagesTests: XCTestCase {
    func testPreservesEveryCharacterAcrossLongLinesAndPages() {
        let source = String(repeating: "abcdef😀\t", count: 70_000) + "\r\nlast\n"
        let result = RepositoryCodePages(source, columns: 80, rows: 48)
        XCTAssertGreaterThan(result.pages.count, 1)
        XCTAssertEqual(result.pages.joined(), source)
        XCTAssertTrue(result.pages.allSatisfy { $0.count <= 80 * 48 + 48 })
    }

    func testEmptyAndBoundaryLineEndings() {
        XCTAssertEqual(RepositoryCodePages("").pages, [""])
        for source in ["a\nb\r\nc\rd", "ab\ncd", "👨‍👩‍👧‍👦🙂é\n", "0123456789"] {
            XCTAssertEqual(RepositoryCodePages(source, columns: 2, rows: 2).pages.joined(), source)
        }
    }

    func testTabsAndWideCharactersReserveEnoughColumns() {
        XCTAssertEqual(RepositoryCodePages("1234567\tZ", columns: 8, rows: 1).pages, ["1234567\t", "Z"])
        XCTAssertEqual(RepositoryCodePages("abcd界Z", columns: 6, rows: 1).pages, ["abcd界", "Z"])
        XCTAssertEqual(RepositoryCodePages("12345678\nZ", columns: 8, rows: 1).pages, ["12345678\n", "Z"])
    }
}
