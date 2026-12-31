import MagpieCore
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private enum PageTurnDirection {
    case forward
    case backward
}

private struct ActivePageSelection: Equatable {
    let sliceID: String
    let context: TextSelectionContext
    let anchorRect: CGRect
}

private struct FlipTransitionState: Equatable {
    let basePage: ReaderPage
    let turningPage: ReaderPage
    let direction: PageTurnDirection
    let targetChapterIndex: Int
    let targetPageIndex: Int
}

struct ReaderView: View {
    let bookID: UUID

    @Environment(LibraryStore.self) private var library
    @Environment(ModelRegistryStore.self) private var models
    @Environment(PlaybackController.self) private var playback
    @Environment(ReaderAppearanceStore.self) private var appearanceStore

    @State private var currentChapterIndex = 0
    @State private var chapter: ChapterContent?
    @State private var pages: [ReaderPage] = []
    @State private var currentPageIndex = 0
    @State private var textAreaSize: CGSize = CGSize(width: 560, height: 520)

    @State private var flipState: FlipTransitionState?
    @State private var flipProgress: Double = 0
    @State private var isAnimatingFlip = false

    @State private var loadError: String?
    @State private var isTOCPresented = false
    @State private var isAppearancePresented = false
    @State private var isChromeVisible = true
    @State private var viewportHeight: CGFloat = 600
    @State private var didInitializePosition = false

    @State private var activeSelection: ActivePageSelection?
    @State private var macDictionaryAction: (() -> Void)?
    #if os(iOS)
    @State private var iosDictionaryTerm: IdentifiableLookupTerm?
    #endif
    @State private var activeResultPanel: TextSelectionResultPanel?

    private let selectionChunker = SentenceChunker()
    private let selectionActions = TextSelectionActionRegistry.defaultActions()

    @FocusState private var isReaderFocused: Bool

    private var book: BookRecord? {
        library.book(for: bookID)
    }

    private var appearance: ReaderAppearance {
        appearanceStore.appearance
    }

    private var theme: ReaderThemeStyle {
        ReaderThemeStyle.style(for: appearance.themeID)
    }

    private var currentPage: ReaderPage? {
        guard !pages.isEmpty else { return nil }
        return pages[min(max(currentPageIndex, 0), pages.count - 1)]
    }

