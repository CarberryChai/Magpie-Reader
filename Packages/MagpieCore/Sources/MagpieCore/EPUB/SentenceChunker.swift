import Foundation

public struct SentenceSpan: Equatable, Sendable {
    public let text: String
    /// Character offset range inside the original paragraph text.
    public let range: Range<Int>

    public init(text: String, range: Range<Int>) {
        self.text = text
        self.range = range
    }
}

public struct SentenceChunker: Sendable {
    public static let defaultMaxLength = 220

    private static let cjkTerminators: Set<Character> = ["。", "！", "？", "；"]
    private static let latinTerminators: Set<Character> = [".", "!", "?"]
    private static let closingCharacters: Set<Character> = ["\"", "”", "’", "」", "』", ")", "）", "】", "]"]
    private static let softBreakCharacters: Set<Character> = ["，", "、", ",", ";", ":", "：", " "]
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e", "no", "fig",
    ]

    public let maxLength: Int

    public init(maxLength: Int = defaultMaxLength) {
        self.maxLength = max(20, maxLength)
    }

    public func split(_ paragraph: String) -> [SentenceSpan] {
        let chars = Array(paragraph)
        guard !chars.isEmpty else { return [] }

        var rawRanges: [Range<Int>] = []
        var segmentStart = 0
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if Self.cjkTerminators.contains(ch) || ch == "…" {
                var end = i + 1
                while end < chars.count && chars[end] == "…" {
                    end += 1
                }
                end = advanceClosingCharacters(chars, from: end)
                rawRanges.append(segmentStart..<end)
                segmentStart = end
                i = end
                continue
            }

            if Self.latinTerminators.contains(ch) {
                if ch == ".", shouldKeepDecimalOrAbbreviation(chars: chars, dotIndex: i) {
                    i += 1
                    continue
                }
                var end = i + 1
                while end < chars.count && Self.latinTerminators.contains(chars[end]) {
                    end += 1
                }
                end = advanceClosingCharacters(chars, from: end)

                let followedByBoundary = end >= chars.count || chars[end].isWhitespace || chars[end].isCJK
                if followedByBoundary {
                    rawRanges.append(segmentStart..<end)
                    segmentStart = end
                    i = end
                    continue
                }
            }

            i += 1
        }

        if segmentStart < chars.count {
            rawRanges.append(segmentStart..<chars.count)
        }

        var result: [SentenceSpan] = []
        for range in rawRanges {
            for subrange in splitLongRange(chars: chars, range: range) {
                if let trimmed = trimWhitespace(chars: chars, range: subrange) {
                    let text = String(chars[trimmed])
                    result.append(SentenceSpan(text: text, range: trimmed))
                }
            }
        }
        return result
    }

    public func sentence(
        containingCharOffset charOffset: Int,
        in paragraph: String
    ) -> (index: Int, span: SentenceSpan)? {
        let spans = split(paragraph)
        guard !spans.isEmpty else { return nil }
        let offset = max(0, charOffset)
        if let exact = spans.enumerated().first(where: { $0.element.range.contains(offset) }) {
            return (exact.offset, exact.element)
        }
        if let next = spans.enumerated().first(where: { $0.element.range.lowerBound >= offset }) {
            return (next.offset, next.element)
        }
        let lastIndex = spans.count - 1
        return (lastIndex, spans[lastIndex])
    }

    private func advanceClosingCharacters(_ chars: [Character], from start: Int) -> Int {
        var index = start
        while index < chars.count && Self.closingCharacters.contains(chars[index]) {
            index += 1
        }
        return index
    }

    private func shouldKeepDecimalOrAbbreviation(chars: [Character], dotIndex: Int) -> Bool {
        // Decimal number like 3.14
        if dotIndex > 0 && dotIndex + 1 < chars.count,
           chars[dotIndex - 1].isNumber && chars[dotIndex + 1].isNumber {
            return true
        }

        // Common abbreviations like Mr. Dr. e.g.
        var wordStart = dotIndex
        while wordStart > 0 && (chars[wordStart - 1].isLetter || chars[wordStart - 1] == ".") {
            wordStart -= 1
        }
        let token = String(chars[wordStart..<dotIndex]).lowercased()
        if Self.abbreviations.contains(token) {
            return true
        }
        return false
    }

    private func splitLongRange(chars: [Character], range: Range<Int>) -> [Range<Int>] {
        guard range.count > maxLength else { return [range] }

        var output: [Range<Int>] = []
        var cursor = range.lowerBound

        while cursor < range.upperBound {
            let remaining = range.upperBound - cursor
            if remaining <= maxLength {
                output.append(cursor..<range.upperBound)
                break
            }

            let windowEnd = cursor + maxLength
            let searchStart = cursor + max(maxLength / 2, 1)
            var splitIndex: Int?

            for idx in stride(from: windowEnd - 1, through: searchStart, by: -1) {
                if Self.softBreakCharacters.contains(chars[idx]) {
                    splitIndex = idx + 1
                    break
                }
            }

            let cut = splitIndex ?? windowEnd
            output.append(cursor..<cut)
            cursor = cut
        }

        return output
    }

    private func trimWhitespace(chars: [Character], range: Range<Int>) -> Range<Int>? {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper && chars[lower].isWhitespace {
            lower += 1
        }
        while upper > lower && chars[upper - 1].isWhitespace {
            upper -= 1
        }
        return lower < upper ? lower..<upper : nil
    }
}

private extension Character {
    var isCJK: Bool {
        unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }
}
