import Foundation
import NaturalLanguage

public struct TextSelectionContext: Equatable, Sendable {
    public let bookID: UUID
    public let chapterIndex: Int
    public let paragraphIndex: Int
    /// Character offsets inside the full `Paragraph.text`.
    public let paragraphCharRange: Range<Int>
    /// Character offsets inside the rendered `PageParagraphSlice.text`.
    public let sliceCharRange: Range<Int>
    public let selectedText: String
    public let surroundingSentence: String
    public let sentenceIndex: Int
    public let bookLanguage: String?

    public init(
        bookID: UUID,
        chapterIndex: Int,
        paragraphIndex: Int,
        paragraphCharRange: Range<Int>,
        sliceCharRange: Range<Int>,
        selectedText: String,
        surroundingSentence: String,
        sentenceIndex: Int,
        bookLanguage: String?
    ) {
        self.bookID = bookID
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.paragraphCharRange = paragraphCharRange
        self.sliceCharRange = sliceCharRange
        self.selectedText = selectedText
        self.surroundingSentence = surroundingSentence
        self.sentenceIndex = sentenceIndex
        self.bookLanguage = bookLanguage
    }
}

public enum TextSelectionWordTokenizer {
    public static func wordRange(in text: String, around charOffset: Int) -> Range<Int>? {
        let count = text.count
        guard count > 0 else { return nil }
        let clampedOffset = min(max(charOffset, 0), count - 1)
        let targetIndex = text.index(text.startIndex, offsetBy: clampedOffset)

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text

        var tokenRanges: [Range<Int>] = []
        var cursorIndex = text.startIndex
        var cursorOffset = 0

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let lower: Int
            if range.lowerBound >= cursorIndex {
                cursorOffset += text.distance(from: cursorIndex, to: range.lowerBound)
                cursorIndex = range.lowerBound
                lower = cursorOffset
            } else {
                lower = text.distance(from: text.startIndex, to: range.lowerBound)
            }

            if lower > clampedOffset + 2 {
                return false
            }

            let tokenLength = text.distance(from: range.lowerBound, to: range.upperBound)
            let upper = lower + tokenLength
            if range.upperBound >= cursorIndex {
                cursorIndex = range.upperBound
                cursorOffset = upper
            }
            if lower < upper {
                tokenRanges.append(lower..<upper)
            }
            return true
        }

        if let exact = tokenRanges.first(where: { $0.contains(clampedOffset) }) {
            return exact
        }

        // Fall back to the nearest word token within 2 characters.
        if let nearby = tokenRanges
            .map({ range -> (Range<Int>, Int) in
                let distance = clampedOffset < range.lowerBound
                    ? range.lowerBound - clampedOffset
                    : clampedOffset - (range.upperBound - 1)
                return (range, distance)
            })
            .filter({ $0.1 <= 2 })
            .min(by: { $0.1 < $1.1 })?.0 {
            return nearby
        }

        if !text[targetIndex].isWhitespace {
            return clampedOffset..<(clampedOffset + 1)
        }

        return nil
    }
}
