import CoreGraphics

/// Rebuilds reading layout from Vision's scattered text fragments. Joining fragments by vertical order alone
/// loses indentation, side-by-side columns, and paragraph gaps. A clear vertical gutter splits columns first;
/// each column then groups fragments into visual rows and places them at absolute character columns.
enum TextLayout {
    struct Fragment: Sendable {
        let text: String
        /// Vision's normalized rectangle with a bottom-left origin.
        let box: CGRect
    }

    private struct Item {
        let text: String
        let box: CGRect
        let displayWidth: Int
    }

    private struct RowBand {
        var range: Range<Int>
        var box: CGRect
    }

    private enum PendingSegment {
        case column([Item])
        case blankLine
    }

    private static let minColumnRows = 4
    private static let maxIndentColumns = 200
    private static let maxBlankLines = 2
    private static let paragraphGapMultiplier: CGFloat = 1.6
    private static let spaceBuffer = String(repeating: " ", count: maxIndentColumns)

    static func lines(from fragments: [Fragment]) -> [String] {
        var sanitized: [Item] = []
        sanitized.reserveCapacity(fragments.count)
        for fragment in fragments {
            guard let box = validBox(fragment.box) else { continue }
            guard let (text, width) = normalizeAndMeasure(fragment.text) else { continue }
            sanitized.append(Item(text: text, box: box, displayWidth: width))
        }
        guard !sanitized.isEmpty else { return [] }

        sanitized.sort { lhs, rhs in
            if lhs.box.midY != rhs.box.midY {
                return lhs.box.midY > rhs.box.midY
            }
            return lhs.box.minX < rhs.box.minX
        }

        var out: [String] = []
        var pending: [PendingSegment] = [.column(sanitized)]
        var rowScratch: [Item] = []

        while let segment = pending.popLast() {
            switch segment {
            case .blankLine:
                out.append("")
            case .column(let items):
                let columnWidth = estimatedColumnWidth(for: items)
                if let (left, right) = columnSplit(midYDescending: items, columnWidth: columnWidth) {
                    pending.append(.column(right))
                    pending.append(.blankLine)
                    pending.append(.column(left))
                    continue
                }
                appendColumnLines(midYDescending: items, columnWidth: columnWidth, rowScratch: &rowScratch, into: &out)
            }
        }
        return out
    }

    private static func appendColumnLines(
        midYDescending items: [Item],
        columnWidth: CGFloat?,
        rowScratch: inout [Item],
        into out: inout [String]
    ) {
        let rows = group(midYDescending: items)

        // Calibrate blank lines against the row pitch. Vision boxes hug glyphs, so box height would
        // misread normal line spacing as paragraph breaks.
        var steps: [CGFloat] = []
        if rows.count > 1 {
            steps.reserveCapacity(rows.count - 1)
            for index in 1..<rows.count {
                let delta = rows[index - 1].box.midY - rows[index].box.midY
                if delta.isFinite && delta > 0 {
                    steps.append(delta)
                }
            }
        }
        let pitch = lowerMedian(&steps)

        var left = rows[0].box.minX
        for index in 1..<rows.count {
            let minX = rows[index].box.minX
            if minX < left {
                left = minX
            }
        }

        out.reserveCapacity(out.count + rows.count)
        for index in rows.indices {
            // A clearly larger step is a blank line or paragraph gap; cap large whitespace at two lines.
            if index > 0 {
                let step = rows[index - 1].box.midY - rows[index].box.midY
                let blankLines = blankLineCount(step: step, pitch: pitch)
                for _ in 0..<blankLines {
                    out.append("")
                }
            }

            let range = rows[index].range
            if range.count == 1 {
                let item = items[range.lowerBound]
                let column = spaces(item.box.minX - left, columnWidth)
                if column == 0 {
                    out.append(item.text)
                } else {
                    var line = ""
                    line.reserveCapacity(column + item.text.utf8.count)
                    line.append(contentsOf: spaceBuffer.prefix(column))
                    line.append(item.text)
                    out.append(line)
                }
                continue
            }

            // Place each fragment at its absolute column instead of accumulating gaps,
            // so table cells that share a left edge line up.
            rowScratch.removeAll(keepingCapacity: true)
            rowScratch.append(contentsOf: items[range])
            rowScratch.sort { lhs, rhs in
                if lhs.box.minX != rhs.box.minX {
                    return lhs.box.minX < rhs.box.minX
                }
                return lhs.box.midY > rhs.box.midY
            }

            var line = ""
            var currentColumn = 0
            for item in rowScratch {
                let column = spaces(item.box.minX - left, columnWidth)
                if currentColumn < column {
                    let padding = column - currentColumn
                    line.append(contentsOf: spaceBuffer.prefix(padding))
                    currentColumn += padding
                } else if !line.isEmpty {
                    line.append(" ")
                    currentColumn += 1
                }
                line.append(item.text)
                currentColumn += item.displayWidth
            }
            out.append(line)
        }
    }

