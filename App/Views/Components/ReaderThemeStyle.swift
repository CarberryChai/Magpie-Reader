import MagpieCore
import SwiftUI

struct ReaderThemeStyle {
    let surface: Color
    let ink: Color
    let secondaryInk: Color
    let activeParagraphTint: Color
    let activeSentenceHighlight: Color
    let chromeSurface: Color
    let chromeBorder: Color
    let accent: Color
    let spineShadow: Color
    let paperColorSIMD: SIMD4<Float>
    let colorScheme: ColorScheme
    let grainOpacity: Double
    let isDark: Bool

    static func style(for id: ReaderThemeID) -> ReaderThemeStyle {
        switch id {
        case .paperWhite:
            ReaderThemeStyle(
                surface: Color(red: 1.0, green: 1.0, blue: 1.0),
                ink: Color(red: 0.12, green: 0.125, blue: 0.14),
                secondaryInk: Color(red: 0.42, green: 0.43, blue: 0.47),
                activeParagraphTint: Color(red: 0.96, green: 0.97, blue: 0.99),
                activeSentenceHighlight: Color(red: 0.99, green: 0.90, blue: 0.54),
                chromeSurface: Color(red: 0.97, green: 0.97, blue: 0.98).opacity(0.94),
                chromeBorder: Color.black.opacity(0.08),
                accent: Color(red: 0.18, green: 0.38, blue: 0.68),
                spineShadow: Color.black.opacity(0.08),
                paperColorSIMD: SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
                colorScheme: .light,
                grainOpacity: 0,
                isDark: false
            )
        case .warmSepia:
            ReaderThemeStyle(
                surface: Color(red: 0.965, green: 0.937, blue: 0.886),
                ink: Color(red: 0.20, green: 0.16, blue: 0.125),
                secondaryInk: Color(red: 0.46, green: 0.39, blue: 0.32),
                activeParagraphTint: Color(red: 0.925, green: 0.886, blue: 0.816),
                activeSentenceHighlight: Color(red: 0.91, green: 0.80, blue: 0.58),
                chromeSurface: Color(red: 0.945, green: 0.910, blue: 0.847).opacity(0.95),
                chromeBorder: Color(red: 0.35, green: 0.27, blue: 0.18).opacity(0.14),
                accent: Color(red: 0.56, green: 0.35, blue: 0.16),
                spineShadow: Color(red: 0.28, green: 0.20, blue: 0.12).opacity(0.11),
                paperColorSIMD: SIMD4<Float>(0.965, 0.937, 0.886, 1.0),
                colorScheme: .light,
                grainOpacity: 0.018,
                isDark: false
            )
        case .texturedPaper:
            ReaderThemeStyle(
                surface: Color(red: 0.937, green: 0.906, blue: 0.847),
                ink: Color(red: 0.176, green: 0.149, blue: 0.125),
                secondaryInk: Color(red: 0.43, green: 0.37, blue: 0.31),
                activeParagraphTint: Color(red: 0.895, green: 0.855, blue: 0.785),
                activeSentenceHighlight: Color(red: 0.87, green: 0.75, blue: 0.52),
                chromeSurface: Color(red: 0.918, green: 0.882, blue: 0.816).opacity(0.95),
                chromeBorder: Color(red: 0.30, green: 0.23, blue: 0.16).opacity(0.16),
                accent: Color(red: 0.52, green: 0.31, blue: 0.14),
                spineShadow: Color(red: 0.24, green: 0.18, blue: 0.11).opacity(0.14),
                paperColorSIMD: SIMD4<Float>(0.937, 0.906, 0.847, 1.0),
                colorScheme: .light,
                grainOpacity: 0.065,
                isDark: false
            )
        case .sageEyeCare:
            ReaderThemeStyle(
                surface: Color(red: 0.898, green: 0.925, blue: 0.894),
                ink: Color(red: 0.13, green: 0.18, blue: 0.14),
                secondaryInk: Color(red: 0.34, green: 0.43, blue: 0.36),
                activeParagraphTint: Color(red: 0.845, green: 0.886, blue: 0.842),
                activeSentenceHighlight: Color(red: 0.73, green: 0.83, blue: 0.72),
                chromeSurface: Color(red: 0.865, green: 0.902, blue: 0.862).opacity(0.95),
                chromeBorder: Color(red: 0.16, green: 0.28, blue: 0.18).opacity(0.14),
                accent: Color(red: 0.20, green: 0.45, blue: 0.28),
                spineShadow: Color(red: 0.12, green: 0.20, blue: 0.14).opacity(0.10),
                paperColorSIMD: SIMD4<Float>(0.898, 0.925, 0.894, 1.0),
                colorScheme: .light,
                grainOpacity: 0.015,
                isDark: false
            )
        case .charcoalNight:
            ReaderThemeStyle(
                surface: Color(red: 0.114, green: 0.118, blue: 0.129),
                ink: Color(red: 0.847, green: 0.839, blue: 0.816),
                secondaryInk: Color(red: 0.56, green: 0.56, blue: 0.54),
                activeParagraphTint: Color(red: 0.165, green: 0.17, blue: 0.185),
                activeSentenceHighlight: Color(red: 0.34, green: 0.28, blue: 0.16),
                chromeSurface: Color(red: 0.155, green: 0.16, blue: 0.175).opacity(0.95),
                chromeBorder: Color.white.opacity(0.10),
                accent: Color(red: 0.85, green: 0.67, blue: 0.38),
                spineShadow: Color.black.opacity(0.45),
                paperColorSIMD: SIMD4<Float>(0.114, 0.118, 0.129, 1.0),
                colorScheme: .dark,
                grainOpacity: 0.025,
                isDark: true
            )
        }
    }
}

extension ReaderFontDesign {
    var swiftUIDesign: Font.Design {
        switch self {
        case .serif: .serif
        case .sans: .default
        }
    }
}
