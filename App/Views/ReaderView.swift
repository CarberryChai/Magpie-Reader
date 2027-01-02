import MagpieCore
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private struct ActivePageSelection: Equatable {
    let sliceID: String
    let context: TextSelectionContext
    let anchorRect: CGRect
}

@Observable
@MainActor
private final class PageCurlCoordinator {
    var stateMachine = PageCurlStateMachine()
    var isCurlActive = false
    var pendingTargets: [Int: (chapter: ChapterContent, pages: [ReaderPage])] = [:]
    var activeGeneration: UInt64 = 0
    var activeDragLocked = false
    var dragRejected = false

    let renderer = PageCurlMetalRenderer()
    let texturePool = PageTexturePool()
    let boundaryPreloader = ChapterBoundaryPreloader()

    func reset() {
        stateMachine.reset()
        renderer.isActive = false
        renderer.resetTiming()
        isCurlActive = false
        pendingTargets.removeAll()
        activeDragLocked = false
        dragRejected = false
    }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var currentChapterIndex = 0
    @State private var chapter: ChapterContent?
    @State private var pages: [ReaderPage] = []
    @State private var currentPageIndex = 0
    @State private var textAreaSize: CGSize = CGSize(width: 560, height: 520)
    @State private var surfaceWidth: CGFloat = 560
    @State private var stageSize: CGSize = CGSize(width: 560, height: 600)

    @State private var curlCoordinator = PageCurlCoordinator()
    @State private var isLoadingCrossChapter = false
    @State private var chapterLoadGeneration: UInt64 = 0
    @State private var chapterLoadTask: Task<Void, Never>?
    @State private var repaginateTask: Task<Void, Never>?
    @State private var prewarmTask: Task<Void, Never>?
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
        .onAppear {
            configureCurlCallbacks()
            #if os(iOS)
            isReaderVisible = true
            updateIdleTimer()
            #endif
        }
        #if os(iOS)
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
            prewarmTask?.cancel()
            prewarmTask = nil
            pendingRepaginateAnchor = nil
            isLoadingCrossChapter = false
            curlCoordinator.boundaryPreloader.cancel()
            curlCoordinator.reset()
            curlCoordinator.texturePool.clear()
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
            if oldValue.themeID != newValue.themeID || layoutChanged {
                curlCoordinator.texturePool.clear()
            }
            guard layoutChanged else {
                if oldValue.themeID != newValue.themeID {
                    scheduleBoundaryPreloadAndWarmup()
                }
                return
            }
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
                    if activeSelection == nil && !curlCoordinator.isCurlActive {
                        edgeNavigationOverlay
                    }
                    #endif

                    // Measure the exact inner reading area for CoreText pagination.
                    pageContentContainer
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(curlCoordinator.isCurlActive ? 0 : 1)
                        .allowsHitTesting(!curlCoordinator.isCurlActive)
                        .onGeometryChange(for: CGSize.self) { proxy in
                            proxy.size
                        } action: { newSize in
                            if abs(newSize.width - stageSize.width) > 0.5 || abs(newSize.height - stageSize.height) > 0.5 {
                                stageSize = newSize
                                viewportWidth = newSize.width
                                curlCoordinator.texturePool.clear()
                                scheduleBoundaryPreloadAndWarmup()
                            }
                        }

                    if curlCoordinator.renderer.isReady {
                        PageCurlMetalView(
                            renderer: curlCoordinator.renderer,
                            isActive: curlCoordinator.isCurlActive
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .opacity(curlCoordinator.isCurlActive ? 1 : 0)
                    }
                }
                .coordinateSpace(name: "readerStage")
                #if os(iOS)
                .gesture(readerCurlDragGesture)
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
                if let currentPage {
                    renderPageSurface(currentPage, interactive: true)
                        .id(currentPage.id)
                        .allowsHitTesting(!curlCoordinator.isCurlActive)
                }

