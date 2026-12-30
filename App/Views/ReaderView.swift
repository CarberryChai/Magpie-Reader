import MagpieCore
import SwiftUI

struct ReaderView: View {
    let bookID: UUID

    @Environment(LibraryStore.self) private var library
    @Environment(ModelRegistryStore.self) private var models
    @Environment(PlaybackController.self) private var playback

    @State private var currentChapterIndex = 0
    @State private var chapter: ChapterContent?
    @State private var loadError: String?
    @State private var isTOCPresented = false
    @State private var didInitializePosition = false
    @State private var didAutoSkipEmptyOpening = false

    private var book: BookRecord? {
        library.book(for: bookID)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            readerContent
            if let book {
                ReaderPlaybackBar(
                    bookID: bookID,
                    fallbackPosition: ReadingPosition(chapterIndex: currentChapterIndex, paragraphIndex: 0),
                    activeModelName: models.activeModel.name,
                    bookProgress: book.progress
                )
            }
        }
        .navigationTitle(chapter?.title ?? book?.title ?? "Reader")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    moveChapter(by: -1)
                } label: {
                    Label("Previous Chapter", systemImage: "chevron.left")
                }
                .disabled(currentChapterIndex <= 0)

                Button {
                    isTOCPresented = true
                } label: {
                    Label("Contents", systemImage: "list.bullet")
                }
                .popover(isPresented: $isTOCPresented) {
                    tocList
                        .frame(minWidth: 260, minHeight: 280)
                }

                Button {
                    moveChapter(by: 1)
                } label: {
                    Label("Next Chapter", systemImage: "chevron.right")
                }
                .disabled((book?.totalChapters ?? 0) <= currentChapterIndex + 1)
            }
        }
        .task(id: bookID) {
            guard !didInitializePosition, let book else { return }
            didInitializePosition = true
            currentChapterIndex = min(max(book.position.chapterIndex, 0), max(book.totalChapters - 1, 0))
            library.markOpened(bookID: bookID)
        }
        .task(id: currentChapterIndex) {
            await loadCurrentChapter()
        }
        .onChange(of: playback.activePosition?.chapterIndex) { _, newChapter in
            guard playback.activeBookID == bookID,
                  let newChapter,
                  newChapter != currentChapterIndex else { return }
            currentChapterIndex = newChapter
        }
    }

    @ViewBuilder
    private var readerContent: some View {
        if let loadError {
            ContentUnavailableView(
                "Unable to Open Chapter",
                systemImage: "exclamationmark.triangle",
                description: Text(loadError)
            )
        } else if let chapter {
            if chapter.paragraphs.isEmpty {
                ContentUnavailableView {
                    Label("No Readable Text", systemImage: "doc.text")
                } description: {
                    Text("This page appears to contain only images or formatting.")
                } actions: {
                    if (book?.totalChapters ?? 0) > currentChapterIndex + 1 {
                        Button("Next Chapter") {
                            moveChapter(by: 1)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.bottom, 88)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(chapter.paragraphs) { paragraph in
                                let isActive = playback.activeBookID == bookID
                                    && playback.activePosition?.chapterIndex == paragraph.chapterIndex
                                    && playback.activePosition?.paragraphIndex == paragraph.paragraphIndex
                                ParagraphRowView(
                                    paragraph: paragraph,
                                    isActive: isActive,
                                    activeRange: isActive ? playback.activeSentenceRange : nil
                                ) {
                                    handleParagraphTap(paragraph)
                                }
                                .id(paragraph.id)
                            }
                        }
                        .frame(maxWidth: 720, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.top, 20)
                        .padding(.bottom, 120)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: playback.activePosition) { _, newPos in
                        guard playback.activeBookID == bookID,
                              let newPos,
                              newPos.chapterIndex == currentChapterIndex else { return }
                        let targetID = "\(newPos.chapterIndex):\(newPos.paragraphIndex)"
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(targetID, anchor: .center)
                        }
                    }
                }
            }
        } else {
            ProgressView("Loading chapter…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var tocList: some View {
        NavigationStack {
            List(book?.toc ?? []) { entry in
                Button {
                    currentChapterIndex = entry.chapterIndex
                    library.updatePosition(
                        ReadingPosition(chapterIndex: entry.chapterIndex, paragraphIndex: 0),
                        for: bookID
                    )
                    isTOCPresented = false
                } label: {
                    HStack {
                        Text(entry.title)
                            .foregroundStyle(entry.chapterIndex == currentChapterIndex ? Color.accentColor : Color.primary)
                        Spacer()
                        if entry.chapterIndex == currentChapterIndex {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Contents")
        }
    }

    private func loadCurrentChapter() async {
        loadError = nil
        do {
            let loaded = try await library.loadChapter(bookID: bookID, chapterIndex: currentChapterIndex)
            if loaded.paragraphs.isEmpty,
               !didAutoSkipEmptyOpening,
               let book,
               book.progress == 0,
               currentChapterIndex + 1 < book.totalChapters {
                didAutoSkipEmptyOpening = true
                for nextIndex in (currentChapterIndex + 1)..<book.totalChapters {
                    let candidate = try await library.loadChapter(bookID: bookID, chapterIndex: nextIndex)
                    if !candidate.paragraphs.isEmpty {
                        chapter = candidate
                        currentChapterIndex = nextIndex
                        library.updatePosition(
                            ReadingPosition(chapterIndex: nextIndex, paragraphIndex: 0),
                            for: bookID
                        )
                        return
                    }
                }
            }
            didAutoSkipEmptyOpening = true
            chapter = loaded
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func moveChapter(by delta: Int) {
        guard let book else { return }
        let target = currentChapterIndex + delta
        guard target >= 0 && target < book.totalChapters else { return }
        currentChapterIndex = target
        library.updatePosition(ReadingPosition(chapterIndex: target, paragraphIndex: 0), for: bookID)
    }

    private func handleParagraphTap(_ paragraph: Paragraph) {
        let position = ReadingPosition(
            chapterIndex: paragraph.chapterIndex,
            paragraphIndex: paragraph.paragraphIndex
        )
        library.updatePosition(position, for: bookID)
        Task {
            await playback.play(bookID: bookID, from: position, sentenceIndex: 0)
        }
    }
}

private struct ParagraphRowView: View {
    let paragraph: Paragraph
    let isActive: Bool
    let activeRange: Range<Int>?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(attributedText)
                .font(paragraph.isHeading ? .title2.weight(.semibold) : .body)
                .lineSpacing(paragraph.isHeading ? 4 : 6)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? Color.accentColor.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private var attributedText: AttributedString {
        var result = AttributedString(paragraph.text)
        guard isActive, let range = activeRange else { return result }

        let text = paragraph.text
        guard range.lowerBound >= 0,
              range.upperBound <= text.count,
              range.lowerBound < range.upperBound else {
            return result
        }

        let start = text.index(text.startIndex, offsetBy: range.lowerBound)
        let end = text.index(text.startIndex, offsetBy: range.upperBound)
        if let attrStart = AttributedString.Index(start, within: result),
           let attrEnd = AttributedString.Index(end, within: result) {
            result[attrStart..<attrEnd].backgroundColor = Color.accentColor.opacity(0.22)
        }
        return result
    }
}

private struct ReaderPlaybackBar: View {
    let bookID: UUID
    let fallbackPosition: ReadingPosition
    let activeModelName: String
    let bookProgress: Double

    @Environment(PlaybackController.self) private var playback

    private let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        VStack(spacing: 8) {
            if case .failed(let message) = playback.state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeModelName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text("\(Int((bookProgress * 100).rounded()))% read")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 96, alignment: .leading)

                Spacer()

                Button {
                    Task { await playback.skipPreviousSentence() }
                } label: {
                    Image(systemName: "backward.fill")
                }
                .disabled(playback.activeBookID != bookID || !playback.state.isActive)

                Button {
                    Task { await playback.togglePlayPause(bookID: bookID, fallbackPosition: fallbackPosition) }
                } label: {
                    if playback.state == .loadingModel {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: isPlayingHere ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 24, height: 24)
                    }
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Circle())

                Button {
                    Task { await playback.skipNextSentence() }
                } label: {
                    Image(systemName: "forward.fill")
                }
                .disabled(playback.activeBookID != bookID || !playback.state.isActive)

                Spacer()

                Menu {
                    ForEach(rates, id: \.self) { rate in
                        Button {
                            Task { await playback.setRate(rate) }
                        } label: {
                            HStack {
                                Text(formatRate(rate))
                                if abs(playback.playbackRate - rate) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(formatRate(playback.playbackRate))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .frame(minWidth: 44)
                }
                .menuStyle(.borderlessButton)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: 640)
    }

    private var isPlayingHere: Bool {
        playback.activeBookID == bookID && playback.state == .playing
    }

    private func formatRate(_ rate: Float) -> String {
        String(format: "%.2gx", rate)
    }
}
