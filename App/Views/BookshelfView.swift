import MagpieCore
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let magpieEPUB = UTType(filenameExtension: "epub") ?? UTType(importedAs: "org.idpf.epub-container")
}

struct BookshelfView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(ModelRegistryStore.self) private var models
    @Environment(PlaybackController.self) private var playback
    @Environment(\.colorScheme) private var colorScheme

    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    @State private var isImporterPresented = false
    @State private var isSettingsSheetPresented = false
    @State private var importError: String?
    @State private var dismissedLibraryError: String?
    @State private var isDropTargeted = false
    @State private var containerWidth: CGFloat = 680

    private var visibleLibraryError: String? {
        guard let error = library.lastError, error != dismissedLibraryError else { return nil }
        return error
    }

    private var columnCount: Int {
        max(2, Int((containerWidth - 48) / 168))
    }

    private var shelfRows: [[BookRecord]] {
        let books = library.books
        guard !books.isEmpty else { return [] }
        let step = columnCount
        return stride(from: 0, to: books.count, by: step).map { start in
            Array(books[start..<min(start + step, books.count)])
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error = visibleLibraryError {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            dismissedLibraryError = error
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss error")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }

                Group {
                    if library.books.isEmpty {
                        emptyState
                    } else {
                        bookshelfScroll
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onChange(of: library.lastError) { _, newValue in
                if newValue == nil {
                    dismissedLibraryError = nil
                }
            }
            .background(shelfBackdropColor)
            .navigationTitle("Bookshelf")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isImporterPresented = true
                    } label: {
                        Label("Import EPUB", systemImage: "plus")
                    }
                    .help("Import an EPUB book")
                }

                ToolbarItem(placement: .automatic) {
                    Button {
                        showSettings()
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .help("Manage local TTS models")
                }
            }
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: [.magpieEPUB],
                allowsMultipleSelection: true
            ) { result in
                handleImportResult(result)
            }
            .dropDestination(for: URL.self) { urls, _ in
                handleDroppedURLs(urls)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            #if os(iOS)
            .sheet(isPresented: $isSettingsSheetPresented) {
                NavigationStack {
                    SettingsView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") {
                                    isSettingsSheetPresented = false
                                }
                            }
                        }
                }
            }
            #endif
            .alert(
                "Import Failed",
                isPresented: Binding(
                    get: { importError != nil },
                    set: { if !$0 { importError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    importError = nil
                }
            } message: {
                Text(importError ?? "")
            }
            .navigationDestination(for: UUID.self) { bookID in
                ReaderView(bookID: bookID)
            }
        }
    }

    private var shelfBackdropColor: Color {
        colorScheme == .dark
            ? Color(red: 0.10, green: 0.095, blue: 0.09)
            : Color(red: 0.96, green: 0.945, blue: 0.92)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Books Yet", systemImage: "books.vertical")
        } description: {
            Text("Import an EPUB file to read and listen with a local TTS model.")
        } actions: {
            Button("Import EPUB") {
                isImporterPresented = true
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var bookshelfScroll: some View {
        ScrollView {
            LazyVStack(spacing: 30) {
                ForEach(shelfRows, id: \.first!.id) { row in
                    BookshelfRowView(
                        books: row,
                        columnCount: columnCount,
                        coverURLProvider: { library.coverURL(for: $0) },
                        playingBookID: playback.state == .playing ? playback.activeBookID : nil,
                        onReadAloud: { book in
                            Task {
                                await playback.play(bookID: book.id, from: book.position)
                            }
                        },
                        onDelete: { deleteBook($0.id) }
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 40)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - containerWidth) > 4 {
                containerWidth = newWidth
            }
        }
    }

    private func showSettings() {
        #if os(macOS)
        openSettings()
        #else
        isSettingsSheetPresented = true
        #endif
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task {
                for url in urls {
                    do {
                        try await library.importBook(from: url)
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    private func handleDroppedURLs(_ urls: [URL]) -> Bool {
        let epubURLs = urls.filter {
            $0.isFileURL && $0.pathExtension.lowercased() == "epub"
        }
        guard !epubURLs.isEmpty else { return false }
        Task {
            for url in epubURLs {
                do {
                    try await library.importBook(from: url)
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
        return true
    }

    private func deleteBook(_ id: UUID) {
        Task {
            if playback.activeBookID == id {
                await playback.stop()
            }
            do {
                try library.deleteBook(id: id)
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

private struct BookshelfRowView: View {
    let books: [BookRecord]
    let columnCount: Int
    let coverURLProvider: (BookRecord) -> URL?
    let playingBookID: UUID?
    let onReadAloud: (BookRecord) -> Void
    let onDelete: (BookRecord) -> Void

    private var emptySlots: Int {
        max(0, columnCount - books.count)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 20) {
                ForEach(books) { book in
                    BookCardView(
                        book: book,
                        coverURL: coverURLProvider(book),
                        isCurrentlyPlaying: playingBookID == book.id,
                        onReadAloud: { onReadAloud(book) },
                        onDelete: { onDelete(book) }
                    )
                    .frame(maxWidth: .infinity)
                }

                ForEach(0..<emptySlots, id: \.self) { _ in
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: 1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .zIndex(1)

            ShelfPlankView()
        }
    }
}

private struct ShelfPlankView: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let topHighlight = colorScheme == .dark
            ? Color(red: 0.40, green: 0.31, blue: 0.23)
            : Color(red: 0.85, green: 0.76, blue: 0.65)
        let woodTop = colorScheme == .dark
            ? Color(red: 0.29, green: 0.22, blue: 0.16)
            : Color(red: 0.76, green: 0.65, blue: 0.52)
        let woodBottom = colorScheme == .dark
            ? Color(red: 0.19, green: 0.14, blue: 0.10)
            : Color(red: 0.60, green: 0.49, blue: 0.37)

        VStack(spacing: 0) {
            Rectangle()
                .fill(topHighlight)
                .frame(height: 2)
            LinearGradient(
                colors: [woodTop, woodBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 12)
        }
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 7, y: 5)
    }
}

private struct BookCardView: View {
    let book: BookRecord
    let coverURL: URL?
    let isCurrentlyPlaying: Bool
    let onReadAloud: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private var progressPercent: Int {
        Int((book.progress * 100).rounded())
    }

    var body: some View {
        NavigationLink(value: book.id) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    CoverImageView(url: coverURL, title: book.title, author: book.author)
                        .shadow(
                            color: .black.opacity(isHovered ? 0.28 : 0.18),
                            radius: isHovered ? 10 : 6,
                            x: 0,
                            y: isHovered ? 6 : 4
                        )

                    if isCurrentlyPlaying {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(6)
                            .background(Color.accentColor, in: Circle())
                            .padding(6)
                    }
                }
                .offset(y: isHovered ? -4 : 0)

                VStack(alignment: .leading, spacing: 3) {
                    Text(book.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(height: 36, alignment: .topLeading)

                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        ProgressView(value: book.progress)
                            .progressViewStyle(.linear)
                        Text(book.progress > 0 ? "\(progressPercent)%" : "0%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 28, alignment: .trailing)
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: 168, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .contextMenu {
            Button {
                onReadAloud()
            } label: {
                Label("Read Aloud", systemImage: "play.fill")
            }

            Divider()

            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete Book", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
    }
}
