import MagpieCore
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum ReaderKeyboardCommand {
    case previousPage
    case nextPage
    case togglePlayback
    case dismissSelection
}

struct LocalTextSelection: Equatable {
    let charRange: Range<Int>
    let boundingRect: CGRect
}

private enum ParagraphTextStyling {
    #if os(macOS)
    typealias PlatformColor = NSColor
    typealias PlatformFont = NSFont
    #elseif os(iOS)
    typealias PlatformColor = UIColor
    typealias PlatformFont = UIFont
    #endif

    static func attributedString(
        slice: PageParagraphSlice,
        appearance: ReaderAppearance,
        theme: ReaderThemeStyle,
        activeSentenceLocalRange: Range<Int>?,
        selectedLocalRange: Range<Int>?
    ) -> NSAttributedString {
        let metrics = ReaderTextLayoutMetrics(appearance: appearance)
        let size = metrics.fontSize(isHeading: slice.isHeading)
        let font = makeFont(size: size, isHeading: slice.isHeading, design: metrics.fontDesign)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = metrics.lineSpacing(isHeading: slice.isHeading)
        paragraphStyle.lineBreakMode = .byWordWrapping

        let fullText = slice.text
        let result = NSMutableAttributedString(
            string: fullText,
            attributes: [
                .font: font,
                .foregroundColor: PlatformColor(theme.ink),
                .paragraphStyle: paragraphStyle,
            ]
        )

        if let activeRange = activeSentenceLocalRange,
           let nsRange = nsRange(fromCharRange: activeRange, in: fullText) {
            result.addAttribute(.backgroundColor, value: PlatformColor(theme.activeSentenceHighlight), range: nsRange)
        }

        if let selectedRange = selectedLocalRange,
           let nsRange = nsRange(fromCharRange: selectedRange, in: fullText) {
            result.addAttribute(.backgroundColor, value: PlatformColor(theme.accent.opacity(0.26)), range: nsRange)
        }

        return result
    }

    static func nsRange(fromCharRange range: Range<Int>, in text: String) -> NSRange? {
        let count = text.count
        guard count > 0 else { return nil }
        let lower = max(0, min(range.lowerBound, count))
        let upper = max(lower, min(range.upperBound, count))
        guard lower < upper else { return nil }
        let start = text.index(text.startIndex, offsetBy: lower)
        let end = text.index(text.startIndex, offsetBy: upper)
        return NSRange(start..<end, in: text)
    }

    static func charRange(fromNSRange nsRange: NSRange, in text: String) -> Range<Int>? {
        guard nsRange.length > 0, let swiftRange = Range(nsRange, in: text) else { return nil }
        let lower = text.distance(from: text.startIndex, to: swiftRange.lowerBound)
        let upper = text.distance(from: text.startIndex, to: swiftRange.upperBound)
        return lower < upper ? lower..<upper : nil
    }

    static func charOffset(fromUTF16Offset utf16Offset: Int, in text: String) -> Int {
        let utf16 = text.utf16
        let clamped = max(0, min(utf16Offset, utf16.count))
        let utf16Index = utf16.index(utf16.startIndex, offsetBy: clamped)
        guard let scalarIndex = utf16Index.samePosition(in: text) else {
            return max(0, min(utf16Offset, text.count))
        }
        return text.distance(from: text.startIndex, to: scalarIndex)
    }

