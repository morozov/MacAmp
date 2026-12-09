import SwiftUI
import AppKit

@main
struct MacAmpApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var skinManager: SkinManager
    @State private var audioPlayer: AudioPlayer
    @State private var settings: AppSettings
    @State private var radioLibrary: RadioStationLibrary
    @State private var streamPlayer: StreamPlayer
    @State private var playbackCoordinator: PlaybackCoordinator
    @State private var windowFocusState: WindowFocusState
    @State private var windowCoordinator: WindowCoordinator
    @State private var playlistStateStore: PlaylistStateStore
    @State private var userActionDispatcher: UserActionDispatcher
    @State private var mediaRemoteController: MediaRemoteController
    @State private var listenBrainzScrobbler: ListenBrainzScrobbler

    init() {
        let skinManager = SkinManager()
        let audioPlayer = AudioPlayer()
        let settings = AppSettings.instance()
        let radioLibrary = RadioStationLibrary()
        let streamPlayer = StreamPlayer()
        let playbackCoordinator = PlaybackCoordinator(audioPlayer: audioPlayer, streamPlayer: streamPlayer)

        // Spec 005: restore the persisted playlist + current-track marker
        // before the playlist window has a chance to render. The store itself
        // is constructed AFTER population so its observation loop doesn't
        // fire a redundant save during restore.
        if !UITestSupport.isActive, let snapshot = PlaylistStateStore.restoreSnapshot() {
            audioPlayer.addEntries(snapshot.entries)
            if let idx = snapshot.currentIndex,
               audioPlayer.playlist.indices.contains(idx) {
                playbackCoordinator.selectTrack(audioPlayer.playlist[idx])
            }
        }

        if UITestSupport.seedPlaylistCount > 0 {
            audioPlayer.addEntries((1...UITestSupport.seedPlaylistCount).map {
                M3UEntry(url: URL(fileURLWithPath: "/tmp/macamp-uitest-\($0).mp3"), title: "UITest Track \($0)")
            })
        }

        let playlistStateStore = PlaylistStateStore(
            audioPlayer: audioPlayer,
            playbackCoordinator: playbackCoordinator
        )

        // Spec 005: flush any pending debounced save before the process exits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                playlistStateStore.flushSynchronously()
            }
        }

        let userActionDispatcher = UserActionDispatcher(
            audioPlayer: audioPlayer,
            playbackCoordinator: playbackCoordinator,
            settings: settings,
            presentOpenPanel: { [audioPlayer, playbackCoordinator] in
                PlaylistWindowActions.shared.presentAddFilesPanel(
                    audioPlayer: audioPlayer,
                    playbackCoordinator: playbackCoordinator
                )
            }
        )
        let mediaRemoteController = MediaRemoteController(dispatcher: userActionDispatcher)
        let listenBrainzScrobbler = ListenBrainzScrobbler.live(defaults: UITestSupport.defaults)
        listenBrainzScrobbler.startSampling(playbackCoordinator)

        _skinManager = State(initialValue: skinManager)
        _audioPlayer = State(initialValue: audioPlayer)
        _settings = State(initialValue: settings)
        _radioLibrary = State(initialValue: radioLibrary)
        _streamPlayer = State(initialValue: streamPlayer)
        _playbackCoordinator = State(initialValue: playbackCoordinator)
        _playlistStateStore = State(initialValue: playlistStateStore)
        _userActionDispatcher = State(initialValue: userActionDispatcher)
        _mediaRemoteController = State(initialValue: mediaRemoteController)
        _listenBrainzScrobbler = State(initialValue: listenBrainzScrobbler)

        // CRITICAL FIX #1: Skin auto-loading (from UnifiedDockView.ensureSkin)
        // Load initial skin before creating windows
        if skinManager.currentSkin == nil {
            skinManager.loadInitialSkin()
        }

        // Create window focus state for all windows
        let windowFocusState = WindowFocusState()
        _windowFocusState = State(initialValue: windowFocusState)

        // Initialize WindowCoordinator (creates separate NSWindows for Main, EQ, Playlist, etc.)
        let coordinator = WindowCoordinator(
            skinManager: skinManager,
            audioPlayer: audioPlayer,
            settings: settings,
            radioLibrary: radioLibrary,
            playbackCoordinator: playbackCoordinator,
            windowFocusState: windowFocusState,
            userActionDispatcher: userActionDispatcher
        )
        WindowCoordinator.shared = coordinator
        _windowCoordinator = State(initialValue: coordinator)
        WindowCoordinatorBox.shared.value = coordinator
        // Route files opened from Finder ("Open With", double-click, drag onto
        // the app icon) once collaborators exist; cold-launch opens that arrived
        // earlier are flushed here.
        FileOpenRouter.shared.configure(
            audioPlayer: audioPlayer,
            playbackCoordinator: playbackCoordinator,
            skinManager: skinManager
        )
    }

    var body: some Scene {
        // Main windows are NSWindows created by WindowCoordinator

        // ARCHITECTURAL FIX: Provide a "main" SwiftUI Window scene
        // This satisfies SwiftUI's requirement for at least one main scene
        // The actual UI is in NSWindows created by WindowCoordinator
        WindowGroup(id: "main-placeholder") {
            EmptyView()
                .frame(width: 0, height: 0)
                .hidden()
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultSize(width: 0, height: 0)
        .windowResizability(.contentSize)

        Settings {
            ListenBrainzSettingsView(scrobbler: listenBrainzScrobbler)
        }
        // Commands are defined once here and apply to all window groups
        .commands {
            AppCommands(
                windowCoordinator: windowCoordinator,
                audioPlayer: audioPlayer,
                settings: settings,
                dispatcher: userActionDispatcher
            )
            SkinsCommands(skinManager: skinManager)
        }
    }
}
