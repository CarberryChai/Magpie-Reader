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

    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    @State private var isImporterPresented = false
    @State private var isSettingsSheetPresented = false
    @State private var importError: String?
    @State private var isDropTargeted = false

    var body: some View {
        NavigationStack {
            Group {
                if library.books.isEmpty {
                    emptyState
                } else {
                    bookList
                }
            }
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
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers)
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

    private var bookList: some View {
        List {
            ForEach(library.books) { book in
                NavigationLink(value: book.id) {
                    BookShelfRow(
                        book: book,
                        coverURL: library.coverURL(for: book),
                        isCurrentlyPlaying: playback.activeBookID == book.id && playback.state == .playing
                    )
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        deleteBook(book.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                .contextMenu {
                    Button(role: .destructive) {
                        deleteBook(book.id)
                    } label: {
                        Label("Delete Book", systemImage: "trash")
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.inset(alternatesRowBackgrounds: false))
        #else
        .listStyle(.insetGrouped)
        #endif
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

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      url.pathExtension.lowercased() == "epub" else {
                    return
                }
                Task { @MainActor in
                    do {
                        try await library.importBook(from: url)
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            }
        }
        return accepted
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

private struct BookShelfRow: View {
    let book: BookRecord
    let coverURL: URL?
    let isCurrentlyPlaying: Bool

    private var progressPercent: Int {
        Int((book.progress * 100).rounded())
    }

    var body: some View {
        HStack(spacing: 14) {
            CoverImageView(url: coverURL, title: book.title)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(book.title)
                        .font(.headline)
                        .lineLimit(2)
                    if isCurrentlyPlaying {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }

                Text(book.author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text("\(book.totalChapters) chapter\(book.totalChapters == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 6) {
                Text(book.progress > 0 ? "\(progressPercent)%" : "Not started")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(book.progress > 0 ? Color.primary : Color.secondary)

                ProgressView(value: book.progress)
                    .progressViewStyle(.linear)
                    .frame(width: 84)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}
