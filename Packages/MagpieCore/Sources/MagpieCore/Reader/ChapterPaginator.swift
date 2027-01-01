import CoreGraphics
import CoreText
import Foundation
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct PageAnchor: Equatable, Sendable {
    public let paragraphIndex: Int
    public let charOffset: Int
    public let imageBlockIndex: Int?

    public init(paragraphIndex: Int, charOffset: Int = 0, imageBlockIndex: Int? = nil) {
        self.paragraphIndex = paragraphIndex
        self.charOffset = max(0, charOffset)
        self.imageBlockIndex = imageBlockIndex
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

public struct PageImageSlice: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterIndex: Int
    public let blockIndex: Int
    public let archivePath: String
    public let altText: String?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let displayWidth: CGFloat
    public let displayHeight: CGFloat
    public let anchorParagraphIndex: Int

    public init(
        chapterIndex: Int,
        blockIndex: Int,
        archivePath: String,
        altText: String?,
        pixelWidth: Int,
        pixelHeight: Int,
        displayWidth: CGFloat,
        displayHeight: CGFloat,
        anchorParagraphIndex: Int
    ) {
        self.id = "\(chapterIndex):img:\(blockIndex)"
        self.chapterIndex = chapterIndex
        self.blockIndex = blockIndex
        self.archivePath = archivePath
        self.altText = altText
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.anchorParagraphIndex = anchorParagraphIndex
    }
}

public enum PageItem: Identifiable, Equatable, Sendable {
    case text(PageParagraphSlice)
    case image(PageImageSlice)

    public var id: String {
        switch self {
        case .text(let slice):
            slice.id
        case .image(let image):
            image.id
        }
    }
}

public struct ReaderPage: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterIndex: Int
    public let pageIndex: Int
    public let items: [PageItem]

    public var slices: [PageParagraphSlice] {
        items.compactMap {
            if case .text(let slice) = $0 { return slice }
            return nil
        }
    }

    public init(chapterIndex: Int, pageIndex: Int, items: [PageItem]) {
        self.id = "\(chapterIndex)-p\(pageIndex)"
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        self.items = items
    }

    public init(chapterIndex: Int, pageIndex: Int, slices: [PageParagraphSlice]) {
        self.init(chapterIndex: chapterIndex, pageIndex: pageIndex, items: slices.map { .text($0) })
    }

    public var anchor: PageAnchor? {
        switch items.first {
        case .text(let firstText):
            return PageAnchor(
                paragraphIndex: firstText.paragraphIndex,
                charOffset: firstText.charRange.lowerBound
            )
        case .image(let img):
            return PageAnchor(
                paragraphIndex: img.anchorParagraphIndex,
                charOffset: 0,
                imageBlockIndex: img.blockIndex
            )
        case nil:
            return nil
        }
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
        appearance: ReaderAppearance,
        metrics: ReaderTextLayoutMetrics? = nil
    ) -> [ReaderPage] {
        guard !chapter.blocks.isEmpty else { return [] }

        let layoutMetrics = metrics ?? ReaderTextLayoutMetrics(appearance: appearance)
        let safePageWidth = max(120, pageSize.width)
        let safeWidth = layoutMetrics.effectiveTextWidth(forPageWidth: safePageWidth)
        let safeHeight = layoutMetrics.effectivePageHeight(forPageHeight: pageSize.height)

        let bodyFont = makeFont(size: layoutMetrics.bodyFontSize, isHeading: false, design: layoutMetrics.fontDesign)
        let headingFont = makeFont(size: layoutMetrics.headingFontSize, isHeading: true, design: layoutMetrics.fontDesign)

        let bodyStyle = makeParagraphStyle(
            lineSpacing: layoutMetrics.bodyLineSpacing,
            paragraphSpacing: layoutMetrics.interParagraphSpacing
        )
        let headingStyle = makeParagraphStyle(
            lineSpacing: layoutMetrics.headingLineSpacing,
            paragraphSpacing: layoutMetrics.interParagraphSpacing
        )

        let hasImages = chapter.blocks.contains {
            if case .image = $0 { return true }
            return false
        }

        if !hasImages {
            let nonEmpty = chapter.paragraphs.filter { !$0.text.isEmpty }
            guard !nonEmpty.isEmpty else { return [] }
            return paginateTextRun(
                chapterIndex: chapter.index,
                paragraphs: nonEmpty,
                safeWidth: safeWidth,
                safeHeight: safeHeight,
                bodyFont: bodyFont,
                headingFont: headingFont,
                bodyStyle: bodyStyle,
                headingStyle: headingStyle
            )
        }

        var pages: [ReaderPage] = []
        var currentItems: [PageItem] = []
        var remainingHeight = safeHeight
        var lastParagraphIndex = 0
        var pendingParagraphs: [Paragraph] = []

        func flushPage() {
            guard !currentItems.isEmpty else { return }
            pages.append(ReaderPage(chapterIndex: chapter.index, pageIndex: pages.count, items: currentItems))
            currentItems.removeAll(keepingCapacity: true)
            remainingHeight = safeHeight
        }

        func flushPendingText() {
            guard !pendingParagraphs.isEmpty else { return }
            let (combined, segments) = buildAttributedRun(
                paragraphs: pendingParagraphs,
                bodyFont: bodyFont,
                headingFont: headingFont,
                bodyStyle: bodyStyle,
                headingStyle: headingStyle
            )
            pendingParagraphs.removeAll(keepingCapacity: true)
            guard combined.length > 0 else { return }

            let framesetter = CTFramesetterCreateWithAttributedString(combined as CFAttributedString)
            let totalLength = combined.length
            var cursor = 0

            while cursor < totalLength {
                let targetHeight = max(24, remainingHeight)
                let path = CGPath(rect: CGRect(x: 0, y: 0, width: safeWidth, height: targetHeight), transform: nil)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: cursor, length: 0), path, nil)
                let visible = CTFrameGetVisibleStringRange(frame)

                if visible.length == 0 && !currentItems.isEmpty {
                    flushPage()
                    continue
                }

                let pageEnd: Int
                if visible.length > 0 {
                    pageEnd = min(totalLength, cursor + visible.length)
                } else if let nextSegment = segments.first(where: { $0.utf16Location + $0.utf16Length > cursor }) {
                    pageEnd = min(totalLength, max(cursor + 1, nextSegment.utf16Location + nextSegment.utf16Length))
                } else {
                    pageEnd = totalLength
                }

                let slices = buildSlices(
                    chapterIndex: chapter.index,
                    segments: segments,
                    pageUTF16Range: cursor..<pageEnd
                )
                if !slices.isEmpty {
                    for slice in slices {
                        currentItems.append(.text(slice))
                        lastParagraphIndex = slice.paragraphIndex
                    }
                }

                if pageEnd < totalLength {
                    flushPage()
                } else {
                    let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                        framesetter,
                        CFRange(location: cursor, length: pageEnd - cursor),
                        nil,
                        CGSize(width: safeWidth, height: targetHeight),
                        nil
                    )
                    remainingHeight -= suggested.height + layoutMetrics.interParagraphSpacing
                    if remainingHeight < 36 {
                        flushPage()
                    }
                }

                if pageEnd <= cursor {
                    break
                }
                cursor = pageEnd
            }
        }

        let isImageOnlyChapter = chapter.paragraphs.allSatisfy { $0.text.isEmpty }
        let maxImageHeight = isImageOnlyChapter ? safeHeight * 0.92 : safeHeight * 0.68

        for block in chapter.blocks {
            switch block {
            case .paragraph(let paragraph):
                if !paragraph.text.isEmpty {
                    pendingParagraphs.append(paragraph)
                }
            case .image(let image):
                flushPendingText()

                let maxWidth = min(safePageWidth, max(CGFloat(image.pixelWidth), 48))
                let ratio = max(0.05, CGFloat(image.aspectRatio))
                var displayWidth = maxWidth
                var displayHeight = displayWidth / ratio
                if displayHeight > maxImageHeight {
                    displayHeight = maxImageHeight
                    displayWidth = displayHeight * ratio
                }
                let neededHeight = displayHeight + layoutMetrics.paragraphSpacing

                if !currentItems.isEmpty && neededHeight > remainingHeight {
                    flushPage()
                }

                currentItems.append(
                    .image(
                        PageImageSlice(
                            chapterIndex: chapter.index,
                            blockIndex: image.blockIndex,
                            archivePath: image.archivePath,
                            altText: image.altText,
                            pixelWidth: image.pixelWidth,
                            pixelHeight: image.pixelHeight,
                            displayWidth: displayWidth,
                            displayHeight: displayHeight,
                            anchorParagraphIndex: lastParagraphIndex
                        )
                    )
                )
                remainingHeight -= neededHeight
                if remainingHeight < 48 {
                    flushPage()
                }
            }
        }

        flushPendingText()
        flushPage()
        return pages
    }

    private static func buildAttributedRun(
        paragraphs: [Paragraph],
        bodyFont: CTFont,
        headingFont: CTFont,
        bodyStyle: CTParagraphStyle,
        headingStyle: CTParagraphStyle
    ) -> (NSMutableAttributedString, [ParagraphSegment]) {
        let combined = NSMutableAttributedString()
        var segments: [ParagraphSegment] = []
        segments.reserveCapacity(paragraphs.count)

        for (index, paragraph) in paragraphs.enumerated() {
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
            if index + 1 < paragraphs.count {
                combined.append(NSAttributedString(string: "\n", attributes: attributes))
            }
        }

        return (combined, segments)
    }

    private static func paginateTextRun(
        chapterIndex: Int,
        paragraphs: [Paragraph],
        safeWidth: CGFloat,
        safeHeight: CGFloat,
        bodyFont: CTFont,
        headingFont: CTFont,
        bodyStyle: CTParagraphStyle,
        headingStyle: CTParagraphStyle
    ) -> [ReaderPage] {
        let (combined, segments) = buildAttributedRun(
            paragraphs: paragraphs,
            bodyFont: bodyFont,
            headingFont: headingFont,
            bodyStyle: bodyStyle,
            headingStyle: headingStyle
        )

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
                chapterIndex: chapterIndex,
                segments: segments,
                pageUTF16Range: cursor..<pageEnd
            )
            if !slices.isEmpty {
                pages.append(ReaderPage(chapterIndex: chapterIndex, pageIndex: pageIndex, slices: slices))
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

        // Exact image match when the anchor identifies a specific image block.
        if let imageBlockIndex = anchor.imageBlockIndex {
            if let exactImage = pages.firstIndex(where: { page in
                page.items.contains { item in
                    if case .image(let img) = item {
                        return img.blockIndex == imageBlockIndex
                    }
                    return false
                }
            }) {
                return exactImage
            }
            if let nextImage = pages.firstIndex(where: { page in
                page.items.contains { item in
                    if case .image(let img) = item {
                        return img.blockIndex >= imageBlockIndex
                    }
                    return false
                }
            }) {
                return nextImage
            }
        }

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

        // Fallback to first page containing an image anchored at paragraphIndex.
        if let byImageAnchor = pages.firstIndex(where: { page in
            page.items.contains { item in
                if case .image(let img) = item {
                    return img.anchorParagraphIndex == anchor.paragraphIndex
                }
                return false
            }
        }) {
            return byImageAnchor
        }

        // Fallback to nearest page at or after paragraphIndex (text or image).
        if let nextAfter = pages.firstIndex(where: { page in
            page.items.contains { item in
                switch item {
                case .text(let slice):
                    slice.paragraphIndex >= anchor.paragraphIndex
                case .image(let img):
                    img.anchorParagraphIndex >= anchor.paragraphIndex
                }
            }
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

    private static func makeFont(size: CGFloat, isHeading: Bool, design: ReaderFontDesign) -> CTFont {
        #if canImport(AppKit)
        switch design {
        case .serif:
            let name = isHeading ? "Georgia-Bold" : "Georgia"
            if let font = NSFont(name: name, size: size) {
                return font as CTFont
            }
            return NSFont.systemFont(ofSize: size, weight: isHeading ? .semibold : .regular) as CTFont
        case .sans:
            return NSFont.systemFont(ofSize: size, weight: isHeading ? .semibold : .regular) as CTFont
        }
        #elseif canImport(UIKit)
        switch design {
        case .serif:
            let name = isHeading ? "Georgia-Bold" : "Georgia"
            if let font = UIFont(name: name, size: size) {
                return font as CTFont
            }
            return UIFont.systemFont(ofSize: size, weight: isHeading ? .semibold : .regular) as CTFont
        case .sans:
            return UIFont.systemFont(ofSize: size, weight: isHeading ? .semibold : .regular) as CTFont
        }
        #else
        switch design {
        case .serif:
            let name = isHeading ? "Georgia-Bold" : "Georgia"
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontNameAttribute as String: name] as CFDictionary
            )
            return CTFontCreateWithFontDescriptor(descriptor, size, nil)
        case .sans:
            let system = CTFontCreateUIFontForLanguage(.system, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            if isHeading, let bold = CTFontCreateCopyWithSymbolicTraits(system, size, nil, .traitBold, .traitBold) {
                return bold
            }
            return system
        }
        #endif
    }

    private static func makeParagraphStyle(lineSpacing: CGFloat, paragraphSpacing: CGFloat) -> CTParagraphStyle {
        let lineSpace = lineSpacing
        let paraSpace = paragraphSpacing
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
