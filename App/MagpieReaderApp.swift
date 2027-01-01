import MagpieCore
import SwiftUI

@main
struct MagpieReaderApp: App {
    @State private var library: LibraryStore
    @State private var models: ModelRegistryStore
    @State private var playback: PlaybackController
    @State private var appearance: ReaderAppearanceStore

    init() {
        let libraryStore = LibraryStore()
        let modelStore = ModelRegistryStore()
        let playbackController = PlaybackController(library: libraryStore, models: modelStore)
        let appearanceStore = ReaderAppearanceStore()
        modelStore.onWillInvalidateActiveModel = { [weak playbackController] _ in
            await playbackController?.unloadEngine()
        }
        modelStore.onNeuralEngineBecameReady = { [weak playbackController] _ in
            await playbackController?.markModelNeedsReloadIfIdle()
        }

        _library = State(initialValue: libraryStore)
        _models = State(initialValue: modelStore)
        _playback = State(initialValue: playbackController)
        _appearance = State(initialValue: appearanceStore)
    }

    var body: some Scene {
        WindowGroup {
            BookshelfView()
                .environment(library)
                .environment(models)
                .environment(playback)
                .environment(appearance)
        }
        #if os(macOS)
        Settings {
            SettingsView()
                .environment(models)
                .environment(playback)
                .frame(minWidth: 520, minHeight: 460)
        }
        #endif
    }
}
