import CoreGraphics
import Foundation

/// Pure hit-testing and face-frame math shared between the SwiftUI key layout and the UIKit multi-touch plane.
/// Row `r` occupies `y in [r * rowHeight, (r + 1) * rowHeight)` and each key takes width proportional to its
/// weight, matching `TypingKeyRowLayout` exactly.
enum TypingKeyPlaneGeometry {
    struct Hit: Sendable, Equatable {
        let row: Int
        let index: Int
        let key: TypingKey
        let cellRect: CGRect
        let faceRect: CGRect
    }

    static func hitTest(
        point: CGPoint,
        in size: CGSize,
        rows: [[TypingKey]],
        faceInsetX: CGFloat = 2.5,
        faceInsetY: CGFloat = CGFloat(TypingMetrics.rowSpacing) / 2
    ) -> Hit? {
        guard !rows.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let rowHeight = size.height / CGFloat(rows.count)
        guard rowHeight > 0 else { return nil }
        let rawRow = Int(floor(point.y / rowHeight))
        let rowIndex = min(max(rawRow, 0), rows.count - 1)
        let row = rows[rowIndex]
        let totalWeight = row.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0 else { return nil }

        let clampedX = min(max(point.x, 0), max(0, size.width - 0.001))
        var cursorX: CGFloat = 0
        var matchedIndex = row.count - 1
        var matchedCell = CGRect.zero
        for (index, key) in row.enumerated() {
            let width = size.width * CGFloat(key.weight / totalWeight)
            let cell = CGRect(x: cursorX, y: CGFloat(rowIndex) * rowHeight, width: width, height: rowHeight)
            if clampedX < cursorX + width || index == row.count - 1 {
                matchedIndex = index
                matchedCell = cell
                break
            }
            cursorX += width
        }

        // Indenting spacers on the middle letter row ("asdfghjkl") snap to the adjacent letter ("a" / "l"),
        // matching native iOS edge-tap forgiveness.
        if row[matchedIndex].action == .spacer {
            guard let snapped = nearestCharacterKey(in: row, from: matchedIndex) else { return nil }
            matchedIndex = snapped
            matchedCell = cellRect(row: rowIndex, index: snapped, in: size, rows: rows)
        }

        let key = row[matchedIndex]
        let leadingInset: CGFloat = matchedIndex == 0 ? 0 : faceInsetX
        let trailingInset: CGFloat = matchedIndex == row.count - 1 ? 0 : faceInsetX
        let faceRect = CGRect(
            x: matchedCell.minX + leadingInset,
            y: matchedCell.minY + faceInsetY,
            width: max(0, matchedCell.width - leadingInset - trailingInset),
            height: max(0, matchedCell.height - 2 * faceInsetY)
        )
        return Hit(row: rowIndex, index: matchedIndex, key: key, cellRect: matchedCell, faceRect: faceRect)
    }

    /// Looks up the exact `Hit` for a letter key on the letter rows (preserving active case in `rows`).
    static func hit(
        forLetter letter: Character,
        in size: CGSize,
        rows: [[TypingKey]],
        faceInsetX: CGFloat = 2.5,
        faceInsetY: CGFloat = CGFloat(TypingMetrics.rowSpacing) / 2
    ) -> Hit? {
        let needle = letter.lowercased()
        for (rowIndex, row) in rows.prefix(3).enumerated() {
            for (index, key) in row.enumerated() {
                guard case .character(let text) = key.action, text.lowercased() == needle else { continue }
                let cell = cellRect(row: rowIndex, index: index, in: size, rows: rows)
                let leadingInset: CGFloat = index == 0 ? 0 : faceInsetX
                let trailingInset: CGFloat = index == row.count - 1 ? 0 : faceInsetX
                let faceRect = CGRect(
                    x: cell.minX + leadingInset,
                    y: cell.minY + faceInsetY,
                    width: max(0, cell.width - leadingInset - trailingInset),
                    height: max(0, cell.height - 2 * faceInsetY)
                )
                return Hit(row: rowIndex, index: index, key: key, cellRect: cell, faceRect: faceRect)
            }
        }
        return nil
    }

    static func cellRect(row rowIndex: Int, index keyIndex: Int, in size: CGSize, rows: [[TypingKey]]) -> CGRect {
        guard rows.indices.contains(rowIndex), rows[rowIndex].indices.contains(keyIndex) else { return .zero }
        let row = rows[rowIndex]
        let totalWeight = row.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0 else { return .zero }
        let rowHeight = size.height / CGFloat(rows.count)
        var x: CGFloat = 0
        for index in 0..<keyIndex {
            x += size.width * CGFloat(row[index].weight / totalWeight)
        }
        let width = size.width * CGFloat(row[keyIndex].weight / totalWeight)
        return CGRect(x: x, y: CGFloat(rowIndex) * rowHeight, width: width, height: rowHeight)
    }

    private static func nearestCharacterKey(in row: [TypingKey], from index: Int) -> Int? {
        for distance in 1..<row.count {
            let right = index + distance
            if right < row.count, case .character = row[right].action { return right }
            let left = index - distance
            if left >= 0, case .character = row[left].action { return left }
        }
        return nil
    }
}
