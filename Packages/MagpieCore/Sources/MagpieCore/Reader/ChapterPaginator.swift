import CoreGraphics
import CoreText
import Foundation

public struct PageAnchor: Equatable, Sendable {
    public let paragraphIndex: Int
    public let charOffset: Int

    public init(paragraphIndex: Int, charOffset: Int = 0) {
        self.paragraphIndex = paragraphIndex
        self.charOffset = max(0, charOffset)
    }
}

public struct PageParagraphSlice: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterIndex: Int
    public let paragraphIndex: Int
    /// Character offset range inside the original `Paragraph.text`.
    public let charRange: Range<Int>
    public let text: String
    public let isHeading: Bool
    public let isContinuation: Bool

    public init(
        chapterIndex: Int,
        paragraphIndex: Int,
        charRange: Range<Int>,
        text: String,
        isHeading: Bool,
        isContinuation: Bool
    ) {
        self.id = "\(chapterIndex):\(paragraphIndex):\(charRange.lowerBound)"
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.charRange = charRange
        self.text = text
        self.isHeading = isHeading
        self.isContinuation = isContinuation
    }
}

public struct ReaderPage: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterIndex: Int
    public let pageIndex: Int
    public let slices: [PageParagraphSlice]

    public init(chapterIndex: Int, pageIndex: Int, slices: [PageParagraphSlice]) {
        self.id = "\(chapterIndex)-p\(pageIndex)"
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        self.slices = slices
    }

    public var anchor: PageAnchor? {
        guard let first = slices.first else { return nil }
        return PageAnchor(paragraphIndex: first.paragraphIndex, charOffset: first.charRange.lowerBound)
    }
}

public struct ChapterPaginator: Sendable {
    public init() {}

    private struct ParagraphSegment {
        let paragraph: Paragraph
        let utf16Location: Int
        let utf16Length: Int
    }

    public static func paginate(
        chapter: ChapterContent,
        pageSize: CGSize,
        appearance: ReaderAppearance
    ) -> [ReaderPage] {
        let nonEmpty = chapter.paragraphs.filter { !$0.text.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }

        let safeWidth = max(120, pageSize.width)
        let safeHeight = max(80, pageSize.height * 0.90)

        let bodyFont = makeFont(size: appearance.fontSize, isHeading: false, design: appearance.fontDesign)
        let headingFont = makeFont(size: appearance.headingFontSize, isHeading: true, design: appearance.fontDesign)

        let bodyStyle = makeParagraphStyle(
            lineSpacing: appearance.lineSpacing + 1.5,
            paragraphSpacing: appearance.paragraphSpacing + 4
        )
        let headingStyle = makeParagraphStyle(
            lineSpacing: max(4, appearance.lineSpacing * 0.8),
            paragraphSpacing: appearance.paragraphSpacing + 6
        )

        let combined = NSMutableAttributedString()
        var segments: [ParagraphSegment] = []
        segments.reserveCapacity(nonEmpty.count)

        for (index, paragraph) in nonEmpty.enumerated() {
            let font = paragraph.isHeading ? headingFont : bodyFont
            let style = paragraph.isHeading ? headingStyle : bodyStyle
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
            ]

            let location = combined.length
            let nsText = paragraph.text as NSString
            combined.append(NSAttributedString(string: paragraph.text, attributes: attributes))
            segments.append(
                ParagraphSegment(
                    paragraph: paragraph,
                    utf16Location: location,
                    utf16Length: nsText.length
                )
            )
            if index + 1 < nonEmpty.count {
                combined.append(NSAttributedString(string: "\n", attributes: attributes))
            }
        }

