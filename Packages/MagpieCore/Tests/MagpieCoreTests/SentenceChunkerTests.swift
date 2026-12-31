import Testing
@testable import MagpieCore

@Suite("SentenceChunker")
struct SentenceChunkerTests {
    @Test(arguments: [
        ("", [] as [String]),
        ("   \n\t  ", [] as [String]),
        ("阳光照进房间。窗外的喜鹊叫了两声！", ["阳光照进房间。", "窗外的喜鹊叫了两声！"]),
        ("“你好世界！”她笑着说。", ["“你好世界！”", "她笑着说。"]),
        ("Hello world! How are you? Fine.", ["Hello world!", "How are you?", "Fine."]),
        ("Dr. Smith checked the clock. It was 3.14 seconds past noon.", ["Dr. Smith checked the clock.", "It was 3.14 seconds past noon."]),
    ])
    func splitsSentencesAndPreservesExactRanges(input: String, expected: [String]) {
        let chunker = SentenceChunker()
        let spans = chunker.split(input)
        #expect(spans.map(\.text) == expected)

        let chars = Array(input)
        for span in spans {
            let sliced = String(chars[span.range])
            #expect(sliced == span.text)
        }
    }

    @Test func splitsOverlongSentencesAtSoftBoundaries() {
        let longSentence = Array(repeating: "word", count: 80).joined(separator: " ") + "."
        let chunker = SentenceChunker(maxLength: 60)
        let spans = chunker.split(longSentence)

        #expect(spans.count > 1)
        #expect(spans.allSatisfy { $0.text.count <= 60 })

        let chars = Array(longSentence)
        for span in spans {
            #expect(String(chars[span.range]) == span.text)
        }
    }

    @Test func findsSentenceContainingCharOffsetForChineseAndEnglish() {
        let chunker = SentenceChunker()

        let zh = "第一句话很短。第二句话稍微长一点！第三句话结束。"
        let first = chunker.sentence(containingCharOffset: 0, in: zh)
        #expect(first?.index == 0)
        #expect(first?.span.text == "第一句话很短。")

        let second = chunker.sentence(containingCharOffset: 10, in: zh)
        #expect(second?.index == 1)
        #expect(second?.span.text == "第二句话稍微长一点！")

        let pastEnd = chunker.sentence(containingCharOffset: 999, in: zh)
        #expect(pastEnd?.index == 2)
        #expect(pastEnd?.span.text == "第三句话结束。")

        let en = "First sentence.   Second sentence."
        let between = chunker.sentence(containingCharOffset: 16, in: en)
        #expect(between?.index == 1)
        #expect(between?.span.text == "Second sentence.")

        #expect(chunker.sentence(containingCharOffset: 0, in: "   ") == nil)
    }

    @Test func tokenizesChineseAndEnglishWordsAroundOffset() {
        let en = "The wealth of nations."
        let enRange = TextSelectionWordTokenizer.wordRange(in: en, around: 6)
        #expect(enRange != nil)
        if let enRange {
            let start = en.index(en.startIndex, offsetBy: enRange.lowerBound)
            let end = en.index(en.startIndex, offsetBy: enRange.upperBound)
            #expect(String(en[start..<end]) == "wealth")
        }

        let zh = "论劳动生产力改进的原因"
        let zhRange = TextSelectionWordTokenizer.wordRange(in: zh, around: 2)
        #expect(zhRange != nil)
        if let zhRange {
            let start = zh.index(zh.startIndex, offsetBy: zhRange.lowerBound)
            let end = zh.index(zh.startIndex, offsetBy: zhRange.upperBound)
            let token = String(zh[start..<end])
            #expect(!token.isEmpty)
            #expect(zhRange.contains(2))
        }

        let punct = "  ,  "
        let punctRange = TextSelectionWordTokenizer.wordRange(in: punct, around: 2)
        #expect(punctRange == 2..<3)
        #expect(TextSelectionWordTokenizer.wordRange(in: "   ", around: 1) == nil)
    }
}