    static func measureHeight(
        for attributedString: NSAttributedString,
        width: CGFloat,
        horizontalInset: CGFloat,
        verticalInset: CGFloat
    ) -> CGFloat {
        let storage = NSTextStorage(attributedString: attributedString)
        let layoutManager = NSLayoutManager()
        let containerWidth = max(1, width - horizontalInset * 2)
        let textContainer = NSTextContainer(size: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return max(20, ceil(used.height) + verticalInset * 2)
    }

    @MainActor
    static func renderImage(
        for attributedString: NSAttributedString,
        width: CGFloat,
        horizontalInset: CGFloat,
        verticalInset: CGFloat,
        scale: CGFloat
    ) -> (image: CGImage, size: CGSize)? {
        let safeWidth = max(1, width)
        let safeScale = max(1, scale)
        let storage = NSTextStorage(attributedString: attributedString)
        let layoutManager = NSLayoutManager()
        let containerWidth = max(1, safeWidth - horizontalInset * 2)
        let textContainer = NSTextContainer(size: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let height = max(20, ceil(used.height) + verticalInset * 2)
        let size = CGSize(width: safeWidth, height: height)
        let glyphRange = layoutManager.glyphRange(for: textContainer)

        #if os(macOS)
        let pixelWidth = max(1, Int(ceil(safeWidth * safeScale)))
        let pixelHeight = max(1, Int(ceil(height * safeScale)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.scaleBy(x: safeScale, y: safeScale)
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)

        let previousContext = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.current = previousContext }

        let origin = NSPoint(x: horizontalInset, y: verticalInset)
        layoutManager.drawBackground(forGlyphRange: glyphRange, at: origin)
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
        guard let image = ctx.makeImage() else { return nil }
        return (image, size)
        #elseif os(iOS)
        let format = UIGraphicsImageRendererFormat()
        format.scale = safeScale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { _ in
            let origin = CGPoint(x: horizontalInset, y: verticalInset)
            layoutManager.drawBackground(forGlyphRange: glyphRange, at: origin)
            layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
        }
        guard let cgImage = rendered.cgImage else { return nil }
        return (cgImage, size)
        #endif
    }

    private static func makeFont(size: CGFloat, isHeading: Bool, design: ReaderFontDesign) -> PlatformFont {
        switch design {
        case .serif:
            let name = isHeading ? "Georgia-Bold" : "Georgia"
            if let font = PlatformFont(name: name, size: size) {
                return font
            }
            return PlatformFont.systemFont(ofSize: size, weight: isHeading ? .semibold : .regular)
        case .sans:
            return PlatformFont.systemFont(ofSize: size, weight: isHeading ? .semibold : .regular)
        }
    }
}

@MainActor
private final class RenderedSliceBox {
    let image: CGImage
    let size: CGSize

    init(image: CGImage, size: CGSize) {
        self.image = image
        self.size = size
    }
}

@MainActor
private enum StaticParagraphRenderCache {
    static let cache: NSCache<NSString, RenderedSliceBox> = {
        let cache = NSCache<NSString, RenderedSliceBox>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func rendered(
        slice: PageParagraphSlice,
        appearance: ReaderAppearance,
        theme: ReaderThemeStyle,
        activeSentenceLocalRange: Range<Int>?,
        width: CGFloat,
        scale: CGFloat
    ) -> (image: CGImage, size: CGSize)? {
        let safeWidth = max(1, width)
        let safeScale = max(1, scale)
        let quantizedWidth = (safeWidth * 2).rounded() / 2
        let rangeKey = activeSentenceLocalRange.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "none"
        let key = "\(slice.id)|\(slice.text.count)|\(slice.text.hashValue)|\(slice.isHeading)|\(appearance.fontSize)|\(appearance.headingFontSize)|\(appearance.lineSpacing)|\(appearance.fontDesign.rawValue)|\(appearance.themeID.rawValue)|\(rangeKey)|\(quantizedWidth)|\(safeScale)" as NSString

        if let cached = cache.object(forKey: key) {
            return (cached.image, cached.size)
        }

        let metrics = ReaderTextLayoutMetrics(appearance: appearance)
        let attributed = ParagraphTextStyling.attributedString(
            slice: slice,
            appearance: appearance,
            theme: theme,
            activeSentenceLocalRange: activeSentenceLocalRange,
            selectedLocalRange: nil
        )
        guard let result = ParagraphTextStyling.renderImage(
            for: attributed,
            width: safeWidth,
            horizontalInset: metrics.textContainerHorizontalInset,
            verticalInset: metrics.textContainerVerticalInset,
            scale: safeScale
        ) else {
            return nil
        }
        let byteCost = max(1, result.image.bytesPerRow * result.image.height)
        cache.setObject(RenderedSliceBox(image: result.image, size: result.size), forKey: key, cost: byteCost)
        return result
    }
}

/// Renders a paragraph slice into a cached TextKit 1 snapshot matching
/// `SelectableParagraphTextView` pixel-for-pixel during page-flip animations.
struct StaticParagraphSliceView: View {
    let slice: PageParagraphSlice
    let appearance: ReaderAppearance
    let theme: ReaderThemeStyle
    let activeSentenceLocalRange: Range<Int>?
    let width: CGFloat

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let safeScale = max(1, displayScale)
        if let rendered = StaticParagraphRenderCache.rendered(
            slice: slice,
            appearance: appearance,
            theme: theme,
            activeSentenceLocalRange: activeSentenceLocalRange,
            width: width,
            scale: safeScale
        ) {
            Image(decorative: rendered.image, scale: safeScale)
                .frame(width: rendered.size.width, height: rendered.size.height, alignment: .topLeading)
        } else {
            Color.clear
                .frame(maxWidth: .infinity, minHeight: 20, maxHeight: 20)
        }
    }
}

#if os(macOS)
struct SelectableParagraphTextView: NSViewRepresentable {
    let slice: PageParagraphSlice
    let appearance: ReaderAppearance
    let theme: ReaderThemeStyle
    let activeSentenceLocalRange: Range<Int>?
    let selectedLocalRange: Range<Int>?
    let isSelectionOwner: Bool
    let hasActiveSelection: Bool
    let preferredWidth: CGFloat
    let onSelection: (LocalTextSelection, @escaping () -> Void) -> Void
    let onClearSelection: () -> Void
    let onTapActiveSentence: () -> Void
    var onTapUnhandled: ((CGPoint) -> Void)? = nil

    final class Coordinator {
        struct ContentKey: Equatable {
            let sliceID: String
            let text: String
            let appearance: ReaderAppearance
            let themeID: ReaderThemeID
            let activeSentenceLocalRange: Range<Int>?
        }

        var lastContentKey: ContentKey?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> ReaderParagraphNSTextView {
        let textView = ReaderParagraphNSTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        let metrics = ReaderTextLayoutMetrics(appearance: appearance)
        textView.textContainerInset = NSSize(
            width: metrics.textContainerHorizontalInset,
            height: metrics.textContainerVerticalInset
        )
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        if preferredWidth > 0 {
            let targetWidth = metrics.effectiveTextWidth(forPageWidth: preferredWidth)
            textView.textContainer?.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
        }
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        return textView
    }

    func updateNSView(_ nsView: ReaderParagraphNSTextView, context: Context) {
        nsView.currentText = slice.text
        nsView.activeSentenceLocalRange = activeSentenceLocalRange
        nsView.onSelection = onSelection
        nsView.onClearSelection = onClearSelection
        nsView.onTapActiveSentence = onTapActiveSentence
        nsView.selectedTextAttributes = [
            .backgroundColor: NSColor(theme.accent.opacity(0.24)),
        ]
        if preferredWidth > 0, let textContainer = nsView.textContainer {
            let targetWidth = max(1, preferredWidth - nsView.textContainerInset.width * 2)
            if abs(textContainer.containerSize.width - targetWidth) > 0.5
                || textContainer.containerSize.height != .greatestFiniteMagnitude {
                textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
            }
        }

        let key = Coordinator.ContentKey(
            sliceID: slice.id,
            text: slice.text,
            appearance: appearance,
            themeID: appearance.themeID,
            activeSentenceLocalRange: activeSentenceLocalRange
        )

        if context.coordinator.lastContentKey != key {
            let preservedRange = isSelectionOwner ? nsView.selectedRange() : NSRange(location: 0, length: 0)
            let attributed = ParagraphTextStyling.attributedString(
                slice: slice,
                appearance: appearance,
                theme: theme,
                activeSentenceLocalRange: activeSentenceLocalRange,
                selectedLocalRange: nil
            )
            nsView.textStorage?.setAttributedString(attributed)
            context.coordinator.lastContentKey = key

            if isSelectionOwner,
               preservedRange.length > 0,
               NSMaxRange(preservedRange) <= (nsView.textStorage?.length ?? 0) {
                nsView.setSelectedRange(preservedRange)
            } else if !isSelectionOwner {
                nsView.setSelectedRange(NSRange(location: 0, length: 0))
            }
        } else if !isSelectionOwner && nsView.selectedRange().length > 0 {
            nsView.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReaderParagraphNSTextView, context: Context) -> CGSize? {
        if let proposedWidth = proposal.width, proposedWidth <= 0 {
            return CGSize(width: 0, height: 20)
        }
        let measureWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            measureWidth = proposedWidth
        } else if preferredWidth > 0 {
            measureWidth = preferredWidth
        } else if nsView.bounds.width > 40 {
            measureWidth = nsView.bounds.width
        } else {
            measureWidth = 560
        }
        let attributed: NSAttributedString
        if let storage = nsView.textStorage, storage.length > 0 {
            attributed = storage
        } else {
            attributed = ParagraphTextStyling.attributedString(
                slice: slice,
                appearance: appearance,
                theme: theme,
                activeSentenceLocalRange: activeSentenceLocalRange,
                selectedLocalRange: nil
            )
        }
        let height = ParagraphTextStyling.measureHeight(
            for: attributed,
            width: measureWidth,
            horizontalInset: nsView.textContainerInset.width,
            verticalInset: nsView.textContainerInset.height
        )
        return CGSize(width: measureWidth, height: height)
    }
}

final class ReaderParagraphNSTextView: NSTextView {
    var currentText = ""
    var activeSentenceLocalRange: Range<Int>?
    var onSelection: ((LocalTextSelection, @escaping () -> Void) -> Void)?
    var onClearSelection: (() -> Void)?
    var onTapActiveSentence: (() -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncTextContainerWidth()
    }

    override func layout() {
        super.layout()
        syncTextContainerWidth()
    }

    private func syncTextContainerWidth() {
        guard bounds.width > 0, let textContainer else { return }
        let targetWidth = max(1, bounds.width - textContainerInset.width * 2)
        if abs(textContainer.containerSize.width - targetWidth) > 0.5
            || textContainer.containerSize.height != .greatestFiniteMagnitude {
            textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
            layoutManager?.ensureLayout(for: textContainer)
        }
    }

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
        if selectedRange().length == 0 {
            onClearSelection?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let downPoint = convert(event.locationInWindow, from: nil)
        super.mouseDown(with: event)

        let nsRange = selectedRange()
        if nsRange.length > 0,
           let charRange = ParagraphTextStyling.charRange(fromNSRange: nsRange, in: currentText),
           let rect = boundingRect(for: nsRange) {
            let selectedText = (currentText as NSString).substring(with: nsRange)
            let showDictionary: () -> Void = { [weak self] in
                guard let self else { return }
                let term = NSAttributedString(string: selectedText)
                self.showDefinition(for: term, at: NSPoint(x: rect.minX, y: rect.maxY))
            }
            onSelection?(LocalTextSelection(charRange: charRange, boundingRect: rect), showDictionary)
            return
        }

        onClearSelection?()
        if let activeSentenceLocalRange, !currentText.isEmpty {
            let utf16Offset = characterIndexForInsertion(at: downPoint)
            let offset = ParagraphTextStyling.charOffset(fromUTF16Offset: utf16Offset, in: currentText)
            if activeSentenceLocalRange.contains(offset) {
                onTapActiveSentence?()
            }
        }
    }

    private func boundingRect(for nsRange: NSRange) -> CGRect? {
        guard let layoutManager, let textContainer else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: nsRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }
        let raw = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let origin = textContainerOrigin
        return raw.offsetBy(dx: origin.x, dy: origin.y)
    }
}

#elseif os(iOS)
struct SelectableParagraphTextView: UIViewRepresentable {
    let slice: PageParagraphSlice
    let appearance: ReaderAppearance
    let theme: ReaderThemeStyle
    let activeSentenceLocalRange: Range<Int>?
    let selectedLocalRange: Range<Int>?
    let isSelectionOwner: Bool
    let hasActiveSelection: Bool
    let preferredWidth: CGFloat
    let onSelection: (LocalTextSelection, @escaping () -> Void) -> Void
    let onClearSelection: () -> Void
    let onTapActiveSentence: () -> Void
    var onTapUnhandled: ((CGPoint) -> Void)? = nil

    final class Coordinator {
        struct ContentKey: Equatable {
            let sliceID: String
            let text: String
            let appearance: ReaderAppearance
            let themeID: ReaderThemeID
            let activeSentenceLocalRange: Range<Int>?
            let selectedLocalRange: Range<Int>?
        }

        var lastContentKey: ContentKey?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ReaderParagraphUITextView {
        let metrics = ReaderTextLayoutMetrics(appearance: appearance)
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: .zero)
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        textContainer.heightTracksTextView = false
        if preferredWidth > 0 {
            textContainer.size = CGSize(
                width: metrics.effectiveTextWidth(forPageWidth: preferredWidth),
                height: .greatestFiniteMagnitude
            )
        }
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)

        let textView = ReaderParagraphUITextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(
            top: metrics.textContainerVerticalInset,
            left: metrics.textContainerHorizontalInset,
            bottom: metrics.textContainerVerticalInset,
            right: metrics.textContainerHorizontalInset
        )
        textView.installGestures()
        return textView
    }

    func updateUIView(_ uiView: ReaderParagraphUITextView, context: Context) {
        let effectiveSelection = isSelectionOwner ? selectedLocalRange : nil
        uiView.currentText = slice.text
        uiView.activeSentenceLocalRange = activeSentenceLocalRange
        uiView.hasActiveSelection = hasActiveSelection
        uiView.onSelection = onSelection
        uiView.onClearSelection = onClearSelection
        uiView.onTapActiveSentence = onTapActiveSentence
        uiView.onTapUnhandled = onTapUnhandled
        if preferredWidth > 0 {
            let targetWidth = max(1, preferredWidth - uiView.textContainerInset.left - uiView.textContainerInset.right)
            if abs(uiView.textContainer.size.width - targetWidth) > 0.5
                || uiView.textContainer.size.height != .greatestFiniteMagnitude {
                uiView.textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
            }
        }

        let key = Coordinator.ContentKey(
            sliceID: slice.id,
            text: slice.text,
            appearance: appearance,
            themeID: appearance.themeID,
            activeSentenceLocalRange: activeSentenceLocalRange,
            selectedLocalRange: effectiveSelection
        )

        if context.coordinator.lastContentKey != key {
            let attributed = ParagraphTextStyling.attributedString(
                slice: slice,
                appearance: appearance,
                theme: theme,
                activeSentenceLocalRange: activeSentenceLocalRange,
                selectedLocalRange: effectiveSelection
            )
            uiView.textStorage.setAttributedString(attributed)
            context.coordinator.lastContentKey = key
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ReaderParagraphUITextView, context: Context) -> CGSize? {
        if let proposedWidth = proposal.width, proposedWidth <= 0 {
            return CGSize(width: 0, height: 20)
        }
        let measureWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            measureWidth = proposedWidth
        } else if preferredWidth > 0 {
            measureWidth = preferredWidth
        } else if uiView.bounds.width > 40 {
            measureWidth = uiView.bounds.width
        } else {
            measureWidth = 560
        }
        let attributed: NSAttributedString
        if uiView.textStorage.length > 0 {
            attributed = uiView.textStorage
        } else {
            attributed = ParagraphTextStyling.attributedString(
                slice: slice,
                appearance: appearance,
                theme: theme,
                activeSentenceLocalRange: activeSentenceLocalRange,
                selectedLocalRange: isSelectionOwner ? selectedLocalRange : nil
            )
        }
        let height = ParagraphTextStyling.measureHeight(
            for: attributed,
            width: measureWidth,
            horizontalInset: (uiView.textContainerInset.left + uiView.textContainerInset.right) / 2,
            verticalInset: (uiView.textContainerInset.top + uiView.textContainerInset.bottom) / 2
        )
        return CGSize(width: measureWidth, height: height)
    }
}

final class ReaderParagraphUITextView: UITextView {
    var currentText = ""
    var activeSentenceLocalRange: Range<Int>?
    var hasActiveSelection = false
    var onSelection: ((LocalTextSelection, @escaping () -> Void) -> Void)?
    var onClearSelection: (() -> Void)?
    var onTapActiveSentence: (() -> Void)?
    var onTapUnhandled: ((CGPoint) -> Void)?

