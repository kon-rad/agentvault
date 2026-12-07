import Foundation

/// Shared proportions for repository file rectangles. One 60-line reference page
/// corresponds to one third of a US Letter page in the immersive default view.
public enum RepositoryPageMetrics {
    public static let width = 60.0
    public static let standardHeight = width * 11 / 8.5
    public static let immersiveWidthMeters = 0.2159 / 3
    public static let axisGap = 3.0

    /// Short files remain visible, and long files grow smoothly towards four pages.
    public static func height(lineCount: Int?, readableCode: Bool = false) -> Double {
        guard let lineCount else { return standardHeight }
        let pages = max(1.0 / 3.0, Double(max(0, lineCount)) / 60)
        let scaled = pages <= 2 ? pages : 2 + 2 * ((pages - 2) / pages)
        let result = standardHeight * scaled
        return readableCode ? max(standardHeight, result) : result
    }
}