    private var detectedBookLanguage: String {
        let sample: String? = chapter?.paragraphs
            .prefix(4)
            .map(\.text)
            .joined(separator: " ")
            .prefix(300)
            .description ?? book?.title
        return TTSLanguageDetector.detect(text: sample, hint: book?.language)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            PaperBackgroundView(theme: theme)
                .ignoresSafeArea()

            readerStage

            if let book, isChromeVisible {
                ReaderPlaybackBar(
                    bookID: bookID,
                    fallbackPosition: currentReadingPosition,
                    activeModelName: models.resolvedActiveModel().0.localizedName,
                    runtime: models.resolvedActiveModel().0.runtime,
                    bookLanguage: detectedBookLanguage,
                    bookProgress: book.progress,
                    theme: theme
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isChromeVisible)
        .preferredColorScheme(theme.colorScheme)
        .navigationTitle(isChromeVisible ? (chapter?.title ?? book?.title ?? String(localized: "Reader")) : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isChromeVisible ? .visible : .hidden, for: .navigationBar)
        #else
        .toolbar(isChromeVisible ? .visible : .hidden, for: .windowToolbar)
        .background(
            CommandTapMonitor {
                toggleChrome()
            }
        )
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    moveChapter(by: -1, startAtEnd: false)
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
                    isAppearancePresented.toggle()
                } label: {
                    Label("Appearance", systemImage: "textformat.size")
                }
                #if os(macOS)
                .popover(isPresented: $isAppearancePresented, arrowEdge: .bottom) {
                    ReaderAppearancePopover()
                        .environment(appearanceStore)
                }
                #endif

                Button {
                    moveChapter(by: 1, startAtEnd: false)
                } label: {
                    Label("Next Chapter", systemImage: "chevron.right")
                }
                .disabled((book?.totalChapters ?? 0) <= currentChapterIndex + 1)
            }
        }
        #if os(iOS)
        .sheet(item: $iosDictionaryTerm) { lookup in
            DictionaryLookupSheet(term: lookup.term)
                .ignoresSafeArea()
        }
        .sheet(isPresented: $isAppearancePresented) {
            NavigationStack {
                ScrollView {
                    ReaderAppearancePopover()
                        .environment(appearanceStore)
                }
                .navigationTitle("Reading Appearance")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            isAppearancePresented = false
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        #endif
        #if os(macOS)
        .focusable()
        .focused($isReaderFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            turnPageBackward()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            turnPageForward()
            return .handled
        }
        .onKeyPress(.space) {
            Task {
                await playback.togglePlayPause(bookID: bookID, fallbackPosition: currentReadingPosition)
            }
            return .handled
        }
        .onChange(of: isAppearancePresented) { _, presented in
            if !presented { isReaderFocused = true }
        }
        .onChange(of: isTOCPresented) { _, presented in
            if !presented { isReaderFocused = true }
        }
        #endif
        .task(id: bookID) {
            if !didInitializePosition, let book {
                didInitializePosition = true
                currentChapterIndex = min(max(book.position.chapterIndex, 0), max(book.totalChapters - 1, 0))
                library.markOpened(bookID: bookID)
            }
            #if os(macOS)
            isReaderFocused = true
            #endif
            await loadCurrentChapter(initialAnchor: book.map { PageAnchor(paragraphIndex: $0.position.paragraphIndex, charOffset: $0.position.charOffset) })
        }
        .onChange(of: appearance) { _, _ in
            clearSelection()
            repaginate(preserving: currentPage?.anchor)
        }
        .onChange(of: playback.activePosition) { _, newPos in
            guard playback.activeBookID == bookID, let newPos else { return }
            followPlayback(to: newPos, sentenceRange: playback.activeSentenceRange)
        }
        .onChange(of: playback.activeSentenceRange) { _, newRange in
            guard playback.activeBookID == bookID,
                  let pos = playback.activePosition else { return }
            followPlayback(to: pos, sentenceRange: newRange)
        }
    }

    private var currentReadingPosition: ReadingPosition {
        if let anchor = currentPage?.anchor {
            return ReadingPosition(
                chapterIndex: currentChapterIndex,
                paragraphIndex: anchor.paragraphIndex,
                charOffset: anchor.charOffset
            )
        }
        return ReadingPosition(chapterIndex: currentChapterIndex, paragraphIndex: 0)
    }

    @ViewBuilder
    private var readerStage: some View {
        if let loadError {
            ContentUnavailableView(
                "Unable to Open Chapter",
                systemImage: "exclamationmark.triangle",
                description: Text(loadError)
            )
        } else if let chapter {
            if chapter.blocks.isEmpty {
                ContentUnavailableView {
                    Label("No Readable Text", systemImage: "doc.text")
                } description: {
                    Text("This page appears to contain only images or formatting.")
                } actions: {
                    HStack(spacing: 12) {
                        if currentChapterIndex > 0 {
                            Button("Previous Chapter") {
                                moveChapter(by: -1, startAtEnd: true)
                            }
                            .buttonStyle(.bordered)
                        }
                        if currentChapterIndex + 1 < (book?.totalChapters ?? 0) {
                            Button("Next Chapter") {
                                moveChapter(by: 1, startAtEnd: false)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .foregroundStyle(theme.ink, theme.secondaryInk)
                .padding(.bottom, 88)
            } else {
                ZStack {
                    // Measure the exact inner reading area for CoreText pagination.
                    pageContentContainer
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        #if os(iOS)
                        .gesture(readerSwipeGesture)
                        #endif
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { newHeight in
                            viewportHeight = newHeight
                        }

                    #if os(iOS)
                    // Left/right screen-edge tap zones for iOS page turning.
                    if activeSelection == nil {
                        edgeNavigationOverlay
                    }
                    #endif
                }
            }
        } else {
            ProgressView("Loading chapter…")
                .tint(theme.accent)
                .foregroundStyle(theme.secondaryInk)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var pageContentContainer: some View {
        let horizontalPadding: CGFloat = 28
        let topPadding: CGFloat = 18
        let bottomPadding: CGFloat = isChromeVisible ? 104 : 18

        return VStack(spacing: 0) {
            ZStack {
                if let flip = flipState {
                    // Stationary underlying destination/source page.
                    renderPageSurface(flip.basePage, interactive: false)

                    // Rotating book page anchored on the left spine edge.
                    let angle: Double = flip.direction == .forward
                        ? -90.0 * flipProgress
                        : -90.0 * (1.0 - flipProgress)
                    let foldOpacity: Double = flip.direction == .forward
                        ? 0.24 * flipProgress
                        : 0.24 * (1.0 - flipProgress)

                    renderPageSurface(flip.turningPage, interactive: false)
                        .overlay(
                            LinearGradient(
                                colors: [Color.clear, Color.black.opacity(foldOpacity)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .allowsHitTesting(false)
                        )
                        .shadow(
                            color: theme.spineShadow.opacity(0.6 + 0.4 * (1.0 - abs(flipProgress - 0.5) * 2)),
                            radius: 16,
                            x: 10,
                            y: 0
                        )
                        .rotation3DEffect(
                            .degrees(angle),
                            axis: (x: 0, y: 1, z: 0),
                            anchor: .leading,
                            perspective: 0.42
                        )
                        .opacity(flip.direction == .forward ? max(0, 1.0 - max(0, flipProgress - 0.85) * 6.5) : 1.0)
                } else if let page = currentPage {
                    renderPageSurface(page, interactive: true)
                }

                if let selection = activeSelection, flipState == nil {
                    let barWidth: CGFloat = 264
                    let halfWidth = barWidth / 2
                    let maxX = max(halfWidth + 8, textAreaSize.width - halfWidth - 8)
                    let posX = min(max(selection.anchorRect.midX, halfWidth + 8), maxX)
                    let showAbove = selection.anchorRect.minY >= 56
                    let posY = showAbove
                        ? selection.anchorRect.minY - 26
                        : selection.anchorRect.maxY + 26

                    TextSelectionPopoverBar(
                        context: selection.context,
                        actions: selectionActions,
                        host: selectionActionHost,
                        theme: theme
                    )
                    .position(x: posX, y: posY)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .coordinateSpace(name: "readerPageSurface")
            .frame(maxWidth: CGFloat(appearance.maxContentWidth), maxHeight: .infinity)
            .padding(.horizontal, horizontalPadding)
            .padding(.top, topPadding)
            .padding(.bottom, 8)
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                let inner = CGSize(
                    width: max(120, newSize.width - horizontalPadding * 2),
                    height: max(120, newSize.height - topPadding - 8)
                )
                if abs(inner.width - textAreaSize.width) > 4 || abs(inner.height - textAreaSize.height) > 4 {
                    textAreaSize = inner
                    repaginate(preserving: currentPage?.anchor)
                }
            }

            // Minimal running footer with page count above floating playback bar.
            HStack {
                Text(chapter?.title ?? "")
                    .lineLimit(1)
                Spacer()
                if !pages.isEmpty {
                    Text("Page \(min(currentPageIndex + 1, pages.count)) of \(pages.count)")
                        .monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(theme.secondaryInk)
            .frame(maxWidth: CGFloat(appearance.maxContentWidth))
            .padding(.horizontal, horizontalPadding)
            .padding(.bottom, bottomPadding)
        }
    }

    private func renderPageSurface(_ page: ReaderPage, interactive: Bool) -> some View {
        let isImageOnlyPage = !page.items.isEmpty && page.items.allSatisfy {
            if case .image = $0 { return true }
            return false
        }

        return ZStack(alignment: .leading) {
            PaperBackgroundView(theme: theme)
                .contentShape(Rectangle())
                .onTapGesture {
                    if interactive && activeSelection != nil {
                        clearSelection()
                    }
                }

            VStack(alignment: .leading, spacing: CGFloat(appearance.paragraphSpacing)) {
                if isImageOnlyPage {
                    Spacer(minLength: 0)
                }

                ForEach(page.items) { item in
                    switch item {
                    case .text(let slice):
                        let isActiveParagraph = playback.activeBookID == bookID
                            && playback.activePosition?.chapterIndex == slice.chapterIndex
                            && playback.activePosition?.paragraphIndex == slice.paragraphIndex
                        let activeRange = isActiveParagraph ? playback.activeSentenceRange : nil

                        if interactive {
                            InteractiveSliceRowView(
                                slice: slice,
                                appearance: appearance,
                                theme: theme,
                                isActive: isActiveParagraph,
                                activeSentenceRange: activeRange,
                                selectedLocalRange: activeSelection?.sliceID == slice.id
                                    ? activeSelection?.context.sliceCharRange
                                    : nil,
                                isSelectionOwner: activeSelection?.sliceID == slice.id,
                                onSelection: { localSelection, frameInSurface, dictAction in
                                    handleTextSelection(
                                        slice: slice,
                                        localSelection: localSelection,
                                        frameInSurface: frameInSurface,
                                        dictionaryAction: dictAction
                                    )
                                },
                                onClearSelection: {
                                    if activeSelection != nil {
                                        clearSelection()
                                    }
                                },
                                onTapActiveSentence: {
                                    handleActiveSentenceTap(slice)
                                },
                                onKeyboardCommand: { command in
                                    handleKeyboardCommand(command)
                                }
                            )
                        } else {
                            SliceRowView(
                                slice: slice,
                                appearance: appearance,
                                theme: theme,
                                isActive: isActiveParagraph,
                                activeSentenceRange: activeRange
                            )
                        }
                    case .image(let imageSlice):
                        ChapterImageSliceView(
                            bookID: bookID,
                            slice: imageSlice
                        )
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isImageOnlyPage ? .center : .topLeading)
        }
        .clipped()
    }

    #if os(iOS)
    private var edgeNavigationOverlay: some View {
        GeometryReader { proxy in
            let edgeWidth = max(56, proxy.size.width * 0.24)
            HStack {
                Color.clear
                    .frame(width: edgeWidth)
                    .contentShape(Rectangle())
                    .onTapGesture { turnPageBackward() }

                Spacer()

                Color.clear
                    .frame(width: edgeWidth)
                    .contentShape(Rectangle())
                    .onTapGesture { turnPageForward() }
            }
            .padding(.bottom, isChromeVisible ? 108 : 36)
        }
    }
    #endif

    private var readerSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onEnded { value in
                let horizontal = value.translation.width
                let vertical = value.translation.height

                #if os(iOS)
                // Swipe up from the bottom edge toggles immersive chrome visibility.
                if value.startLocation.y >= max(0, viewportHeight - 130),
                   vertical < -32,
                   abs(vertical) > abs(horizontal) * 1.4 {
                    toggleChrome()
                    return
                }
                #endif

                guard abs(horizontal) > max(42, abs(vertical) * 1.4) else { return }
                if horizontal < 0 {
                    turnPageForward()
                } else {
                    turnPageBackward()
                }
            }
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isChromeVisible.toggle()
        }
    }

    private var canTurnBackward: Bool {
        currentPageIndex > 0 || currentChapterIndex > 0
    }

    private var canTurnForward: Bool {
        currentPageIndex + 1 < pages.count || currentChapterIndex + 1 < (book?.totalChapters ?? 0)
    }

    // MARK: - Page turning & animation

    private func turnPageForward() {
        guard !isAnimatingFlip else { return }
        guard let fromPage = currentPage else {
            moveChapter(by: 1, startAtEnd: false)
            return
        }
        if currentPageIndex + 1 < pages.count {
            let nextIndex = currentPageIndex + 1
            let toPage = pages[nextIndex]
            animateFlip(
                FlipTransitionState(
                    basePage: toPage,
                    turningPage: fromPage,
                    direction: .forward,
                    targetChapterIndex: currentChapterIndex,
                    targetPageIndex: nextIndex
                ),
                targetChapter: chapter,
                targetPages: pages
            )
        } else if currentChapterIndex + 1 < (book?.totalChapters ?? 0) {
            Task {
                await turnAcrossChapter(from: currentChapterIndex, direction: .forward, fromPage: fromPage)
            }
        }
    }

    private func turnPageBackward() {
        guard !isAnimatingFlip else { return }
        guard let fromPage = currentPage else {
            moveChapter(by: -1, startAtEnd: true)
            return
        }
        if currentPageIndex > 0 {
            let prevIndex = currentPageIndex - 1
            let toPage = pages[prevIndex]
            animateFlip(
                FlipTransitionState(
                    basePage: fromPage,
                    turningPage: toPage,
                    direction: .backward,
                    targetChapterIndex: currentChapterIndex,
                    targetPageIndex: prevIndex
                ),
                targetChapter: chapter,
                targetPages: pages
            )
        } else if currentChapterIndex > 0 {
            Task {
                await turnAcrossChapter(from: currentChapterIndex, direction: .backward, fromPage: fromPage)
            }
        }
    }

    private func turnAcrossChapter(
        from startChapterIndex: Int,
        direction: PageTurnDirection,
        fromPage: ReaderPage
    ) async {
        guard let book else { return }
        let step = direction == .forward ? 1 : -1
        var cursor = startChapterIndex + step

        while cursor >= 0 && cursor < book.totalChapters {
            let targetChapterIndex = cursor
            cursor += step
            guard let nextChapter = try? await library.loadChapter(bookID: bookID, chapterIndex: targetChapterIndex),
                  !nextChapter.blocks.isEmpty else {
                continue
            }
            let nextPages = ChapterPaginator.paginate(
                chapter: nextChapter,
                pageSize: textAreaSize,
                appearance: appearance
            )
            guard !nextPages.isEmpty else {
                continue
            }

            prewarmImages(for: nextChapter)
            let targetPageIndex = direction == .forward ? 0 : nextPages.count - 1
            let toPage = nextPages[targetPageIndex]
            let transition = direction == .forward
                ? FlipTransitionState(
                    basePage: toPage,
                    turningPage: fromPage,
                    direction: .forward,
                    targetChapterIndex: targetChapterIndex,
                    targetPageIndex: targetPageIndex
                )
                : FlipTransitionState(
                    basePage: fromPage,
                    turningPage: toPage,
                    direction: .backward,
                    targetChapterIndex: targetChapterIndex,
                    targetPageIndex: targetPageIndex
                )

            animateFlip(transition, targetChapter: nextChapter, targetPages: nextPages)
            return
        }
    }

    private func animateFlip(
        _ transition: FlipTransitionState,
        targetChapter: ChapterContent?,
        targetPages: [ReaderPage]
    ) {
        clearSelection()
        isAnimatingFlip = true
        flipProgress = 0
        flipState = transition

        withAnimation(.easeInOut(duration: 0.34)) {
            flipProgress = 1.0
        } completion: {
            if let targetChapter {
                chapter = targetChapter
            }
            pages = targetPages
            currentChapterIndex = transition.targetChapterIndex
            currentPageIndex = transition.targetPageIndex
            flipState = nil
            flipProgress = 0
            isAnimatingFlip = false

            if let anchor = currentPage?.anchor {
                library.updatePosition(
                    ReadingPosition(
                        chapterIndex: currentChapterIndex,
                        paragraphIndex: anchor.paragraphIndex,
                        charOffset: anchor.charOffset
                    ),
                    for: bookID
                )
            }
        }
    }

    // MARK: - Loading & Reflow

    private func loadCurrentChapter(
        initialAnchor: PageAnchor? = nil,
        startAtEnd: Bool = false,
        searchDirection: Int = 1
    ) async {
        clearSelection()
        loadError = nil
        do {
            let loaded = try await library.loadChapter(bookID: bookID, chapterIndex: currentChapterIndex)
            if loaded.blocks.isEmpty, let book {
                let forward = currentChapterIndex + 1 < book.totalChapters
                    ? Array((currentChapterIndex + 1)..<book.totalChapters)
                    : []
                let backward = currentChapterIndex > 0
                    ? Array((0..<currentChapterIndex).reversed())
                    : []
                let candidates = searchDirection >= 0 ? (forward + backward) : (backward + forward)

                for candidateIndex in candidates {
                    let candidate = try await library.loadChapter(bookID: bookID, chapterIndex: candidateIndex)
                    if !candidate.blocks.isEmpty {
                        chapter = candidate
                        currentChapterIndex = candidateIndex
                        prewarmImages(for: candidate)
                        let newPages = ChapterPaginator.paginate(
                            chapter: candidate,
                            pageSize: textAreaSize,
                            appearance: appearance
                        )
                        pages = newPages
                        currentPageIndex = startAtEnd ? max(0, newPages.count - 1) : 0
                        if let anchor = newPages.indices.contains(currentPageIndex) ? newPages[currentPageIndex].anchor : nil {
                            library.updatePosition(
                                ReadingPosition(
                                    chapterIndex: candidateIndex,
                                    paragraphIndex: anchor.paragraphIndex,
                                    charOffset: anchor.charOffset
                                ),
                                for: bookID
                            )
                        } else {
                            library.updatePosition(
                                ReadingPosition(chapterIndex: candidateIndex, paragraphIndex: 0),
                                for: bookID
                            )
                        }
                        return
                    }
                }
            }

            chapter = loaded
            prewarmImages(for: loaded)
            let newPages = ChapterPaginator.paginate(
                chapter: loaded,
                pageSize: textAreaSize,
                appearance: appearance
            )
            pages = newPages
            if startAtEnd {
                currentPageIndex = max(0, newPages.count - 1)
            } else if let initialAnchor {
                currentPageIndex = ChapterPaginator.pageIndex(in: newPages, containing: initialAnchor)
            } else {
                currentPageIndex = 0
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func prewarmImages(for chapter: ChapterContent) {
        let paths = chapter.blocks.compactMap { block -> String? in
            if case .image(let img) = block { return img.archivePath }
            return nil
        }.prefix(6)
        guard !paths.isEmpty else { return }
        let targetBookID = bookID
        let imagePaths = Array(paths)
        Task {
            for path in imagePaths {
                _ = await library.loadChapterImage(bookID: targetBookID, archivePath: path)
            }
        }
    }

    private func repaginate(preserving anchor: PageAnchor?) {
        guard let chapter, !chapter.blocks.isEmpty else {
            pages = []
            currentPageIndex = 0
            return
        }
        let newPages = ChapterPaginator.paginate(
            chapter: chapter,
            pageSize: textAreaSize,
            appearance: appearance
        )
        pages = newPages
        if let anchor {
            currentPageIndex = ChapterPaginator.pageIndex(in: newPages, containing: anchor)
        } else {
            currentPageIndex = min(currentPageIndex, max(0, newPages.count - 1))
        }
    }

    private func followPlayback(to position: ReadingPosition, sentenceRange: Range<Int>?) {
        let charOffset = sentenceRange?.lowerBound ?? position.charOffset
        let anchor = PageAnchor(paragraphIndex: position.paragraphIndex, charOffset: charOffset)

        if position.chapterIndex != currentChapterIndex {
            currentChapterIndex = position.chapterIndex
            Task {
                await loadCurrentChapter(initialAnchor: anchor)
            }
            return
        }

        let targetPage = ChapterPaginator.pageIndex(in: pages, containing: anchor)
        if targetPage != currentPageIndex && !isAnimatingFlip, let fromPage = currentPage {
            let direction: PageTurnDirection = targetPage > currentPageIndex ? .forward : .backward
            let toPage = pages[targetPage]
            animateFlip(
                FlipTransitionState(
                    basePage: direction == .forward ? toPage : fromPage,
                    turningPage: direction == .forward ? fromPage : toPage,
                    direction: direction,
                    targetChapterIndex: currentChapterIndex,
                    targetPageIndex: targetPage
                ),
                targetChapter: chapter,
                targetPages: pages
            )
        }
    }

    private func moveChapter(by delta: Int, startAtEnd: Bool) {
        guard let book, book.totalChapters > 0 else { return }
        let target = min(max(currentChapterIndex + delta, 0), book.totalChapters - 1)
        guard target != currentChapterIndex else { return }
        clearSelection()
        currentChapterIndex = target
        library.updatePosition(ReadingPosition(chapterIndex: target, paragraphIndex: 0), for: bookID)
        Task {
            await loadCurrentChapter(startAtEnd: startAtEnd, searchDirection: delta >= 0 ? 1 : -1)
        }
    }

    private func handleActiveSentenceTap(_ slice: PageParagraphSlice) {
        let position = ReadingPosition(
            chapterIndex: slice.chapterIndex,
            paragraphIndex: slice.paragraphIndex,
            charOffset: slice.charRange.lowerBound
        )
        Task {
            await playback.togglePlayPause(bookID: bookID, fallbackPosition: position)
        }
    }

    private func handleKeyboardCommand(_ command: ReaderKeyboardCommand) {
        switch command {
        case .previousPage:
            turnPageBackward()
        case .nextPage:
            turnPageForward()
        case .togglePlayback:
            Task {
                await playback.togglePlayPause(bookID: bookID, fallbackPosition: currentReadingPosition)
            }
        case .dismissSelection:
            clearSelection()
            #if os(macOS)
            isReaderFocused = true
            #endif
        }
    }

    private func handleTextSelection(
        slice: PageParagraphSlice,
        localSelection: LocalTextSelection,
        frameInSurface: CGRect,
        dictionaryAction: @escaping () -> Void
    ) {
        let text = slice.text
        let lower = max(0, min(localSelection.charRange.lowerBound, text.count))
        let upper = max(lower, min(localSelection.charRange.upperBound, text.count))
        guard lower < upper else {
            clearSelection()
            return
        }

        let startIndex = text.index(text.startIndex, offsetBy: lower)
        let endIndex = text.index(text.startIndex, offsetBy: upper)
        let selectedText = String(text[startIndex..<endIndex])
        let paragraphLower = slice.charRange.lowerBound + lower
        let paragraphUpper = slice.charRange.lowerBound + upper

        let fullParagraph = chapter?.paragraphs.first { $0.paragraphIndex == slice.paragraphIndex }?.text ?? text
        let resolvedSentence = selectionChunker.sentence(
            containingCharOffset: paragraphLower,
            in: fullParagraph
        )

        let context = TextSelectionContext(
            bookID: bookID,
            chapterIndex: slice.chapterIndex,
            paragraphIndex: slice.paragraphIndex,
            paragraphCharRange: paragraphLower..<paragraphUpper,
            sliceCharRange: lower..<upper,
            selectedText: selectedText,
            surroundingSentence: resolvedSentence?.span.text ?? selectedText,
            sentenceIndex: resolvedSentence?.index ?? 0,
            bookLanguage: detectedBookLanguage
        )

        let rectInSurface = localSelection.boundingRect.offsetBy(
            dx: frameInSurface.minX,
            dy: frameInSurface.minY
        )

        macDictionaryAction = dictionaryAction
        activeSelection = ActivePageSelection(
            sliceID: slice.id,
            context: context,
            anchorRect: rectInSurface
        )
    }

    private func clearSelection() {
        activeSelection = nil
        macDictionaryAction = nil
    }

    private var selectionActionHost: TextSelectionActionHost {
        TextSelectionActionHost(
            copyToPasteboard: { text in
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                #elseif os(iOS)
                UIPasteboard.general.string = text
                #endif
            },
            listenFromSelection: { context in
                let position = ReadingPosition(
                    chapterIndex: context.chapterIndex,
                    paragraphIndex: context.paragraphIndex,
                    charOffset: context.paragraphCharRange.lowerBound
                )
                library.updatePosition(position, for: bookID)
                Task {
                    await playback.play(
                        bookID: bookID,
                        from: position,
                        sentenceIndex: context.sentenceIndex
                    )
                }
            },
            lookUpSelection: { context in
                #if os(macOS)
                let action = macDictionaryAction
                clearSelection()
                action?()
                #elseif os(iOS)
                let term = context.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
                clearSelection()
                if !term.isEmpty {
                    iosDictionaryTerm = IdentifiableLookupTerm(term: term)
                }
                #endif
            },
            dismissSelection: {
                clearSelection()
            },
            presentResultPanel: { panel in
                activeResultPanel = panel
            }
        )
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
                    Task {
                        await loadCurrentChapter()
                    }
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
}

private struct ChapterImageSliceView: View {
    let bookID: UUID
    let slice: PageImageSlice

    @Environment(LibraryStore.self) private var library
    @State private var loadedImage: CGImage?

    var body: some View {
        let displayImage = loadedImage ?? library.cachedChapterImage(bookID: bookID, archivePath: slice.archivePath)

        Group {
            if let image = displayImage {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Color.clear
            }
        }
        .frame(width: slice.displayWidth, height: slice.displayHeight)
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityLabel(slice.altText ?? String(localized: "Illustration"))
        .task(id: "\(bookID.uuidString):\(slice.archivePath)") {
            guard loadedImage == nil else { return }
            if let cached = library.cachedChapterImage(bookID: bookID, archivePath: slice.archivePath) {
                loadedImage = cached
                return
            }
            loadedImage = await library.loadChapterImage(bookID: bookID, archivePath: slice.archivePath)
        }
    }
}

private struct InteractiveSliceRowView: View {
    let slice: PageParagraphSlice
    let appearance: ReaderAppearance
    let theme: ReaderThemeStyle
    let isActive: Bool
    let activeSentenceRange: Range<Int>?
    let selectedLocalRange: Range<Int>?
    let isSelectionOwner: Bool
    let onSelection: (LocalTextSelection, CGRect, @escaping () -> Void) -> Void
    let onClearSelection: () -> Void
    let onTapActiveSentence: () -> Void
    let onKeyboardCommand: (ReaderKeyboardCommand) -> Void

    @State private var frameInSurface: CGRect = .zero

    private var activeSentenceLocalRange: Range<Int>? {
        guard isActive, let activeSentenceRange else { return nil }
        let overlapStart = max(activeSentenceRange.lowerBound, slice.charRange.lowerBound)
        let overlapEnd = min(activeSentenceRange.upperBound, slice.charRange.upperBound)
        guard overlapStart < overlapEnd else { return nil }
        let localStart = overlapStart - slice.charRange.lowerBound
        let localEnd = overlapEnd - slice.charRange.lowerBound
        guard localStart >= 0, localEnd <= slice.text.count, localStart < localEnd else {
            return nil
        }
        return localStart..<localEnd
    }

    var body: some View {
        SelectableParagraphTextView(
            slice: slice,
            appearance: appearance,
            theme: theme,
            activeSentenceLocalRange: activeSentenceLocalRange,
            selectedLocalRange: selectedLocalRange,
            isSelectionOwner: isSelectionOwner,
            onSelection: { localSelection, dictAction in
                onSelection(localSelection, frameInSurface, dictAction)
            },
            onClearSelection: onClearSelection,
            onTapActiveSentence: onTapActiveSentence,
            onKeyboardCommand: onKeyboardCommand
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("readerPageSurface"))
        } action: { newFrame in
            frameInSurface = newFrame
        }
    }
}

private struct SliceRowView: View {
    let slice: PageParagraphSlice
    let appearance: ReaderAppearance
    let theme: ReaderThemeStyle
    let isActive: Bool
    let activeSentenceRange: Range<Int>?

    var body: some View {
        Text(attributedText)
            .font(
                .system(
                    size: CGFloat(slice.isHeading ? appearance.headingFontSize : appearance.fontSize),
                    weight: slice.isHeading ? .semibold : .regular,
                    design: appearance.fontDesign.swiftUIDesign
                )
            )
            .foregroundStyle(theme.ink)
            .lineSpacing(CGFloat(slice.isHeading ? max(4, appearance.lineSpacing * 0.8) : appearance.lineSpacing))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
    }

    private var attributedText: AttributedString {
        var result = AttributedString(slice.text)
        guard isActive, let activeSentenceRange else { return result }

        // Intersect paragraph sentence range with this slice's character range.
        let overlapStart = max(activeSentenceRange.lowerBound, slice.charRange.lowerBound)
        let overlapEnd = min(activeSentenceRange.upperBound, slice.charRange.upperBound)
        guard overlapStart < overlapEnd else { return result }

        let localStart = overlapStart - slice.charRange.lowerBound
        let localEnd = overlapEnd - slice.charRange.lowerBound
        let text = slice.text
        guard localStart >= 0, localEnd <= text.count, localStart < localEnd else {
            return result
        }

        let start = text.index(text.startIndex, offsetBy: localStart)
        let end = text.index(text.startIndex, offsetBy: localEnd)
        if let attrStart = AttributedString.Index(start, within: result),
           let attrEnd = AttributedString.Index(end, within: result) {
            result[attrStart..<attrEnd].backgroundColor = theme.activeSentenceHighlight
        }
        return result
    }
}

private struct ReaderPlaybackBar: View {
    let bookID: UUID
    let fallbackPosition: ReadingPosition
    let activeModelName: String
    let runtime: TTSRuntimeKind
    let bookLanguage: String
    let bookProgress: Double
    let theme: ReaderThemeStyle

    @Environment(ModelRegistryStore.self) private var models
    @Environment(PlaybackController.self) private var playback

    private let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private var voiceOptions: [TTSVoiceOption] {
        models.availableVoices(for: runtime, language: bookLanguage)
    }

    private var selectedVoiceID: String? {
        models.selectedVoiceID(for: runtime, language: bookLanguage)
    }

    private var selectedVoiceLabel: String {
        guard let id = selectedVoiceID,
              let match = voiceOptions.first(where: { $0.id == id }) else {
            return String(localized: "Auto")
        }
        return match.name
    }

    var body: some View {
        VStack(spacing: 8) {
            if case .failed(let message) = playback.state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(playback.activeComputeBackend.map { "\(activeModelName) · \($0.localizedShortLabel)" } ?? activeModelName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.ink)
                        .lineLimit(1)
                    Text("\(Int((bookProgress * 100).rounded()))% read")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(theme.secondaryInk)
                }
                .frame(minWidth: 88, alignment: .leading)

                Spacer()

                Button {
                    Task { await playback.togglePlayPause(bookID: bookID, fallbackPosition: fallbackPosition) }
                } label: {
                    if playback.state == .loadingModel {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: isPlayingHere ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 24, height: 24)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accent)
                .clipShape(Circle())

                Spacer()

                Menu {
                    Button {
                        Task { await playback.selectVoice(nil, language: bookLanguage) }
                    } label: {
                        HStack {
                            Text("Auto")
                            if selectedVoiceID == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    if !voiceOptions.isEmpty {
                        Divider()
                        ForEach(voiceOptions) { option in
                            Button {
                                Task { await playback.selectVoice(option.id, language: bookLanguage) }
                            } label: {
                                HStack {
                                    Text(option.name)
                                    if selectedVoiceID == option.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label(selectedVoiceLabel, systemImage: "waveform")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.ink)
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)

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
                        .foregroundStyle(theme.ink)
                        .frame(minWidth: 40)
                }
                .menuStyle(.borderlessButton)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.chromeSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(theme.chromeBorder, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.35 : 0.10), radius: 12, y: 4)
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
