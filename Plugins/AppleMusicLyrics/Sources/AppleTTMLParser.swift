import Foundation

struct ParsedAppleTTML: Equatable {
    let lines: [LyricLine]
    let wordTiming: WordTimingQuality
}

enum AppleTTMLParser {
    static func parse(_ content: String) throws -> ParsedAppleTTML {
        let data = Data(content.utf8)

        let delegate = TTMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false

        guard parser.parse() else {
            throw parser.parserError ?? ParseError.invalidDocument
        }

        var lines = delegate.lines
        if !isSortedByTime(lines) {
            lines.sort { $0.time < $1.time }
        }
        return ParsedAppleTTML(
            lines: lines,
            wordTiming: delegate.hasTimedSpan ? .exact : .none
        )
    }

    private final class TTMLDelegate: NSObject, XMLParserDelegate {
        var lines: [LyricLine] = []
        var hasTimedSpan = false

        private var depth = 0
        private var bodyDepth: Int?
        private var inLine = false
        private var lineStart: TimeInterval?
        private var lineEnd: TimeInterval?
        private var pendingText = ""
        private var lineWords: [LyricWord] = []
        private var spans: [SpanBuilder] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            depth += 1
            let name = localName(elementName, qualifiedName: qName)
            if name == "body" {
                bodyDepth = depth
                return
            }
            guard bodyDepth != nil else { return }

            if name == "p" {
                inLine = true
                lineStart = time(attributeDict["begin"])
                lineEnd = time(attributeDict["end"])
                pendingText.removeAll(keepingCapacity: true)
                lineWords.removeAll(keepingCapacity: true)
                spans.removeAll(keepingCapacity: true)
            } else if name == "span", inLine, let start = time(attributeDict["begin"]) {
                spans.append(
                    SpanBuilder(
                        depth: depth,
                        text: "",
                        start: start,
                        end: time(attributeDict["end"])
                    )
                )
            } else if name == "br", inLine {
                pendingText.append("\n")
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName, qualifiedName: qName)

            if name == "span", spans.last?.depth == depth, let span = spans.popLast() {
                flush(span: span)
            } else if name == "p", inLine {
                finishLine()
                inLine = false
                lineStart = nil
                lineEnd = nil
                pendingText.removeAll(keepingCapacity: true)
                spans.removeAll(keepingCapacity: true)
            } else if name == "body", bodyDepth == depth {
                bodyDepth = nil
            }
            depth -= 1
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inLine else { return }
            if !spans.isEmpty {
                spans[spans.count - 1].text.append(string)
            } else {
                pendingText.append(string)
            }
        }

        private func flush(span: SpanBuilder) {
            let rawText = normalizedWhitespace(span.text)
            guard !rawText.isEmpty else { return }

            let text: String
            if pendingText.isEmpty {
                text = rawText
            } else {
                let normalizedPending = normalizedWhitespace(pendingText)
                pendingText.removeAll(keepingCapacity: true)
                if normalizedPending.isEmpty {
                    text = rawText
                } else {
                    var combined = String()
                    combined.reserveCapacity(normalizedPending.utf8.count + rawText.utf8.count)
                    combined.append(normalizedPending)
                    combined.append(rawText)
                    text = combined
                }
            }

            lineWords.append(
                LyricWord(
                    text: text,
                    start: span.start,
                    end: max(span.end ?? lineEnd ?? span.start + 0.1, span.start + 0.01)
                )
            )
            hasTimedSpan = true
        }

        private func finishLine() {
            if lineWords.isEmpty {
                let text = trimWhitespaceAndNewlines(normalizedWhitespace(pendingText))
                guard !text.isEmpty else { return }
                let start = lineStart ?? 0
                lineWords.append(
                    LyricWord(
                        text: text,
                        start: start,
                        end: max(lineEnd ?? start + 0.2, start + 0.01)
                    )
                )
            } else if !pendingText.isEmpty {
                let trailing = normalizedWhitespace(pendingText)
                if !trailing.isEmpty {
                    let lastIndex = lineWords.count - 1
                    let last = lineWords[lastIndex]
                    var combined = String()
                    combined.reserveCapacity(last.text.utf8.count + trailing.utf8.count)
                    combined.append(last.text)
                    combined.append(trailing)
                    lineWords[lastIndex] = LyricWord(text: combined, start: last.start, end: last.end)
                }
            }

            trimEdges(of: &lineWords)
            guard !lineWords.isEmpty else { return }

            let text: String
            if lineWords.count == 1 {
                text = lineWords[0].text
            } else {
                var totalUTF8 = 0
                for word in lineWords {
                    totalUTF8 += word.text.utf8.count
                }
                var joined = String()
                joined.reserveCapacity(totalUTF8)
                for word in lineWords {
                    joined.append(word.text)
                }
                text = joined
            }

            guard hasNonWhitespaceOrNewline(text) else { return }
            let start = lineStart ?? lineWords[0].start
            var words: [LyricWord] = []
            swap(&words, &lineWords)
            lines.append(
                LyricLine(
                    time: start,
                    end: lineEnd,
                    text: text,
                    words: words
                )
            )
        }

