import ImageIO
import SwiftUI

struct CoverImageView: View {
    let url: URL?
    let title: String
    var author: String = ""

    @State private var loadedImage: CGImage?

    private static let coverPalettes: [(Color, Color)] = [
        (Color(red: 0.24, green: 0.34, blue: 0.45), Color(red: 0.16, green: 0.23, blue: 0.32)),
        (Color(red: 0.42, green: 0.28, blue: 0.25), Color(red: 0.29, green: 0.18, blue: 0.16)),
        (Color(red: 0.24, green: 0.38, blue: 0.32), Color(red: 0.15, green: 0.26, blue: 0.21)),
        (Color(red: 0.36, green: 0.30, blue: 0.44), Color(red: 0.24, green: 0.19, blue: 0.30)),
        (Color(red: 0.48, green: 0.37, blue: 0.22), Color(red: 0.33, green: 0.24, blue: 0.13)),
        (Color(red: 0.28, green: 0.33, blue: 0.38), Color(red: 0.18, green: 0.22, blue: 0.26)),
    ]

    private let bookShape = UnevenRoundedRectangle(
        topLeadingRadius: 3,
        bottomLeadingRadius: 3,
        bottomTrailingRadius: 8,
        topTrailingRadius: 8,
        style: .continuous
    )

    var body: some View {
        Color.clear
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                if let image = loadedImage {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholderCover
                }
            }
            .overlay(alignment: .leading) {
                // Subtle left-edge spine crease for physical book depth.
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.28),
                        Color.white.opacity(0.18),
                        Color.black.opacity(0.08),
                        Color.clear,
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 8)
                .allowsHitTesting(false)
            }
            .clipped()
            .clipShape(bookShape)
            .overlay(
                bookShape
                    .strokeBorder(Color.black.opacity(0.14), lineWidth: 0.5)
            )
            .task(id: url) {
                guard let url else {
                    loadedImage = nil
                    return
                }
                let image = await Task.detached(priority: .utility) { () -> CGImage? in
                    Self.decodeCoverImage(at: url)
                }.value
                loadedImage = image
            }
    }

    private nonisolated static func decodeCoverImage(at url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0,
              image.height > 0 else {
            return nil
        }
        return image
    }

    private var palette: (Color, Color) {
        let hash = title.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Self.coverPalettes[abs(hash) % Self.coverPalettes.count]
    }

    private var placeholderCover: some View {
        let colors = palette
        return ZStack {
            LinearGradient(
                colors: [colors.0, colors.1],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 6) {
                Rectangle()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 24, height: 2)

                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 4)

                if !author.isEmpty {
                    Text(author)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