    /// Fragments overlapping vertically by at least half belong to one visual row.
    private static func group(midYDescending items: [Item]) -> [RowBand] {
        var rows: [RowBand] = []
        rows.reserveCapacity(items.count)
        for index in items.indices {
            let box = items[index].box
            if let lastIndex = rows.indices.last, overlaps(rows[lastIndex].box, box) {
                rows[lastIndex].range = rows[lastIndex].range.lowerBound..<(index + 1)
                rows[lastIndex].box = rows[lastIndex].box.union(box)
            } else {
                rows.append(RowBand(range: index..<(index + 1), box: box))
            }
        }
        return rows
    }

    private static func appendBand(_ box: CGRect, to bands: inout [CGRect]) {
        if let lastIndex = bands.indices.last, overlaps(bands[lastIndex], box) {
            bands[lastIndex] = bands[lastIndex].union(box)
        } else {
            bands.append(box)
        }
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        min(a.maxY, b.maxY) - max(a.minY, b.minY) >= 0.5 * min(a.height, b.height)
    }

    /// Finds a vertical gutter separating two columns. All three conditions must hold, preferring no split
    /// over reading a table column by column: the gutter is wider than word spacing, each side has enough
    /// rows, and the rows on both sides do not line up. Table cells share rows, so the last check rejects them.
    private static func columnSplit(midYDescending items: [Item], columnWidth: CGFloat?) -> ([Item], [Item])? {
        guard items.count >= minColumnRows * 2 else { return nil }

        var xSpans: [(minX: CGFloat, maxX: CGFloat)] = []
        xSpans.reserveCapacity(items.count)
        var overallMaxX = items[0].box.maxX
        for item in items {
            let minX = item.box.minX
            let maxX = item.box.maxX
            xSpans.append((minX: minX, maxX: maxX))
            if maxX > overallMaxX {
                overallMaxX = maxX
            }
        }
        xSpans.sort { lhs, rhs in
            if lhs.minX != rhs.minX {
                return lhs.minX < rhs.minX
            }
            return lhs.maxX < rhs.maxX
        }

        let spanWidth = overallMaxX - xSpans[0].minX
        guard spanWidth.isFinite, spanWidth > 0 else { return nil }
        let minWidth = max(3 * (columnWidth ?? 0), 0.04 * spanWidth)
        guard minWidth.isFinite, minWidth > 0 else { return nil }

        var cursor = xSpans[0].maxX
        var candidates: [(lo: CGFloat, hi: CGFloat)] = []
        for index in 1..<xSpans.count {
            let span = xSpans[index]
            let gap = span.minX - cursor
            if gap >= minWidth,
               index >= minColumnRows,
               xSpans.count - index >= minColumnRows {
                candidates.append((lo: cursor, hi: span.minX))
            }
            if span.maxX > cursor {
                cursor = span.maxX
            }
        }
        guard !candidates.isEmpty else { return nil }

        candidates.sort { lhs, rhs in
            let lhsWidth = lhs.hi - lhs.lo
            let rhsWidth = rhs.hi - rhs.lo
            if lhsWidth != rhsWidth {
                return lhsWidth > rhsWidth
            }
            return lhs.lo < rhs.lo
        }

        var leftBands: [CGRect] = []
        var rightBands: [CGRect] = []
        for candidate in candidates {
            leftBands.removeAll(keepingCapacity: true)
            rightBands.removeAll(keepingCapacity: true)
            for item in items {
                if item.box.maxX <= candidate.lo {
                    appendBand(item.box, to: &leftBands)
                } else {
                    appendBand(item.box, to: &rightBands)
                }
            }
            guard leftBands.count >= minColumnRows, rightBands.count >= minColumnRows else { continue }

            let pairedLimit = (leftBands.count * 4 + 4) / 5
            if countPairedBands(leftBands, rightBands, stopAt: pairedLimit) < pairedLimit {
                var left: [Item] = []
                var right: [Item] = []
                left.reserveCapacity(items.count / 2)
                right.reserveCapacity(items.count / 2)
                for item in items {
                    if item.box.maxX <= candidate.lo {
                        left.append(item)
                    } else {
                        right.append(item)
                    }
                }
                return (left, right)
            }
        }
        return nil
    }