        private func localName(_ elementName: String, qualifiedName: String?) -> Substring {
            let value = qualifiedName ?? elementName
            guard let colon = value.lastIndex(of: ":") else {
                return value[...]
            }
            return value[value.index(after: colon)...]
        }
    }

    private static func isSortedByTime(_ lines: [LyricLine]) -> Bool {
        guard lines.count > 1 else { return true }
        for index in 1..<lines.count where lines[index - 1].time > lines[index].time {
            return false
        }
        return true
    }

    private static func time(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let value = trimmedWhitespaceSlice(raw)
        guard !value.isEmpty else { return nil }

        if value.hasSuffix("ms") {
            if let milliseconds = Double(value.dropLast(2)) {
                return milliseconds / 1000
            }
        } else if value.hasSuffix("s") {
            if let seconds = Double(value.dropLast()) {
                return seconds
            }
        }

        var p0: Double = 0
        var p1: Double = 0
        var p2: Double = 0
        var count = 0

        let utf8 = value.utf8
        var segmentStart = utf8.startIndex
        var cursor = segmentStart

        while cursor <= utf8.endIndex {
            let isEnd = cursor == utf8.endIndex
            if isEnd || utf8[cursor] == UInt8(ascii: ":") {
                if segmentStart < cursor {
                    guard count < 3,
                          let parsed = Double(value[segmentStart..<cursor]) else {
                        return nil
                    }
                    switch count {
                    case 0: p0 = parsed
                    case 1: p1 = parsed
                    default: p2 = parsed
                    }
                    count += 1
                }
                if isEnd { break }
                cursor = utf8.index(after: cursor)
                segmentStart = cursor
            } else {
                cursor = utf8.index(after: cursor)
            }
        }

        switch count {
        case 1:
            return p0
        case 2:
            return p1 + p0 * 60
        case 3:
            return (p2 + p1 * 60) + p0 * 3600
        default:
            return nil
        }
    }

    private static func trimmedWhitespaceSlice(_ raw: String) -> Substring {
        let utf8 = raw.utf8
        guard let first = utf8.first, let last = utf8.last else { return raw[...] }
        if first > 0x20, first < 0x80, last > 0x20, last < 0x80 {
            return raw[...]
        }
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let previous = scalars.index(before: end)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[previous]) {
                end = previous
            } else {
                break
            }
        }
        return raw[start..<end]
    }

    private static func trimWhitespaceAndNewlines(_ text: String) -> String {
        let slice = trimmedWhitespaceSlice(text)
        if slice.startIndex == text.startIndex && slice.endIndex == text.endIndex {
            return text
        }
        return String(slice)
    }

    private static func hasNonWhitespaceOrNewline(_ text: String) -> Bool {
        for byte in text.utf8 {
            if byte < 0x80 {
                if byte != 0x20 && (byte < 0x09 || byte > 0x0D) {
                    return true
                }
            } else {
                return text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
            }
        }
        return false
    }

    private static func normalizedWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        var allASCII = true
        var needsNormalization = false
        var previousWasSpace = false

        for byte in text.utf8 {
            if byte == 0x20 {
                if previousWasSpace {
                    needsNormalization = true
                }
                previousWasSpace = true
            } else if byte >= 0x09 && byte <= 0x0D {
                needsNormalization = true
                previousWasSpace = true
            } else if byte >= 0x80 {
                allASCII = false
                break
            } else {
                previousWasSpace = false
            }
        }

        if allASCII {
            if !needsNormalization {
                return text
            }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf8.count)
            var previousWasWhitespace = false
            for byte in text.utf8 {
                if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    if !previousWasWhitespace {
                        bytes.append(0x20)
                    }
                    previousWasWhitespace = true
                } else {
                    bytes.append(byte)
                    previousWasWhitespace = false
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        needsNormalization = false
        previousWasSpace = false
        for scalar in text.unicodeScalars {
            if scalar == " " {
                if previousWasSpace {
                    needsNormalization = true
                    break
                }
                previousWasSpace = true
            } else if scalar.properties.isWhitespace
                || (previousWasSpace && scalar.properties.isGraphemeExtend) {
                needsNormalization = true
                break
            } else {
                previousWasSpace = false
            }
        }

        if !needsNormalization {
            return text
        }

        var result = ""
        result.reserveCapacity(text.utf8.count)
        var previousWasWhitespace = false
        for character in text {
            if character.isWhitespace {
                if !previousWasWhitespace { result.append(" ") }
                previousWasWhitespace = true
            } else {
                result.append(character)
                previousWasWhitespace = false
            }
        }
        return result
    }

    private static func trimEdges(of words: inout [LyricWord]) {
        guard !words.isEmpty else { return }

        let first = words[0]
        let trimmedFirst = trimLeadingWhitespace(first.text)
        if trimmedFirst != first.text {
            words[0] = LyricWord(text: trimmedFirst, start: first.start, end: first.end)
        }

        let lastIndex = words.count - 1
        let last = words[lastIndex]
        let trimmedLast = trimTrailingWhitespace(last.text)
        if trimmedLast != last.text {
            words[lastIndex] = LyricWord(text: trimmedLast, start: last.start, end: last.end)
        }

        if words[0].text.isEmpty || words[lastIndex].text.isEmpty {
            words.removeAll { $0.text.isEmpty }
        }
    }

    private static func trimLeadingWhitespace(_ text: String) -> String {
        guard let firstByte = text.utf8.first else { return text }
        if firstByte > 0x20 && firstByte < 0x80 {
            return text
        }
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex, CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            start = scalars.index(after: start)
        }
        return start == scalars.startIndex ? text : String(text[start...])
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        guard let lastByte = text.utf8.last else { return text }
        if lastByte > 0x20 && lastByte < 0x80 {
            return text
        }
        let scalars = text.unicodeScalars
        var end = scalars.endIndex
        while end > scalars.startIndex {
            let previous = scalars.index(before: end)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[previous]) {
                end = previous
            } else {
                break
            }
        }
        return end == scalars.endIndex ? text : String(text[..<end])
    }

    private struct SpanBuilder {
        let depth: Int
        var text: String
        let start: TimeInterval
        let end: TimeInterval?
    }

    enum ParseError: Error {
        case invalidDocument
    }
}