        let framesetter = CTFramesetterCreateWithAttributedString(combined as CFAttributedString)
        let totalLength = combined.length
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: safeWidth, height: safeHeight), transform: nil)

        var pages: [ReaderPage] = []
        var cursor = 0
        var pageIndex = 0

        while cursor < totalLength {
            let remainingRange = CFRange(location: cursor, length: 0)
            let frame = CTFramesetterCreateFrame(framesetter, remainingRange, path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)

            var pageEnd: Int
            if visible.length > 0 {
                pageEnd = min(totalLength, cursor + visible.length)
            } else {
                // Guarantee forward progress on extremely small viewports.
                if let nextSegment = segments.first(where: { $0.utf16Location + $0.utf16Length > cursor }) {
                    pageEnd = min(totalLength, max(cursor + 1, nextSegment.utf16Location + nextSegment.utf16Length))
                } else {
                    pageEnd = totalLength
                }
            }

            let slices = buildSlices(
                chapterIndex: chapter.index,
                segments: segments,
                pageUTF16Range: cursor..<pageEnd
            )
            if !slices.isEmpty {
                pages.append(ReaderPage(chapterIndex: chapter.index, pageIndex: pageIndex, slices: slices))
                pageIndex += 1
            }

            if pageEnd <= cursor {
                break
            }
            cursor = pageEnd
        }

        return pages
    }

    public static func pageIndex(in pages: [ReaderPage], containing anchor: PageAnchor) -> Int {
        guard !pages.isEmpty else { return 0 }

        // Exact slice match containing paragraphIndex and charOffset.
        if let exact = pages.firstIndex(where: { page in
            page.slices.contains { slice in
                slice.paragraphIndex == anchor.paragraphIndex && slice.charRange.contains(anchor.charOffset)
            }
        }) {
            return exact
        }

        // Fallback to first page containing that paragraphIndex.
        if let byParagraph = pages.firstIndex(where: { page in
            page.slices.contains { $0.paragraphIndex == anchor.paragraphIndex }
        }) {
            return byParagraph
        }

        // Fallback to nearest preceding or first page.
        if let nextAfter = pages.firstIndex(where: { page in
            page.slices.contains { $0.paragraphIndex >= anchor.paragraphIndex }
        }) {
            return nextAfter
        }

        return max(0, pages.count - 1)
    }

    private static func buildSlices(
        chapterIndex: Int,
        segments: [ParagraphSegment],
        pageUTF16Range: Range<Int>
    ) -> [PageParagraphSlice] {
        var slices: [PageParagraphSlice] = []

        for segment in segments {
            let segRange = segment.utf16Location..<(segment.utf16Location + segment.utf16Length)
            if segRange.upperBound <= pageUTF16Range.lowerBound { continue }
            if segRange.lowerBound >= pageUTF16Range.upperBound { break }

            let overlapLower = max(segRange.lowerBound, pageUTF16Range.lowerBound)
            let overlapUpper = min(segRange.upperBound, pageUTF16Range.upperBound)
            guard overlapLower < overlapUpper else { continue }

            let localStart = overlapLower - segRange.lowerBound
            let localLength = overlapUpper - overlapLower
            let localNSRange = NSRange(location: localStart, length: localLength)
            let fullText = segment.paragraph.text

            guard let swiftRange = Range(localNSRange, in: fullText) else { continue }
            let sliceText = String(fullText[swiftRange])
            if sliceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }

            let charStart = fullText.distance(from: fullText.startIndex, to: swiftRange.lowerBound)
            let charEnd = fullText.distance(from: fullText.startIndex, to: swiftRange.upperBound)

            slices.append(
                PageParagraphSlice(
                    chapterIndex: chapterIndex,
                    paragraphIndex: segment.paragraph.paragraphIndex,
                    charRange: charStart..<charEnd,
                    text: sliceText,
                    isHeading: segment.paragraph.isHeading,
                    isContinuation: charStart > 0
                )
            )
        }

        return slices
    }

    private static func makeFont(size: Double, isHeading: Bool, design: ReaderFontDesign) -> CTFont {
        let baseFont: CTFont
        switch design {
        case .serif:
            let name = isHeading ? "Georgia-Bold" : "Georgia"
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontNameAttribute as String: name] as CFDictionary
            )
            baseFont = CTFontCreateWithFontDescriptor(descriptor, CGFloat(size), nil)
        case .sans:
            let system = CTFontCreateUIFontForLanguage(.system, CGFloat(size), nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, CGFloat(size), nil)
            if isHeading, let bold = CTFontCreateCopyWithSymbolicTraits(system, CGFloat(size), nil, .traitBold, .traitBold) {
                baseFont = bold
            } else {
                baseFont = system
            }
        }
        return baseFont
    }

    private static func makeParagraphStyle(lineSpacing: Double, paragraphSpacing: Double) -> CTParagraphStyle {
        let lineSpace = CGFloat(lineSpacing)
        let paraSpace = CGFloat(paragraphSpacing)
        return withUnsafeBytes(of: lineSpace) { linePtr in
            withUnsafeBytes(of: paraSpace) { paraPtr in
                let settings = [
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: linePtr.baseAddress!
                    ),
                    CTParagraphStyleSetting(
                        spec: .paragraphSpacing,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: paraPtr.baseAddress!
                    ),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
    }
}