    private static func countPairedBands(_ leftBands: [CGRect], _ rightBands: [CGRect], stopAt limit: Int) -> Int {
        var leftMonotonic = true
        for index in 1..<leftBands.count where leftBands[index].maxY > leftBands[index - 1].maxY {
            leftMonotonic = false
            break
        }
        var rightMonotonic = true
        if leftMonotonic {
            for index in 1..<rightBands.count {
                if rightBands[index].minY > rightBands[index - 1].minY ||
                    rightBands[index].maxY > rightBands[index - 1].maxY {
                    rightMonotonic = false
                    break
                }
            }
        }

        var paired = 0
        if leftMonotonic && rightMonotonic {
            var rightStart = 0
            let rightCount = rightBands.count
            for leftBand in leftBands {
                while rightStart < rightCount && rightBands[rightStart].minY > leftBand.maxY {
                    rightStart += 1
                }
                var k = rightStart
                while k < rightCount && rightBands[k].maxY >= leftBand.minY {
                    if overlaps(leftBand, rightBands[k]) {
                        paired += 1
                        break
                    }
                    k += 1
                }
                if paired >= limit {
                    return paired
                }
            }
            return paired
        }

        for leftBand in leftBands {
            if rightBands.contains(where: { overlaps(leftBand, $0) }) {
                paired += 1
                if paired >= limit {
                    return paired
                }
            }
        }
        return paired
    }

    private static func validBox(_ box: CGRect) -> CGRect? {
        guard !box.isNull, !box.isInfinite else { return nil }
        let rect = box.standardized
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite,
              rect.maxX.isFinite,
              rect.maxY.isFinite
        else {
            return nil
        }
        return rect
    }

    private static func normalizeAndMeasure(_ raw: String) -> (String, Int)? {
        guard !raw.isEmpty else { return nil }
        let utf8 = raw.utf8
        var allPrintableASCII = true
        for byte in utf8 {
            if byte < 0x20 || byte >= 0x7F {
                allPrintableASCII = false
                break
            }
        }
        if allPrintableASCII {
            if utf8[utf8.startIndex] != 0x20 && utf8[utf8.index(before: utf8.endIndex)] != 0x20 {
                return (raw, utf8.count)
            }
            guard let start = utf8.firstIndex(where: { $0 != 0x20 }) else { return nil }
            var end = utf8.endIndex
            while end > start {
                let prev = utf8.index(before: end)
                if utf8[prev] != 0x20 {
                    break
                }
                end = prev
            }
            let slice = raw[start..<end]
            return (String(slice), slice.utf8.count)
        }

        guard let start = raw.firstIndex(where: { !$0.isWhitespace }) else {
            return nil
        }
        var end = raw.endIndex
        while end > start {
            let prev = raw.index(before: end)
            if !raw[prev].isWhitespace {
                break
            }
            end = prev
        }
        let slice = raw[start..<end]
        var width = 0
        var hasNewline = false
        for ch in slice {
            if ch.isNewline {
                hasNewline = true
                width += 1
            } else {
                width += displayWidth(of: ch)
            }
        }
        if !hasNewline {
            let text = (start == raw.startIndex && end == raw.endIndex) ? raw : String(slice)
            return (text, width)
        }
        var normalized = ""
        normalized.reserveCapacity(slice.utf8.count)
        for ch in slice {
            normalized.append(ch.isNewline ? " " : ch)
        }
        return (normalized, width)
    }

    private static func estimatedColumnWidth(for items: [Item]) -> CGFloat? {
        var columnWidths: [CGFloat] = []
        columnWidths.reserveCapacity(items.count)
        for item in items where item.displayWidth > 0 && item.box.width > 0 {
            let width = item.box.width / CGFloat(item.displayWidth)
            if width.isFinite && width > 0 {
                columnWidths.append(width)
            }
        }
        if let width = median(&columnWidths) {
            return width
        }

        var heights: [CGFloat] = []
        for item in items where item.box.height > 0 {
            heights.append(item.box.height)
        }
        if let height = median(&heights) {
            let half = height * 0.5
            if half > 0 {
                return half
            }
        }
        return nil
    }

