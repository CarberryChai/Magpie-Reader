import CoreGraphics
import Foundation

/// Shared typography and layout metrics used by both CoreText pagination (`ChapterPaginator`)
/// and TextKit / SwiftUI page rendering (`SelectableParagraphTextView`, `ReaderView`).
public struct ReaderTextLayoutMetrics: Equatable, Sendable {
    public static let defaultHorizontalInset: CGFloat = 4
    public static let defaultVerticalInset: CGFloat = 2
    public static let defaultPageHeightFillFactor: CGFloat = 0.96

    public let bodyFontSize: CGFloat
    public let headingFontSize: CGFloat
    public let fontDesign: ReaderFontDesign
    public let bodyLineSpacing: CGFloat
    public let headingLineSpacing: CGFloat
    public let paragraphSpacing: CGFloat
    public let textContainerHorizontalInset: CGFloat
    public let textContainerVerticalInset: CGFloat
    public let pageHeightFillFactor: CGFloat

    public init(
        appearance: ReaderAppearance,
        textContainerHorizontalInset: CGFloat = ReaderTextLayoutMetrics.defaultHorizontalInset,
        textContainerVerticalInset: CGFloat = ReaderTextLayoutMetrics.defaultVerticalInset,
        pageHeightFillFactor: CGFloat = ReaderTextLayoutMetrics.defaultPageHeightFillFactor
    ) {
        self.bodyFontSize = CGFloat(appearance.fontSize)
        self.headingFontSize = CGFloat(appearance.headingFontSize)
        self.fontDesign = appearance.fontDesign
        self.bodyLineSpacing = CGFloat(appearance.lineSpacing)
        self.headingLineSpacing = CGFloat(max(4, appearance.lineSpacing * 0.8))
        self.paragraphSpacing = CGFloat(appearance.paragraphSpacing)
        self.textContainerHorizontalInset = max(0, textContainerHorizontalInset)
        self.textContainerVerticalInset = max(0, textContainerVerticalInset)
        self.pageHeightFillFactor = min(max(pageHeightFillFactor, 0.5), 1.0)
    }

    public func fontSize(isHeading: Bool) -> CGFloat {
        isHeading ? headingFontSize : bodyFontSize
    }

    public func lineSpacing(isHeading: Bool) -> CGFloat {
        isHeading ? headingLineSpacing : bodyLineSpacing
    }

    /// The exact text container width after deducting left and right `textContainerInset` padding.
    public func effectiveTextWidth(forPageWidth pageWidth: CGFloat) -> CGFloat {
        max(1, pageWidth - textContainerHorizontalInset * 2)
    }

    /// Vertical spacing between consecutive rendered paragraph slices:
    /// `VStack` `paragraphSpacing` plus each slice's top/bottom `textContainerInset`.
    public var interParagraphSpacing: CGFloat {
        paragraphSpacing + textContainerVerticalInset * 2
    }

    /// Usable page height for CoreText frames after reserving outer vertical insets and safety margin.
    public func effectivePageHeight(forPageHeight pageHeight: CGFloat) -> CGFloat {
        max(80, pageHeight * pageHeightFillFactor - textContainerVerticalInset * 2)
    }
}
