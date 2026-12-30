import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

struct CoverImageView: View {
    let url: URL?
    let title: String

    @State private var loadedImage: PlatformImage?

    var body: some View {
        Group {
            if let image = loadedImage {
                imageView(for: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .frame(width: 48, height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 0.5)
        )
        .task(id: url) {
            guard let url else {
                loadedImage = nil
                return
            }
            let image = await Task.detached(priority: .utility) { () -> PlatformImage? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return PlatformImage(data: data)
            }.value
            loadedImage = image
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased())
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.accentColor)
        }
    }

    #if canImport(AppKit)
    private typealias PlatformImage = NSImage

    private func imageView(for image: NSImage) -> Image {
        Image(nsImage: image)
    }
    #else
    private typealias PlatformImage = UIImage

    private func imageView(for image: UIImage) -> Image {
        Image(uiImage: image)
    }
    #endif
}