    private static func blankLineCount(step: CGFloat, pitch: CGFloat?) -> Int {
        guard let pitch, step > 0 else { return 0 }
        let ratio = step / pitch
        guard ratio.isFinite else { return maxBlankLines }
        guard ratio > paragraphGapMultiplier else { return 0 }
        if ratio >= CGFloat(maxBlankLines + 1) { return maxBlankLines }
        return Int(ratio.rounded()) - 1
    }

    private static func spaces(_ gap: CGFloat, _ columnWidth: CGFloat?) -> Int {
        guard let columnWidth, gap > 0 else { return 0 }
        let ratio = gap / columnWidth
        guard ratio.isFinite, ratio < CGFloat(maxIndentColumns) else { return maxIndentColumns }
        return Int(ratio.rounded())
    }

    private static func median(_ values: inout [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        values.sort()
        let mid = values.count / 2
        if values.count.isMultiple(of: 2) {
            return values[mid - 1] + (values[mid] - values[mid - 1]) / 2
        }
        return values[mid]
    }

    private static func lowerMedian(_ values: inout [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        values.sort()
        return values[(values.count - 1) / 2]
    }

    private static func displayWidth(of character: Character) -> Int {
        if let ascii = character.asciiValue {
            return (ascii >= 0x20 && ascii < 0x7F) || ascii == 0x09 ? 1 : 0
        }
        let scalars = character.unicodeScalars
        let firstIndex = scalars.startIndex
        let nextIndex = scalars.index(after: firstIndex)
        if nextIndex == scalars.endIndex {
            let scalar = scalars[firstIndex]
            let value = scalar.value
            if isEastAsianWide(value) {
                return 2
            }
            let props = scalar.properties
            if props.isEmojiPresentation {
                return 2
            }
            switch props.generalCategory {
            case .nonspacingMark, .enclosingMark, .format, .control:
                return 0
            default:
                return 1
            }
        }

        var hasEmoji = false
        var hasEmojiPresentation = false
        var hasEmojiSelector = false
        var hasTextSelector = false
        var hasKeycap = false
        var hasRegionalIndicator = false
        var firstVisibleScalar: Unicode.Scalar?

        for scalar in scalars {
            let value = scalar.value
            if value == 0xFE0F {
                hasEmojiSelector = true
                continue
            }
            if value == 0xFE0E {
                hasTextSelector = true
                continue
            }
            if value == 0x20E3 {
                hasKeycap = true
                continue
            }
            if (0x1F1E6...0x1F1FF).contains(value) {
                hasRegionalIndicator = true
            }
            let props = scalar.properties
            if props.isEmojiPresentation {
                hasEmojiPresentation = true
            }
            if value >= 0x80 && props.isEmoji {
                hasEmoji = true
            }
            if firstVisibleScalar == nil {
                switch props.generalCategory {
                case .nonspacingMark, .enclosingMark, .format, .control:
                    break
                default:
                    firstVisibleScalar = scalar
                }
            }
        }

        if hasKeycap || hasRegionalIndicator {
            return 2
        }
        if hasEmojiSelector && hasEmoji {
            return 2
        }
        if hasEmojiPresentation && !hasTextSelector {
            return 2
        }
        guard let scalar = firstVisibleScalar else {
            return 0
        }
        return isEastAsianWide(scalar.value) ? 2 : 1
    }

    private static func isEastAsianWide(_ value: UInt32) -> Bool {
        switch value {
        case 0x1100...0x115F,
             0x2329...0x232A,
             0x2E80...0x3029,
             0x302E...0x303E,
             0x3040...0x3098,
             0x309B...0x4DBF,
             0x4E00...0xA4CF,
             0xA960...0xA97F,
             0xAC00...0xD7A3,
             0xF900...0xFAFF,
             0xFE10...0xFE19,
             0xFE30...0xFE6F,
             0xFF00...0xFF60,
             0xFFE0...0xFFE6,
             0x1B000...0x1B2FF,
             0x1F200...0x1F2FF,
             0x20000...0x2FFFD,
             0x30000...0x3FFFD:
            return true
        default:
            return false
        }
    }
}