                if let selection = activeSelection, !curlCoordinator.isCurlActive {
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
        guard activeSelection == nil, !curlCoordinator.isCurlActive, viewportWidth > 0 else { return }
        let edgeWidth = Self.tapEdgeWidth(for: viewportWidth)
        if stagePoint.x < edgeWidth {
            turnPageBackward()
        } else if stagePoint.x > viewportWidth - edgeWidth {
            turnPageForward()
        } else {
            toggleChrome()
        }
    }

    private var readerCurlDragGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .named("readerStage"))
            .onChanged { value in
                guard activeSelection == nil,
                      !isTOCPresented,
                      !isAppearancePresented,
                      !isLoadingCrossChapter,
                      stageSize.width > 1,
                      stageSize.height > 1 else {
                    return
                }

                if reduceMotion {
                    return
                }

                if !curlCoordinator.activeDragLocked {
                    if curlCoordinator.dragRejected { return }
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) >= 12 else { return }
                    guard abs(dx) > abs(dy) * 1.15 else {
                        curlCoordinator.dragRejected = true
                        return
                    }

                    let normLocation = SIMD2<Double>(
                        Double(value.location.x / stageSize.width),
                        Double(value.location.y / stageSize.height)
                    )

                    // Recapture in-flight settling curl seamlessly if user grabs mid-turn.
                    if curlCoordinator.stateMachine.interruptSettlingWithDrag(at: normLocation) {
                        curlCoordinator.activeDragLocked = true
                        curlCoordinator.stateMachine.updateDrag(to: normLocation)
                        return
                    }

                    let direction: PageTurnDirection = dx < 0 ? .forward : .backward
                    let grabPoint = SIMD2<Double>(
                        Double(value.startLocation.x / stageSize.width),
                        Double(value.startLocation.y / stageSize.height)
                    )
                    if beginInteractiveCurl(direction: direction, grabPoint: grabPoint) {
                        curlCoordinator.activeDragLocked = true
                        curlCoordinator.stateMachine.updateDrag(to: normLocation)
                    } else {
                        curlCoordinator.dragRejected = true
                    }
                    return
                }

                let normLocation = SIMD2<Double>(
                    Double(value.location.x / stageSize.width),
                    Double(value.location.y / stageSize.height)
                )
                curlCoordinator.stateMachine.updateDrag(to: normLocation)
            }
            .onEnded { value in
                defer {
                    curlCoordinator.activeDragLocked = false
                    curlCoordinator.dragRejected = false
                }
                if reduceMotion {
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) > max(42, abs(dy) * 1.4) else { return }
                    if dx < 0 { turnPageForward() } else { turnPageBackward() }
                    return
                }
                guard curlCoordinator.isCurlActive else { return }
                let normVelocity = Double(value.velocity.width) / max(Double(stageSize.width), 1.0)
                curlCoordinator.stateMachine.endDrag(horizontalVelocityNormalized: normVelocity)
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

    // MARK: - Page turning, Metal curl & preloading

    private func configureCurlCallbacks() {
        curlCoordinator.renderer.onFrameStep = { [curlCoordinator] dt, aspect in
            curlCoordinator.stateMachine.step(dt: dt, aspect: aspect, config: .crispThinPaper)
        }
        curlCoordinator.renderer.onFinished = { outcome, session in
            finalizeCurl(outcome: outcome, session: session)
        }
    }

    private func syncRendererTheme() {
        curlCoordinator.renderer.isDarkTheme = theme.isDark
        curlCoordinator.renderer.paperColor = theme.paperColorSIMD
    }

    private func pageSnapshotKey(for page: ReaderPage, chapterTitle: String) -> PageTextureKey {
        let scale = max(1, displayScale)
        let pxW = max(1, Int((stageSize.width * scale).rounded()))
        let pxH = max(1, Int((stageSize.height * scale).rounded()))
        let activeKey: String
        if playback.activeBookID == bookID,
           let pos = playback.activePosition,
           pos.chapterIndex == page.chapterIndex {
            let range = playback.activeSentenceRange.map { "\($0.lowerBound)-\($0.upperBound)" } ?? ""
            activeKey = "\(pos.paragraphIndex):\(range)"
        } else {
            activeKey = "none"
        }
        let layoutSig = "\(appearance.fontSize)-\(appearance.lineHeightMultiple)-\(appearance.fontDesign.rawValue)-\(appearance.measure.rawValue)-\(Int(surfaceWidth.rounded()))-\(chapterTitle.hashValue)"
        return PageTextureKey(
            pageID: page.id,
            pixelWidth: pxW,
            pixelHeight: pxH,
            themeID: appearance.themeID,
            activeSentenceKey: activeKey,
            layoutSignature: layoutSig
        )
    }

    private func snapshotTexture(for page: ReaderPage, chapterTitle: String, pageCount: Int) -> MTLTexture? {
        guard stageSize.width > 10, stageSize.height > 10 else { return nil }
        let key = pageSnapshotKey(for: page, chapterTitle: chapterTitle)
        let horizontalPadding: CGFloat = 28
        let topPadding: CGFloat = 18
        #if os(iOS)
        let bottomPadding: CGFloat = 18
        let showFooter = !isChromeVisible
        #else
        let bottomPadding: CGFloat = isChromeVisible ? 104 : 18
        let showFooter = true
        #endif
        let effectiveWidth = max(120, surfaceWidth)
        let isImageOnlyPage = !page.items.isEmpty && page.items.allSatisfy {
            if case .image = $0 { return true }
            return false
        }

        return curlCoordinator.texturePool.texture(
            for: key,
            logicalSize: stageSize,
            scale: displayScale
        ) {
            ZStack {
                PaperBackgroundView(theme: theme)
                VStack(spacing: 0) {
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
                                SliceRowView(
                                    slice: slice,
                                    appearance: appearance,
                                    theme: theme,
                                    isActive: isActiveParagraph,
                                    activeSentenceRange: activeRange,
                                    width: effectiveWidth
                                )
                            case .image(let imageSlice):
                                ChapterImageSliceView(bookID: bookID, slice: imageSlice)
                                    .environment(library)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(
                        maxWidth: CGFloat(appearance.maxContentWidth),
                        maxHeight: .infinity,
                        alignment: isImageOnlyPage ? .center : .topLeading
                    )
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, topPadding)
                    .padding(.bottom, 8)

                    HStack {
                        Text(chapterTitle)
                            .lineLimit(1)
                        Spacer()
                        if pageCount > 0 {
                            Text("Page \(min(page.pageIndex + 1, pageCount)) of \(pageCount)")
                                .monospacedDigit()
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryInk)
                    .frame(maxWidth: CGFloat(appearance.maxContentWidth))
                    .padding(.horizontal, horizontalPadding)
                    .padding(.bottom, bottomPadding)
                    .opacity(showFooter ? 1 : 0)
                }
            }
        }
    }

    private func scheduleBoundaryPreloadAndWarmup() {
        guard let book, stageSize.width > 10, stageSize.height > 10 else { return }
        let key = ChapterBoundaryCacheKey(
            bookID: bookID,
            chapterIndex: currentChapterIndex,
            pageSize: textAreaSize,
            appearance: appearance
        )
        let targetBookID = bookID
        let lib = library
        curlCoordinator.boundaryPreloader.update(
            key: key,
            totalChapters: book.totalChapters,
            pageSize: textAreaSize,
            appearance: appearance
        ) { idx in
            try await lib.loadChapter(bookID: targetBookID, chapterIndex: idx)
        }

        prewarmTask?.cancel()
        prewarmTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, !curlCoordinator.isCurlActive else { return }
            guard let chapter, let currentPage else { return }
            _ = snapshotTexture(for: currentPage, chapterTitle: chapter.title, pageCount: pages.count)
            if currentPageIndex + 1 < pages.count {
                _ = snapshotTexture(for: pages[currentPageIndex + 1], chapterTitle: chapter.title, pageCount: pages.count)
            }
        }
    }

    private func resolveTurnTarget(direction: PageTurnDirection) -> (
        basePage: ReaderPage,
        turningPage: ReaderPage,
        targetChapterIndex: Int,
        targetPageIndex: Int,
        chapterMeta: (chapter: ChapterContent, pages: [ReaderPage])?
    )? {
        guard let fromPage = currentPage, chapter != nil else { return nil }
        switch direction {
        case .forward:
            if currentPageIndex + 1 < pages.count {
                let nextIndex = currentPageIndex + 1
                let toPage = pages[nextIndex]
                return (toPage, fromPage, currentChapterIndex, nextIndex, nil)
            }
            if let next = curlCoordinator.boundaryPreloader.boundary(for: .forward),
               let first = next.pages.first {
                return (first, fromPage, next.chapter.index, 0, (next.chapter, next.pages))
            }
            return nil
        case .backward:
            if currentPageIndex > 0 {
                let prevIndex = currentPageIndex - 1
                let toPage = pages[prevIndex]
                return (fromPage, toPage, currentChapterIndex, prevIndex, nil)
            }
            if let prev = curlCoordinator.boundaryPreloader.boundary(for: .backward),
               let last = prev.pages.last {
                return (fromPage, last, prev.chapter.index, prev.pages.count - 1, (prev.chapter, prev.pages))
            }
            return nil
        }
    }

    private func beginInteractiveCurl(direction: PageTurnDirection, grabPoint: SIMD2<Double>) -> Bool {
        guard curlCoordinator.renderer.isReady,
              let chapter,
              let target = resolveTurnTarget(direction: direction) else {
            return false
        }
        clearSelection()
        syncRendererTheme()

        let currentTitle = chapter.title
        let currentCount = pages.count
        let targetTitle = target.chapterMeta?.chapter.title ?? currentTitle
        let targetCount = target.chapterMeta?.pages.count ?? currentCount

        let turningTitle = direction == .forward ? currentTitle : targetTitle
        let turningCount = direction == .forward ? currentCount : targetCount
        let baseTitle = direction == .forward ? targetTitle : currentTitle
        let baseCount = direction == .forward ? targetCount : currentCount

        guard let frontTex = snapshotTexture(for: target.turningPage, chapterTitle: turningTitle, pageCount: turningCount),
              let backTex = snapshotTexture(for: target.basePage, chapterTitle: baseTitle, pageCount: baseCount) else {
            return false
        }

        if let meta = target.chapterMeta {
            curlCoordinator.pendingTargets[target.targetChapterIndex] = meta
        }
        curlCoordinator.activeGeneration = chapterLoadGeneration
        curlCoordinator.renderer.frontTexture = frontTex
        curlCoordinator.renderer.backTexture = backTex
        curlCoordinator.renderer.resetTiming()
        curlCoordinator.stateMachine.beginDrag(
            direction: direction,
            basePage: target.basePage,
            turningPage: target.turningPage,
            targetChapterIndex: target.targetChapterIndex,
            targetPageIndex: target.targetPageIndex,
            grabPoint: grabPoint
        )
        curlCoordinator.renderer.isActive = true
        curlCoordinator.isCurlActive = true
        return true
    }

    private func startSimulatedCurl(
        direction: PageTurnDirection,
        basePage: ReaderPage,
        turningPage: ReaderPage,
        targetChapterIndex: Int,
        targetPageIndex: Int,
        targetChapter: ChapterContent?,
        targetPages: [ReaderPage],
        generation: UInt64
    ) {
        clearSelection()

        // Crossfade cleanly when user enables Reduce Motion or Metal is unavailable.
        if reduceMotion || !curlCoordinator.renderer.isReady {
            withAnimation(.easeInOut(duration: 0.22)) {
                commitPageSwap(
                    targetChapter: targetChapter,
                    targetPages: targetPages,
                    targetChapterIndex: targetChapterIndex,
                    targetPageIndex: targetPageIndex
                )
            }
            return
        }

        // Flush any in-flight settling curl so rapid taps/key presses never lock out input.
        if let displaced = curlCoordinator.stateMachine.triggerSimulatedTurn(
            direction: direction,
            basePage: basePage,
            turningPage: turningPage,
            targetChapterIndex: targetChapterIndex,
            targetPageIndex: targetPageIndex,
            cornerY: 0.78,
            duration: PageCurlStyleConfig.crispThinPaper.simulatedTurnDuration
        ) {
            finalizeCurl(outcome: displaced.outcome, session: displaced.session, reactivate: false)
        }

        guard let currentChapter = chapter else {
            curlCoordinator.reset()
            return
        }

        let currentTitle = currentChapter.title
        let currentCount = pages.count
        let targetTitle = targetChapter?.title ?? currentTitle
        let targetCount = targetPages.count

        let turningTitle = direction == .forward ? currentTitle : targetTitle
        let turningCount = direction == .forward ? currentCount : targetCount
        let baseTitle = direction == .forward ? targetTitle : currentTitle
        let baseCount = direction == .forward ? targetCount : currentCount

        syncRendererTheme()
        guard let frontTex = snapshotTexture(for: turningPage, chapterTitle: turningTitle, pageCount: turningCount),
              let backTex = snapshotTexture(for: basePage, chapterTitle: baseTitle, pageCount: baseCount) else {
            curlCoordinator.reset()
            commitPageSwap(
                targetChapter: targetChapter,
                targetPages: targetPages,
                targetChapterIndex: targetChapterIndex,
                targetPageIndex: targetPageIndex
            )
            return
        }

        if let targetChapter {
            curlCoordinator.pendingTargets[targetChapterIndex] = (targetChapter, targetPages)
        }
        curlCoordinator.activeGeneration = generation
        curlCoordinator.renderer.frontTexture = frontTex
        curlCoordinator.renderer.backTexture = backTex
        curlCoordinator.renderer.resetTiming()
        curlCoordinator.renderer.isActive = true
        curlCoordinator.isCurlActive = true
    }

    private func finalizeCurl(outcome: PageCurlOutcome, session: PageCurlSession, reactivate: Bool = true) {
        let generationMatches = curlCoordinator.activeGeneration == chapterLoadGeneration
        let pendingMeta = curlCoordinator.pendingTargets.removeValue(forKey: session.targetChapterIndex)

        if !reactivate {
            if generationMatches && outcome == .commit {
                commitPageSwap(
                    targetChapter: pendingMeta?.chapter,
                    targetPages: pendingMeta?.pages ?? pages,
                    targetChapterIndex: session.targetChapterIndex,
                    targetPageIndex: session.targetPageIndex
                )
            }
            return
        }

        // Ignore stale async completion if a new curl already started on the same runloop turn.
        guard !curlCoordinator.stateMachine.isActive else { return }

        curlCoordinator.renderer.isActive = false
        curlCoordinator.isCurlActive = false

        if generationMatches && outcome == .commit {
            commitPageSwap(
                targetChapter: pendingMeta?.chapter,
                targetPages: pendingMeta?.pages ?? pages,
                targetChapterIndex: session.targetChapterIndex,
                targetPageIndex: session.targetPageIndex
            )
        }
        scheduleBoundaryPreloadAndWarmup()
    }

    private func commitPageSwap(
        targetChapter: ChapterContent?,
        targetPages: [ReaderPage],
        targetChapterIndex: Int,
        targetPageIndex: Int
    ) {
        if let targetChapter {
            chapter = targetChapter
            prewarmImages(for: targetChapter)
        }
        pages = targetPages
        currentChapterIndex = targetChapterIndex
        currentPageIndex = min(max(targetPageIndex, 0), max(0, targetPages.count - 1))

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

    private func turnPageForward() {
        guard !isLoadingCrossChapter else { return }
        guard let fromPage = currentPage else {
            moveChapter(by: 1, startAtEnd: false)
            return
        }
        if currentPageIndex + 1 < pages.count {
            let nextIndex = currentPageIndex + 1
            let toPage = pages[nextIndex]
            startSimulatedCurl(
                direction: .forward,
                basePage: toPage,
                turningPage: fromPage,
                targetChapterIndex: currentChapterIndex,
                targetPageIndex: nextIndex,
                targetChapter: nil,
                targetPages: pages,
                generation: chapterLoadGeneration
            )
        } else if let next = curlCoordinator.boundaryPreloader.boundary(for: .forward),
                  let first = next.pages.first {
            startSimulatedCurl(
                direction: .forward,
                basePage: first,
                turningPage: fromPage,
                targetChapterIndex: next.chapter.index,
                targetPageIndex: 0,
                targetChapter: next.chapter,
                targetPages: next.pages,
                generation: chapterLoadGeneration
            )
        } else if currentChapterIndex + 1 < (book?.totalChapters ?? 0) {
            startTurnAcrossChapter(from: currentChapterIndex, direction: .forward, fromPage: fromPage)
        }
    }

    private func turnPageBackward() {
        guard !isLoadingCrossChapter else { return }
        guard let fromPage = currentPage else {
            moveChapter(by: -1, startAtEnd: true)
            return
        }
        if currentPageIndex > 0 {
            let prevIndex = currentPageIndex - 1
            let toPage = pages[prevIndex]
            startSimulatedCurl(
                direction: .backward,
                basePage: fromPage,
                turningPage: toPage,
                targetChapterIndex: currentChapterIndex,
                targetPageIndex: prevIndex,
                targetChapter: nil,
                targetPages: pages,
                generation: chapterLoadGeneration
            )
        } else if let prev = curlCoordinator.boundaryPreloader.boundary(for: .backward),
                  let last = prev.pages.last {
            startSimulatedCurl(
                direction: .backward,
                basePage: fromPage,
                turningPage: last,
                targetChapterIndex: prev.chapter.index,
                targetPageIndex: prev.pages.count - 1,
                targetChapter: prev.chapter,
                targetPages: prev.pages,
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
            startSimulatedCurl(
                direction: direction,
                basePage: direction == .forward ? toPage : fromPage,
                turningPage: direction == .forward ? fromPage : toPage,
                targetChapterIndex: targetChapterIndex,
                targetPageIndex: targetPageIndex,
                targetChapter: nextChapter,
                targetPages: nextPages,
                generation: generation
            )
            return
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
        curlCoordinator.reset()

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
            scheduleBoundaryPreloadAndWarmup()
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
        curlCoordinator.texturePool.clear()
        scheduleBoundaryPreloadAndWarmup()
    }

    private func followPlayback(to position: ReadingPosition, sentenceRange: Range<Int>?) {
        let charOffset = sentenceRange?.lowerBound ?? position.charOffset
        let anchor = PageAnchor(paragraphIndex: position.paragraphIndex, charOffset: charOffset)

        if position.chapterIndex != currentChapterIndex {
            scheduleChapterLoad(chapterIndex: position.chapterIndex, initialAnchor: anchor)
            return
        }

        let targetPage = ChapterPaginator.pageIndex(in: pages, containing: anchor)
        if targetPage != currentPageIndex && !curlCoordinator.isCurlActive && !isLoadingCrossChapter, let fromPage = currentPage {
            let direction: PageTurnDirection = targetPage > currentPageIndex ? .forward : .backward
            let toPage = pages[targetPage]
            startSimulatedCurl(
                direction: direction,
                basePage: direction == .forward ? toPage : fromPage,
                turningPage: direction == .forward ? fromPage : toPage,
                targetChapterIndex: currentChapterIndex,
                targetPageIndex: targetPage,
                targetChapter: nil,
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
