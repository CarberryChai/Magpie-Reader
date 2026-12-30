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
}
