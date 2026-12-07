import Testing
import AppKit
@testable import MacAmp

@MainActor
@Suite("Playlist reveal in Finder")
struct PlaylistFinderRevealTests {
    private let fKeyCode: UInt16 = 3

    private func keyEvent(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
        )!
    }

    private func track(_ url: URL) -> Track {
        Track(url: url, title: url.lastPathComponent, artist: "", duration: 0)
    }

    private func press(
        _ ui: PlaylistWindowInteractionState, flags: NSEvent.ModifierFlags, isPlaylistKey: Bool = true,
        reveal: (Set<Int>) -> Void
    ) -> NSEvent? {
        ui.handleKeyPress(
            event: keyEvent(keyCode: fKeyCode, flags: flags),
            isPlaylistKey: isPlaylistKey, playlistCount: 5, visibleTrackCount: 5,
            removeTracks: { _ in }, playTrackAt: { _ in }, revealInFinder: reveal
        )
    }

    @Test("Cmd+F reveals the selection and keeps it")
    func cmdF_revealsSelection() {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [1, 3]
        var revealed: Set<Int>?
        let result = press(ui, flags: .command) { revealed = $0 }
        #expect(result == nil)
        #expect(revealed == [1, 3])
        #expect(ui.selectedIndices == [1, 3])
    }

    @Test("Cmd+F with nothing selected is consumed without revealing")
    func cmdF_emptySelection() {
        let ui = PlaylistWindowInteractionState()
        var revealed = false
        let result = press(ui, flags: .command) { _ in revealed = true }
        #expect(result == nil)
        #expect(revealed == false)
    }

    @Test("F with other modifiers passes through", arguments: [
        NSEvent.ModifierFlags(), [.command, .shift], [.command, .option], [.control]
    ])
    func otherModifiers_passThrough(flags: NSEvent.ModifierFlags) {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [0]
        var revealed = false
        let result = press(ui, flags: flags) { _ in revealed = true }
        #expect(result != nil)
        #expect(revealed == false)
    }

    @Test("Cmd+F passes through when the playlist is not key")
    func notPlaylistKey_passesThrough() {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [0]
        var revealed = false
        let result = press(ui, flags: .command, isPlaylistKey: false) { _ in revealed = true }
        #expect(result != nil)
        #expect(revealed == false)
    }

    @Test("Reveals the selected existing local files once each, in playlist order")
    func reveal_filtersSelectedEntries() async throws {
        let a = URL(fileURLWithPath: "/music/one/a.mp3")
        let aAlias = URL(fileURLWithPath: "/music/one/../one/./a.mp3")
        let b = URL(fileURLWithPath: "/music/two/b.mp3")
        let unselected = URL(fileURLWithPath: "/music/two/c.mp3")
        let missing = URL(fileURLWithPath: "/music/one/missing.mp3")
        let stream = try #require(URL(string: "https://radio.example/stream"))
        let tracks = [track(b), track(stream), track(a), track(missing), track(aAlias), track(unselected)]
        var revealed: [[URL]] = []
        await PlaylistFinderReveal.reveal(
            in: tracks, indices: [0, 1, 2, 3, 4, 9],
            fileExists: { $0 != missing },
            activate: { revealed.append($0) }
        ).value
        #expect(revealed == [[b, a]])
    }

    @Test("Nothing to reveal leaves Finder untouched")
    func reveal_nothingToReveal() async throws {
        let stream = try #require(URL(string: "https://radio.example/stream"))
        let missing = URL(fileURLWithPath: "/music/missing.mp3")
        var activated = false
        await PlaylistFinderReveal.reveal(
            in: [track(stream), track(missing)], indices: [0, 1],
            fileExists: { _ in false },
            activate: { _ in activated = true }
        ).value
        #expect(activated == false)
    }
}