    private var anchorWordRange: Range<Int>?
    private var lastEmittedRange: Range<Int>?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        let targetWidth = max(1, bounds.width - textContainerInset.left - textContainerInset.right)
        if abs(textContainer.size.width - targetWidth) > 0.5
            || textContainer.size.height != .greatestFiniteMagnitude {
            textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: textContainer)
        }
    }

    func installGestures() {
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        addGestureRecognizer(longPress)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.require(toFail: longPress)
        addGestureRecognizer(tap)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            guard let offset = charOffset(at: location),
                  let wordRange = TextSelectionWordTokenizer.wordRange(in: currentText, around: offset) else {
                return
            }
            anchorWordRange = wordRange
            lastEmittedRange = wordRange
            let feedback = UIImpactFeedbackGenerator(style: .light)
            feedback.impactOccurred()
            emitSelection(for: wordRange)

        case .changed:
            guard let anchor = anchorWordRange,
                  let offset = charOffset(at: location) else {
                return
            }
            let targetRange = TextSelectionWordTokenizer.wordRange(in: currentText, around: offset)
                ?? (offset..<min(currentText.count, offset + 1))
            let combined = min(anchor.lowerBound, targetRange.lowerBound)..<max(anchor.upperBound, targetRange.upperBound)
            if combined != lastEmittedRange {
                lastEmittedRange = combined
                emitSelection(for: combined)
            }

        case .ended, .cancelled, .failed:
            anchorWordRange = nil

        default:
            break
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if hasActiveSelection {
            lastEmittedRange = nil
            onClearSelection?()
            return
        }
        let location = gesture.location(in: self)
        if let activeSentenceLocalRange,
           let offset = charOffset(at: location),
           activeSentenceLocalRange.contains(offset) {
            onTapActiveSentence?()
            return
        }
        onTapUnhandled?(location)
    }

    private func emitSelection(for charRange: Range<Int>) {
        guard let nsRange = ParagraphTextStyling.nsRange(fromCharRange: charRange, in: currentText),
              let rect = boundingRect(for: nsRange) else {
            return
        }
        onSelection?(LocalTextSelection(charRange: charRange, boundingRect: rect), {})
    }

    private func charOffset(at point: CGPoint) -> Int? {
        guard !currentText.isEmpty else { return nil }
        let containerPoint = CGPoint(
            x: point.x - textContainerInset.left,
            y: point.y - textContainerInset.top
        )
        layoutManager.ensureLayout(for: textContainer)
        var fraction: CGFloat = 0
        let utf16Index = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        return ParagraphTextStyling.charOffset(fromUTF16Offset: utf16Index, in: currentText)
    }

    private func boundingRect(for nsRange: NSRange) -> CGRect? {
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: nsRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }
        let raw = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        return raw.offsetBy(dx: textContainerInset.left, dy: textContainerInset.top)
    }
}
#endif
