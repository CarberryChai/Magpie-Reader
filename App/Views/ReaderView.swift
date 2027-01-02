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

#if os(iOS)
@MainActor
private enum ReaderIdleTimerController {
    private static var activeLeases: Set<UUID> = []

    static func setActive(_ active: Bool, leaseID: UUID) {
        if active {
            activeLeases.insert(leaseID)
        } else {
            activeLeases.remove(leaseID)
        }
        UIApplication.shared.isIdleTimerDisabled = !activeLeases.isEmpty
    }
}
#endif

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
    @State private var surfaceWidth: CGFloat = 560

    @State private var flipState: FlipTransitionState?
    @State private var flipProgress: Double = 0
    @State private var isAnimatingFlip = false
    @State private var isLoadingCrossChapter = false
    @State private var chapterLoadGeneration: UInt64 = 0
    @State private var chapterLoadTask: Task<Void, Never>?
    @State private var repaginateTask: Task<Void, Never>?
    @State private var pendingRepaginateAnchor: PageAnchor?

    @State private var loadError: String?
    @State private var isTOCPresented = false
    @State private var isAppearancePresented = false
    @State private var isChromeVisible = true
    @State private var viewportWidth: CGFloat = 560
    @State private var didInitializePosition = false

    @State private var activeSelection: ActivePageSelection?
    @State private var macDictionaryAction: (() -> Void)?
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var iosDictionaryTerm: IdentifiableLookupTerm?
    @State private var isReaderVisible = false
    @State private var idleTimerLeaseID = UUID()
    #endif

    private static let chromeAnimation: Animation = .spring(duration: 0.34, bounce: 0.05)

    private let selectionChunker = SentenceChunker()
    private let selectionActions = TextSelectionActionRegistry.defaultActions()

    private var book: BookRecord? {
        library.book(for: bookID)
    }

    private var appearance: ReaderAppearance {
        appearanceStore.appearance
    }

    private var layoutMetrics: ReaderTextLayoutMetrics {
        ReaderTextLayoutMetrics(appearance: appearance)
    }

    private var theme: ReaderThemeStyle {
        ReaderThemeStyle.style(for: appearance.themeID)
    }

    private var effectiveChromeVisible: Bool {
        isChromeVisible || loadError != nil || chapter?.blocks.isEmpty == true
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
        }
        .overlay(alignment: .bottom) {
            if let book {
                let resolvedModel = models.resolvedActiveModel().0
                ReaderPlaybackBar(
                    bookID: bookID,
                    fallbackPosition: currentReadingPosition,
                    activeModelName: resolvedModel.localizedName,
                    runtime: resolvedModel.runtime,
                    bookLanguage: detectedBookLanguage,
                    bookProgress: book.progress,
                    theme: theme
                )
                .opacity(isChromeVisible ? 1 : 0)
                .offset(y: isChromeVisible ? 0 : 36)
                .scaleEffect(isChromeVisible ? 1 : 0.96, anchor: .bottom)
                .allowsHitTesting(isChromeVisible)
                .accessibilityHidden(!isChromeVisible)
                .animation(Self.chromeAnimation, value: isChromeVisible)
            }
        }
        .preferredColorScheme(theme.colorScheme)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(!effectiveChromeVisible)
        .persistentSystemOverlays(effectiveChromeVisible ? .automatic : .hidden)
        .overlay(alignment: .top) {
            iosTopChromeBar
        }
        #else
        .navigationTitle(effectiveChromeVisible ? (chapter?.title ?? book?.title ?? String(localized: "Reader")) : "")
        .toolbar(effectiveChromeVisible ? .visible : .hidden, for: .windowToolbar)
        .background(
            CommandTapMonitor(
                isKeyboardNavigationEnabled: !isTOCPresented && !isAppearancePresented,
                hasActiveSelection: activeSelection != nil,
                onCommandTap: {
                    toggleChrome()
                },
                onKeyboardCommand: { command in
                    handleKeyboardCommand(command)
                }
            )
        )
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
                .popover(isPresented: $isAppearancePresented, arrowEdge: .bottom) {
                    ReaderAppearancePopover()
                        .environment(appearanceStore)
                }

                Button {
                    moveChapter(by: 1, startAtEnd: false)
                } label: {
                    Label("Next Chapter", systemImage: "chevron.right")
                }
                .disabled((book?.totalChapters ?? 0) <= currentChapterIndex + 1)
            }
        }
        #endif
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
        .task(id: bookID) {
            if !didInitializePosition, let book {
                didInitializePosition = true
                currentChapterIndex = min(max(book.position.chapterIndex, 0), max(book.totalChapters - 1, 0))
                library.markOpened(bookID: bookID)
            }
            let initialAnchor: PageAnchor? = book.flatMap { record in
                if record.position.paragraphIndex == 0
                    && record.position.charOffset == 0
                    && record.position.imageBlockIndex == nil {
                    return nil
                }
                return PageAnchor(
                    paragraphIndex: record.position.paragraphIndex,
                    charOffset: record.position.charOffset,
                    imageBlockIndex: record.position.imageBlockIndex
                )
            }
            scheduleChapterLoad(chapterIndex: currentChapterIndex, initialAnchor: initialAnchor)
        }
        #if os(iOS)
        .onAppear {
            isReaderVisible = true
            updateIdleTimer()
        }
        .onChange(of: scenePhase) { _, _ in
            updateIdleTimer()
        }
        #endif
        .onDisappear {
            #if os(iOS)
            isReaderVisible = false
            updateIdleTimer()
            #endif
            chapterLoadTask?.cancel()
            chapterLoadTask = nil
            repaginateTask?.cancel()
            repaginateTask = nil
            pendingRepaginateAnchor = nil
            isLoadingCrossChapter = false
            appearanceStore.flushPendingSave()
            Task {
                await library.flushPendingSaves()
            }
        }
        .onChange(of: appearance) { oldValue, newValue in
            let layoutChanged = oldValue.fontSize != newValue.fontSize
                || oldValue.lineHeightMultiple != newValue.lineHeightMultiple
                || oldValue.fontDesign != newValue.fontDesign
                || oldValue.measure != newValue.measure
            guard layoutChanged else { return }
            clearSelection()
            scheduleDebouncedRepaginate()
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
                charOffset: anchor.charOffset,
                imageBlockIndex: anchor.imageBlockIndex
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
                    #if os(iOS)
                    // Place left/right screen-edge tap zones behind page content so
                    // text near the left/right edges stays selectable while margin
                    // and empty-area taps still turn pages.
                    if activeSelection == nil && flipState == nil {
                        edgeNavigationOverlay
                    }
                    #endif

                    // Measure the exact inner reading area for CoreText pagination.
                    pageContentContainer
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.width
                        } action: { newWidth in
                            viewportWidth = newWidth
                        }
                }
                .coordinateSpace(name: "readerStage")
                #if os(iOS)
                .gesture(readerSwipeGesture)
                #endif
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
        #if os(iOS)
        let bottomPadding: CGFloat = 18
        #else
        let bottomPadding: CGFloat = isChromeVisible ? 104 : 18
        #endif

        return VStack(spacing: 0) {
            ZStack {
                let basePage = flipState?.basePage ?? currentPage
                if let basePage {
                    renderPageSurface(basePage, interactive: true)
                        .id(basePage.id)
                        .allowsHitTesting(flipState == nil)
                }

                if let flip = flipState {
                    // Rotating book page anchored on the left spine edge.
                    let angle: Double = flip.direction == .forward
                        ? -90.0 * flipProgress
                        : -90.0 * (1.0 - flipProgress)
                    let foldOpacity: Double = flip.direction == .forward
                        ? 0.24 * flipProgress
                        : 0.24 * (1.0 - flipProgress)

                    renderPageSurface(flip.turningPage, interactive: false)
                        .id("turning:\(flip.turningPage.id)")
                        .allowsHitTesting(false)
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
                if abs(inner.width - surfaceWidth) > 0.5 {
                    surfaceWidth = inner.width
                }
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
            #if os(iOS)
            .opacity(isChromeVisible ? 0 : 1)
            .animation(Self.chromeAnimation, value: isChromeVisible)
            #endif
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
                .allowsHitTesting(interactive && activeSelection != nil)
                .onTapGesture {
                    if interactive && activeSelection != nil {
                        clearSelection()
                    }
                }

            VStack(alignment: .leading, spacing: layoutMetrics.paragraphSpacing) {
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

                        let effectiveSurfaceWidth = max(120, surfaceWidth)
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
                                hasActiveSelection: activeSelection != nil,
                                preferredWidth: effectiveSurfaceWidth,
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
                                onTapUnhandled: { stagePoint in
                                    #if os(iOS)
                                    handleUnhandledPageTap(at: stagePoint)
                                    #endif
                                }
                            )
                        } else {
                            SliceRowView(
                                slice: slice,
                                appearance: appearance,
                                theme: theme,
                                isActive: isActiveParagraph,
                                activeSentenceRange: activeRange,
                                width: effectiveSurfaceWidth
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
    private var iosTopChromeBar: some View {
        let canGoPrevious = currentChapterIndex > 0
        let canGoNext = (book?.totalChapters ?? 0) > currentChapterIndex + 1

        return HStack(spacing: 6) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.ink)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Bookshelf")

            Text(chapter?.title ?? book?.title ?? String(localized: "Reader"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                moveChapter(by: -1, startAtEnd: false)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(canGoPrevious ? theme.ink : theme.secondaryInk.opacity(0.4))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canGoPrevious)
            .accessibilityLabel("Previous Chapter")

            Button {
                isTOCPresented = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.ink)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Contents")
            .popover(isPresented: $isTOCPresented) {
                tocList
                    .frame(minWidth: 260, minHeight: 280)
            }

            Button {
                isAppearancePresented.toggle()
            } label: {
                Image(systemName: "textformat.size")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.ink)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Appearance")

            Button {
                moveChapter(by: 1, startAtEnd: false)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(canGoNext ? theme.ink : theme.secondaryInk.opacity(0.4))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canGoNext)
            .accessibilityLabel("Next Chapter")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.chromeSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(theme.chromeBorder, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.35 : 0.10), radius: 12, y: 4)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .frame(maxWidth: 640)
        .opacity(effectiveChromeVisible ? 1 : 0)
        .offset(y: effectiveChromeVisible ? 0 : -28)
        .scaleEffect(effectiveChromeVisible ? 1 : 0.97, anchor: .top)
        .allowsHitTesting(effectiveChromeVisible)
        .accessibilityHidden(!effectiveChromeVisible)
        .animation(Self.chromeAnimation, value: effectiveChromeVisible)
    }

    private static func tapEdgeWidth(for viewportWidth: CGFloat) -> CGFloat {
        min(max(56, viewportWidth * 0.24), viewportWidth * 0.35)
    }

    private var edgeNavigationOverlay: some View {
        GeometryReader { proxy in
            let edgeWidth = Self.tapEdgeWidth(for: proxy.size.width)
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: edgeWidth)
                    .contentShape(Rectangle())
                    .onTapGesture { turnPageBackward() }

                Color.clear
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleChrome() }

                Color.clear
                    .frame(width: edgeWidth)
                    .contentShape(Rectangle())
                    .onTapGesture { turnPageForward() }
            }
            .padding(.top, effectiveChromeVisible ? 64 : 0)
            .padding(.bottom, isChromeVisible ? 108 : 0)
        }
    }

    private func handleUnhandledPageTap(at stagePoint: CGPoint) {
        guard activeSelection == nil, flipState == nil, viewportWidth > 0 else { return }
        let edgeWidth = Self.tapEdgeWidth(for: viewportWidth)
        if stagePoint.x < edgeWidth {
            turnPageBackward()
        } else if stagePoint.x > viewportWidth - edgeWidth {
            turnPageForward()
        } else {
            toggleChrome()
        }
    }

    private var readerSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onEnded { value in
                let horizontal = value.translation.width
                let vertical = value.translation.height

                guard abs(horizontal) > max(42, abs(vertical) * 1.4) else { return }
                if horizontal < 0 {
                    turnPageForward()
                } else {
                    turnPageBackward()
                }
            }
    }
    #endif

    private func toggleChrome() {
        withAnimation(Self.chromeAnimation) {
            isChromeVisible.toggle()
        }
    }

    #if os(iOS)
    private func updateIdleTimer() {
        ReaderIdleTimerController.setActive(
            isReaderVisible && scenePhase == .active,
            leaseID: idleTimerLeaseID
        )
    }
    #endif

    // MARK: - Page turning & animation

    private func turnPageForward() {
        guard !isAnimatingFlip, !isLoadingCrossChapter else { return }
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
                targetPages: pages,
                generation: chapterLoadGeneration
            )
        } else if currentChapterIndex + 1 < (book?.totalChapters ?? 0) {
            startTurnAcrossChapter(from: currentChapterIndex, direction: .forward, fromPage: fromPage)
        }
    }

    private func turnPageBackward() {
        guard !isAnimatingFlip, !isLoadingCrossChapter else { return }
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
                targetPages: pages,
                generation: chapterLoadGeneration
            )
        } else if currentChapterIndex > 0 {
            startTurnAcrossChapter(from: currentChapterIndex, direction: .backward, fromPage: fromPage)
        }
    }

    private func startTurnAcrossChapter(
        from startChapterIndex: Int,
        direction: PageTurnDirection,
        fromPage: ReaderPage
    ) {
        chapterLoadTask?.cancel()
        repaginateTask?.cancel()
        repaginateTask = nil
        pendingRepaginateAnchor = nil
        chapterLoadGeneration &+= 1
        let generation = chapterLoadGeneration
        isLoadingCrossChapter = true

        chapterLoadTask = Task {
            await turnAcrossChapter(
                from: startChapterIndex,
                direction: direction,
                fromPage: fromPage,
                generation: generation
            )
        }
    }

    private func turnAcrossChapter(
        from startChapterIndex: Int,
        direction: PageTurnDirection,
        fromPage: ReaderPage,
        generation: UInt64
    ) async {
        defer {
            if chapterLoadGeneration == generation {
                isLoadingCrossChapter = false
                chapterLoadTask = nil
            }
        }
        guard let book else { return }
        let step = direction == .forward ? 1 : -1
        var cursor = startChapterIndex + step

        while cursor >= 0 && cursor < book.totalChapters {
            guard !Task.isCancelled, chapterLoadGeneration == generation else { return }
            let targetChapterIndex = cursor
            cursor += step
            guard let nextChapter = try? await library.loadChapter(bookID: bookID, chapterIndex: targetChapterIndex) else {
                continue
            }
            guard !Task.isCancelled, chapterLoadGeneration == generation else { return }
            guard !nextChapter.blocks.isEmpty else {
                continue
            }
            let nextPages = ChapterPaginator.paginate(
                chapter: nextChapter,
                pageSize: textAreaSize,
                appearance: appearance,
                metrics: layoutMetrics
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

            animateFlip(transition, targetChapter: nextChapter, targetPages: nextPages, generation: generation)
            return
        }
    }

    private func animateFlip(
        _ transition: FlipTransitionState,
        targetChapter: ChapterContent?,
        targetPages: [ReaderPage],
        generation: UInt64
    ) {
        clearSelection()
        isAnimatingFlip = true
        flipProgress = 0
        flipState = transition

        withAnimation(.easeInOut(duration: 0.34)) {
            flipProgress = 1.0
        } completion: {
            guard chapterLoadGeneration == generation else {
                flipState = nil
                flipProgress = 0
                isAnimatingFlip = false
                return
            }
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
                        charOffset: anchor.charOffset,
                        imageBlockIndex: anchor.imageBlockIndex
                    ),
                    for: bookID
                )
            }
        }
    }

    // MARK: - Loading & Reflow

    private func scheduleChapterLoad(
        chapterIndex: Int,
        initialAnchor: PageAnchor? = nil,
        startAtEnd: Bool = false,
        searchDirection: Int = 1
    ) {
        chapterLoadTask?.cancel()
        repaginateTask?.cancel()
        repaginateTask = nil
        pendingRepaginateAnchor = nil

        chapterLoadGeneration &+= 1
        let generation = chapterLoadGeneration
        currentChapterIndex = chapterIndex
        isLoadingCrossChapter = false
        if flipState != nil || isAnimatingFlip {
            flipState = nil
            flipProgress = 0
            isAnimatingFlip = false
        }

        chapterLoadTask = Task {
            await performChapterLoad(
                chapterIndex: chapterIndex,
                generation: generation,
                initialAnchor: initialAnchor,
                startAtEnd: startAtEnd,
                searchDirection: searchDirection
            )
        }
    }

    private func performChapterLoad(
        chapterIndex: Int,
        generation: UInt64,
        initialAnchor: PageAnchor? = nil,
        startAtEnd: Bool = false,
        searchDirection: Int = 1
    ) async {
        defer {
            if chapterLoadGeneration == generation {
                chapterLoadTask = nil
            }
        }
        clearSelection()
        loadError = nil
        do {
            let loaded = try await library.loadChapter(bookID: bookID, chapterIndex: chapterIndex)
            guard !Task.isCancelled, chapterLoadGeneration == generation else { return }

            if loaded.blocks.isEmpty, let book {
                let forward = chapterIndex + 1 < book.totalChapters
                    ? Array((chapterIndex + 1)..<book.totalChapters)
                    : []
                let backward = chapterIndex > 0
                    ? Array((0..<chapterIndex).reversed())
                    : []
                let candidates = searchDirection >= 0 ? (forward + backward) : (backward + forward)

                for candidateIndex in candidates {
                    guard !Task.isCancelled, chapterLoadGeneration == generation else { return }
                    let candidate = try await library.loadChapter(bookID: bookID, chapterIndex: candidateIndex)
                    guard !Task.isCancelled, chapterLoadGeneration == generation else { return }
                    if !candidate.blocks.isEmpty {
                        chapter = candidate
                        currentChapterIndex = candidateIndex
                        prewarmImages(for: candidate)
                        let newPages = ChapterPaginator.paginate(
                            chapter: candidate,
                            pageSize: textAreaSize,
                            appearance: appearance,
                            metrics: layoutMetrics
                        )
                        pages = newPages
                        currentPageIndex = startAtEnd ? max(0, newPages.count - 1) : 0
                        if let anchor = newPages.indices.contains(currentPageIndex) ? newPages[currentPageIndex].anchor : nil {
                            library.updatePosition(
                                ReadingPosition(
                                    chapterIndex: candidateIndex,
                                    paragraphIndex: anchor.paragraphIndex,
                                    charOffset: anchor.charOffset,
                                    imageBlockIndex: anchor.imageBlockIndex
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
                appearance: appearance,
                metrics: layoutMetrics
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
            guard !(error is CancellationError), !Task.isCancelled, chapterLoadGeneration == generation else {
                return
            }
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

    private func scheduleDebouncedRepaginate() {
        if pendingRepaginateAnchor == nil {
            pendingRepaginateAnchor = currentPage?.anchor
        }
        repaginateTask?.cancel()
        let anchor = pendingRepaginateAnchor
        repaginateTask = Task {
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            repaginateTask = nil
            pendingRepaginateAnchor = nil
            repaginate(preserving: anchor)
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
            appearance: appearance,
            metrics: layoutMetrics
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
            scheduleChapterLoad(chapterIndex: position.chapterIndex, initialAnchor: anchor)
            return
        }

        let targetPage = ChapterPaginator.pageIndex(in: pages, containing: anchor)
        if targetPage != currentPageIndex && !isAnimatingFlip && !isLoadingCrossChapter, let fromPage = currentPage {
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
                targetPages: pages,
                generation: chapterLoadGeneration
            )
        }
    }

    private func moveChapter(by delta: Int, startAtEnd: Bool) {
        guard let book, book.totalChapters > 0 else { return }
        let target = min(max(currentChapterIndex + delta, 0), book.totalChapters - 1)
        guard target != currentChapterIndex else { return }
        clearSelection()
        library.updatePosition(ReadingPosition(chapterIndex: target, paragraphIndex: 0), for: bookID)
        scheduleChapterLoad(
            chapterIndex: target,
            startAtEnd: startAtEnd,
            searchDirection: delta >= 0 ? 1 : -1
        )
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
            }
        )
    }

    private var tocList: some View {
        NavigationStack {
            List(book?.toc ?? []) { entry in
                Button {
                    library.updatePosition(
                        ReadingPosition(chapterIndex: entry.chapterIndex, paragraphIndex: 0),
                        for: bookID
                    )
                    isTOCPresented = false
                    scheduleChapterLoad(chapterIndex: entry.chapterIndex)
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

    private var accessibleLabel: Text {
        if let altText = slice.altText?.trimmingCharacters(in: .whitespacesAndNewlines), !altText.isEmpty {
            return Text(altText)
        }
        return Text("Illustration")
    }

    var body: some View {
        let displayImage = loadedImage ?? library.cachedChapterImage(bookID: bookID, archivePath: slice.archivePath)

        Group {
            if let image = displayImage {
                Image(image, scale: 1.0, label: accessibleLabel)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Color.clear
            }
        }
        .frame(width: slice.displayWidth, height: slice.displayHeight)
        .frame(maxWidth: .infinity, alignment: .center)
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
    let hasActiveSelection: Bool
    let preferredWidth: CGFloat
    let onSelection: (LocalTextSelection, CGRect, @escaping () -> Void) -> Void
    let onClearSelection: () -> Void
    let onTapActiveSentence: () -> Void
    let onTapUnhandled: ((CGPoint) -> Void)?

    @State private var frameInSurface: CGRect = .zero
    @State private var frameInStage: CGRect = .zero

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
            hasActiveSelection: hasActiveSelection,
            preferredWidth: preferredWidth,
            onSelection: { localSelection, dictAction in
                onSelection(localSelection, frameInSurface, dictAction)
            },
            onClearSelection: onClearSelection,
            onTapActiveSentence: onTapActiveSentence,
            onTapUnhandled: onTapUnhandled.map { handler in
                { localPoint in
                    handler(CGPoint(x: frameInStage.minX + localPoint.x, y: frameInStage.minY + localPoint.y))
                }
            }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("readerPageSurface"))
        } action: { newFrame in
            frameInSurface = newFrame
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("readerStage"))
        } action: { newFrame in
            frameInStage = newFrame
        }
    }
}

private struct SliceRowView: View {
    let slice: PageParagraphSlice
    let appearance: ReaderAppearance
    let theme: ReaderThemeStyle
    let isActive: Bool
    let activeSentenceRange: Range<Int>?
    let width: CGFloat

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
        StaticParagraphSliceView(
            slice: slice,
            appearance: appearance,
            theme: theme,
            activeSentenceLocalRange: activeSentenceLocalRange,
            width: width
        )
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

    @Environment(LibraryStore.self) private var library
    @Environment(ModelRegistryStore.self) private var models
    @Environment(PlaybackController.self) private var playback

    @State private var cachedVoiceOptions: [TTSVoiceOption] = []
    @State private var cachedVoiceKey = ""

    private let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private var voiceCacheKey: String {
        "\(runtime.rawValue):\(bookLanguage)"
    }

    private var selectedVoiceID: String? {
        models.selectedVoiceID(for: runtime, language: bookLanguage)
    }

    private var selectedVoiceLabel: String {
        guard let id = selectedVoiceID,
              let match = cachedVoiceOptions.first(where: { $0.id == id }) else {
            return String(localized: "Auto")
        }
        return match.name
    }

    private var isCurrentBookActive: Bool {
        playback.activeBookID == bookID && playback.state.isActive
    }

    private var isAnotherBookActive: Bool {
        playback.activeBookID != nil && playback.activeBookID != bookID && playback.state.isActive
    }

    private var isPlayingHere: Bool {
        playback.activeBookID == bookID && playback.state == .playing
    }

    private var isLoadingHere: Bool {
        playback.activeBookID == bookID && playback.state == .loadingModel
    }

    private var otherBookBannerText: String? {
        guard isAnotherBookActive else { return nil }
        let title = playback.activeBookID.flatMap { library.book(for: $0)?.title }
        switch playback.state {
        case .playing:
            return title.map { String(localized: "Playing: \($0)") } ?? String(localized: "Playing another book")
        case .paused:
            return title.map { String(localized: "Paused: \($0)") } ?? String(localized: "Paused in another book")
        case .loadingModel:
            return title.map { String(localized: "Loading: \($0)") } ?? String(localized: "Loading another book")
        case .idle, .failed:
            return nil
        }
    }

    private var playButtonAccessibilityLabel: String {
        if isPlayingHere {
            return String(localized: "Pause")
        }
        if isAnotherBookActive {
            return String(localized: "Listen to this book")
        }
        return String(localized: "Play")
    }

    var body: some View {
        VStack(spacing: 8) {
            if case .failed(let message) = playback.state,
               playback.activeBookID == nil || playback.activeBookID == bookID {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            if let otherBookBannerText {
                HStack(spacing: 8) {
                    Image(systemName: playback.state == .playing ? "speaker.wave.2.fill" : "pause.circle")
                        .font(.caption2)
                        .foregroundStyle(theme.accent)
                    Text(otherBookBannerText)
                        .font(.caption2)
                        .foregroundStyle(theme.secondaryInk)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Stop") {
                        Task { await playback.stop() }
                    }
                    .font(.caption2.weight(.medium))
                    .buttonStyle(.borderless)
                    .foregroundStyle(theme.accent)
                }
                .padding(.horizontal, 4)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    let backendLabel = isCurrentBookActive ? playback.activeComputeBackend?.localizedShortLabel : nil
                    Text(backendLabel.map { "\(activeModelName) · \($0)" } ?? activeModelName)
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
                    if isLoadingHere {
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
                .accessibilityLabel(playButtonAccessibilityLabel)
                .help(playButtonAccessibilityLabel)

                Spacer()

                Menu {
                    Button {
                        selectVoice(nil)
                    } label: {
                        HStack {
                            Text("Auto")
                            if selectedVoiceID == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    if !cachedVoiceOptions.isEmpty {
                        Divider()
                        ForEach(cachedVoiceOptions) { option in
                            Button {
                                selectVoice(option.id)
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
        .onAppear {
            refreshVoicesIfNeeded()
        }
        .onChange(of: voiceCacheKey) { _, _ in
            refreshVoicesIfNeeded()
        }
    }

    private func refreshVoicesIfNeeded() {
        let key = voiceCacheKey
        guard cachedVoiceKey != key else { return }
        cachedVoiceKey = key
        cachedVoiceOptions = models.availableVoices(for: runtime, language: bookLanguage)
    }

    private func selectVoice(_ voiceID: String?) {
        if isAnotherBookActive {
            // Update this book's voice preference without disrupting another book's active playback.
            models.setSelectedVoice(voiceID, for: runtime, language: bookLanguage)
        } else {
            Task { await playback.selectVoice(voiceID, language: bookLanguage) }
        }
    }

    private func formatRate(_ rate: Float) -> String {
        ReaderNumberFormatting.formatMultiplier(Double(rate), suffix: "x")
    }
}
