import Foundation
import NaturalLanguage
import Testing
@testable import MagpieCore

@Suite("TextSelectionSupport")
struct TextSelectionSupportTests {
    /// Reference implementation matching the original full-scan semantics to verify parity.
    private static func referenceWordRange(in text: String, around charOffset: Int) -> Range<Int>? {
        let count = text.count
        guard count > 0 else { return nil }
        let clampedOffset = min(max(charOffset, 0), count - 1)
        let targetIndex = text.index(text.startIndex, offsetBy: clampedOffset)

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text

        var tokenRanges: [Range<Int>] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: range.upperBound)
            if lower < upper {
                tokenRanges.append(lower..<upper)
            }
            return true
        }

        if let exact = tokenRanges.first(where: { $0.contains(clampedOffset) }) {
            return exact
        }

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

    @Test func singlePassWordTokenizerMatchesReferenceAcrossOffsetsAndScripts() {
        let samples = [
            "",
            "   ",
            "  ,  ",
            "The quick brown fox jumps over the lazy dog.",
            "第一章 长夜灯火：混排 English, café, résumé, and 👨‍👩‍👧‍👦 emoji!",
            "Alpha   ,   Beta...   Gamma?!   Delta",
            "论劳动生产力改进的原因，以及产品分配的自然顺序。",
        ]

        for sample in samples {
            let count = sample.count
            let testOffsets = [-5, 0, max(0, count - 1), count + 5] + Array(0..<count)
            for offset in testOffsets {
                let actual = TextSelectionWordTokenizer.wordRange(in: sample, around: offset)
                let expected = Self.referenceWordRange(in: sample, around: offset)
                #expect(actual == expected, "Mismatch for sample='\(sample)' at offset=\(offset): actual=\(String(describing: actual)) expected=\(String(describing: expected))")
            }
        }
    }

    @Test func singlePassWordTokenizerHandlesLongParagraph() {
        let longText = Array(repeating: "The wealth of nations and 劳动生产力.", count: 250).joined(separator: " ")
        let midOffset = longText.count / 2
        let tailOffset = longText.count - 5

        let midActual = TextSelectionWordTokenizer.wordRange(in: longText, around: midOffset)
        let midExpected = Self.referenceWordRange(in: longText, around: midOffset)
        #expect(midActual == midExpected)

        let tailActual = TextSelectionWordTokenizer.wordRange(in: longText, around: tailOffset)
        let tailExpected = Self.referenceWordRange(in: longText, around: tailOffset)
        #expect(tailActual == tailExpected)
    }
}
