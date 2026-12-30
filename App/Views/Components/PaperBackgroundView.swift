import CoreGraphics
import SwiftUI

struct PaperBackgroundView: View {
    let theme: ReaderThemeStyle

    var body: some View {
        ZStack {
            theme.surface

            if theme.grainOpacity > 0, let grain = PaperGrainCache.image {
                Image(decorative: grain, scale: 1.0)
                    .resizable(resizingMode: .tile)
                    .interpolation(.none)
                    .opacity(theme.grainOpacity)
                    .blendMode(theme.isDark ? .softLight : .multiply)
                    .allowsHitTesting(false)
            }
        }
    }
}

private enum PaperGrainCache {
    static let image: CGImage? = generateSeamlessPaperTile(size: 128)

    /// Generates a deterministic, seamlessly tileable subtle paper-fiber texture.
    private static func generateSeamlessPaperTile(size: Int) -> CGImage? {
        let count = size * size
        var pixels = [UInt8](repeating: 255, count: count)

        // Deterministic xorshift PRNG for consistent organic paper grain.
        var state: UInt64 = 0x5EED_CAFE_BABE_1234
        func nextUnit() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state % 10_000) / 10_000.0
        }

        // Base fine grain.
        for i in 0..<count {
            let n = nextUnit()
            let tone = 210.0 + n * 45.0
            pixels[i] = UInt8(min(max(tone, 0), 255))
        }

        // Faint horizontal cellulose fibers wrapping cleanly across edges.
        for _ in 0..<90 {
            let startX = Int(nextUnit() * Double(size))
            let startY = Int(nextUnit() * Double(size))
            let length = 6 + Int(nextUnit() * 18)
            let darken = 18.0 + nextUnit() * 24.0
            for step in 0..<length {
                let x = (startX + step) % size
                let y = (startY + (step % 7 == 0 ? 1 : 0)) % size
                let idx = y * size + x
                pixels[idx] = UInt8(max(0, Double(pixels[idx]) - darken))
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else {
            return nil
        }

        return CGImage(
            width: size,
            height: size,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: size,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
