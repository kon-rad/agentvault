import Foundation

/// Partitions complete source into readable, fixed-size page faces without losing
/// characters. Wrap at grapheme boundaries; preserve all original line endings.
public struct RepositoryCodePages: Sendable {
    public let pages: [String]
    public static let columns = 80
    public static let rows = 48

    public init(_ text: String, columns: Int = Self.columns, rows: Int = Self.rows) {
        let width = max(1, columns)
        let height = max(1, rows)
        var output: [String] = []
        var page = ""
        var column = 0
        var line = 0
        for character in text {
            let newline = character == "\n" || character == "\r" || character == "\r\n"
            // Reserve two columns for non-ASCII graphemes and eight-column tab
            // stops so wide glyphs and indentation cannot silently clip a page.
            var advance = character == "\t" ? 8 - (column % 8)
                : (character.unicodeScalars.allSatisfy { $0.value < 128 } ? 1 : 2)
            if !newline && column > 0 && column + advance > width {
                line += 1
                column = 0
                if character == "\t" { advance = min(8, width) }
            }
            if line == height {
                output.append(page)
                page = ""
                line = 0
            }
            page.append(character)
            if newline {
                line += 1
                column = 0
            } else {
                column = min(width, column + advance)
            }
        }
        if !page.isEmpty || output.isEmpty { output.append(page) }
        pages = output
    }
}
