import Foundation

public enum ResultLayout {
    /// Cocoa coordinates, including displays to the left of the main display.
    public static func frame(near r: CGRect, size: CGSize, within area: CGRect) -> CGRect {
        let w = min(size.width, area.width), h = min(size.height, area.height)
        let right = r.maxX + 10, left = r.minX - w - 10
        var x = right, y = r.maxY - h
        if right + w > area.maxX {
            if left >= area.minX { x = left }
            else {
                x = r.maxX - w
                if r.minY - 10 - h >= area.minY { y = r.minY - 10 - h }
                else if r.maxY + 10 + h <= area.maxY { y = r.maxY + 10 }
            }
        }
        return CGRect(x: min(max(x, area.minX), area.maxX - w),
                      y: min(max(y, area.minY), area.maxY - h), width: w, height: h)
    }

    /// Keep a small result beside the selection. On wide sheets the grid
    /// scrolls horizontally instead of expanding over the original image.
    public static func tableSize(rows: Int, columns: Int, hasNote: Bool) -> CGSize {
        let width = min(540, max(366, 70 + min(4, columns) * 118))
        let height = min(430, 134 + min(12, rows) * 28 + (hasNote ? 28 : 0))
        return CGSize(width: width, height: height)
    }

    public static func columnWidth(_ count: Int, available: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let gaps = CGFloat(count - 1) * 3
        return max(90, floor((available - 36 - gaps) / CGFloat(count)))
    }

    /// A column containing only icons/empty cells is not evidence of a table.
    /// Preserve sparse rows for manual correction and export.
    public static func isTable(_ rows: [[String]]) -> Bool {
        rows.lazy.filter { row in
            row.lazy.filter { $0.contains { $0.isNumber || $0.isLetter } }.prefix(2).count == 2
        }.prefix(2).count == 2
    }
}
