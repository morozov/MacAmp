import Testing
import AppKit
@testable import MacAmp

@MainActor
@Suite("Playlist entry context menu")
struct PlaylistEntryMenuTests {
    private struct Shape: Equatable {
        let title: String
        let enabled: Bool
        let key: String
        let modifiers: NSEvent.ModifierFlags
    }

    private func shape(_ menu: NSMenu) -> [Shape] {
        menu.items.map { item in
            item.isSeparatorItem
                ? Shape(title: "-", enabled: false, key: "", modifiers: [])
                : Shape(title: item.title, enabled: item.isEnabled, key: item.keyEquivalent,
                        modifiers: item.keyEquivalent.isEmpty ? [] : item.keyEquivalentModifierMask)
        }
    }

    private func recordingMenu() -> (NSMenu, () -> [String]) {
        var calls: [String] = []
        let menu = PlaylistEntryMenu.make(PlaylistEntryMenu.Actions(
            play: { calls.append("play") }, remove: { calls.append("remove") },
            crop: { calls.append("crop") }, fileInfo: { calls.append("fileInfo") },
            playlistEntry: { calls.append("playlistEntry") }, exploreFolder: { calls.append("explore") }
        ))
        return (menu, { calls })
    }

    private func tracks(_ count: Int) -> [Track] {
        (0..<count).map {
            Track(url: URL(fileURLWithPath: "/entry-\($0).wav"), title: "Track \($0)", artist: "", duration: 10)
        }
    }

    @Test("Lists the entry commands in order, enabling the implemented ones")
    func menuShape() {
        let (menu, _) = recordingMenu()
        #expect(menu.autoenablesItems == false)
        #expect(shape(menu) == [
            Shape(title: "Play item(s)", enabled: true, key: "", modifiers: []),
            Shape(title: "-", enabled: false, key: "", modifiers: []),
            Shape(title: "Remove item(s)", enabled: true, key: "\u{8}", modifiers: []),
            Shape(title: "Crop files", enabled: true, key: "\u{8}", modifiers: .command),
            Shape(title: "-", enabled: false, key: "", modifiers: []),
            Shape(title: "Edit metadata for selection...", enabled: false, key: "", modifiers: []),
            Shape(title: "View file info...", enabled: true, key: "", modifiers: []),
            Shape(title: "Playlist entry", enabled: true, key: "", modifiers: []),
            Shape(title: "Bookmark item(s)", enabled: false, key: "", modifiers: []),
            Shape(title: "-", enabled: false, key: "", modifiers: []),
            Shape(title: "Rate items", enabled: false, key: "", modifiers: []),
            Shape(title: "-", enabled: false, key: "", modifiers: []),
            Shape(title: "Explore item(s) folder", enabled: true, key: "f", modifiers: .command),
        ])
    }

    @Test("Rate items lists every rating, all disabled")
    func ratingSubmenu() throws {
        let (menu, _) = recordingMenu()
        let submenu = try #require(menu.item(withTitle: "Rate items")?.submenu)
        #expect(submenu.items.map(\.title) == ["*****", "****", "***", "**", "*", "No rating"])
        #expect(submenu.items.allSatisfy { !$0.isEnabled })
    }

    @Test("Each enabled item runs its own command")
    func itemsRunTheirCommands() throws {
        let (menu, calls) = recordingMenu()
        for item in menu.items where item.isEnabled {
            try #require(item.target as? MenuActionTarget).execute()
        }
        #expect(calls() == ["play", "remove", "crop", "fileInfo", "playlistEntry", "explore"])
    }

    @Test("Disabled items and ratings have no command")
    func disabledItemsHaveNoCommand() {
        let (menu, _) = recordingMenu()
        let rated = menu.item(withTitle: "Rate items")?.submenu?.items ?? []
        for item in menu.items + rated where !item.isSeparatorItem && !item.isEnabled && !item.hasSubmenu {
            #expect(item.target == nil)
        }
    }

    @Test("Play item(s) plays the first selected entry")
    func playStartsFirstSelected() {
        let player = AudioPlayer()
        let rows = tracks(4)
        rows.forEach(player.playlistController.addTrack)
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [3, 1]
        var played: [UUID] = []
        let actions = PlaylistMenuPresenter.makeEntryMenuActions(
            audioPlayer: player, interactionState: ui, play: { played.append($0.id) }
        )
        actions.play()
        #expect(played == [rows[1].id])

        ui.selectedIndices = []
        actions.play()
        #expect(played == [rows[1].id])
    }

    @Test("Explore item(s) folder reveals the selection at invocation")
    func exploreRevealsSelection() {
        let player = AudioPlayer()
        let rows = tracks(3)
        rows.forEach(player.playlistController.addTrack)
        let ui = PlaylistWindowInteractionState()
        var revealed: [([UUID], Set<Int>)] = []
        let actions = PlaylistMenuPresenter.makeEntryMenuActions(
            audioPlayer: player, interactionState: ui, play: { _ in },
            reveal: { revealed.append(($0.map(\.id), $1)) }
        )
        ui.selectedIndices = [0, 2]
        actions.exploreFolder()
        #expect(revealed.count == 1)
        #expect(revealed.first?.0 == rows.map(\.id))
        #expect(revealed.first?.1 == [0, 2])
    }

    @Test("Remove item(s) and Crop files act on the selection")
    func removeAndCrop() {
        let player = AudioPlayer()
        let rows = tracks(4)
        rows.forEach(player.playlistController.addTrack)
        let ui = PlaylistWindowInteractionState()
        let actions = PlaylistMenuPresenter.makeEntryMenuActions(audioPlayer: player, interactionState: ui, play: { _ in })

        ui.selectedIndices = [0]
        actions.remove()
        #expect(player.playlist.map(\.id) == rows.dropFirst().map(\.id))

        ui.selectedIndices = [1]
        actions.crop()
        #expect(player.playlist.map(\.id) == [rows[2].id])
    }

    // MARK: - Context-click selection

    @Test("A context click on an unselected row selects only that row")
    func contextClickUnselectedRow() {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [0, 1]
        ui.cursorIndex = 1
        ui.anchorIndex = 0
        ui.contextClick(index: 3, toggles: false)
        #expect(ui.selectedIndices == [3])
        #expect(ui.cursorIndex == 1)
        #expect(ui.anchorIndex == 0)
    }

    @Test("A context click on a selected row keeps the selection")
    func contextClickSelectedRow() {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [0, 2]
        ui.contextClick(index: 2, toggles: false)
        #expect(ui.selectedIndices == [0, 2])
    }

    @Test("A Command context click toggles the row and keeps the rest")
    func commandContextClickToggles() {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [0, 2]
        ui.contextClick(index: 2, toggles: true)
        #expect(ui.selectedIndices == [0])
        ui.contextClick(index: 3, toggles: true)
        #expect(ui.selectedIndices == [0, 3])
    }

    @Test("A context click below the rows clears the selection unless it toggles")
    func contextClickBelowRows() {
        let ui = PlaylistWindowInteractionState()
        ui.selectedIndices = [1]
        ui.contextClick(index: nil, toggles: true)
        #expect(ui.selectedIndices == [1])
        ui.contextClick(index: nil, toggles: false)
        #expect(ui.selectedIndices.isEmpty)
    }

    // MARK: - Event routing

    private func mouseEvent(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
    }

    @Test("A row reports right-clicks and Control-clicks as context clicks, not presses")
    func rowRoutesContextClicks() {
        let view = ClickCatcherNSView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        var presses = 0
        var contextClicks = 0
        view.onSingleClick = { _, _ in presses += 1 }
        view.onContextClick = { _, _ in contextClicks += 1 }
        view.rightMouseDown(with: mouseEvent(.rightMouseDown))
        view.mouseDown(with: mouseEvent(.leftMouseDown, flags: .control))
        #expect(contextClicks == 2)
        #expect(presses == 0)
        view.mouseDown(with: mouseEvent(.leftMouseDown))
        #expect(presses == 1)
        #expect(contextClicks == 2)
    }

    @Test("The list area claims only context clicks")
    func listAreaClaimsContextClicks() {
        #expect(ContextClickCatcherNSView.isContextClick(mouseEvent(.rightMouseDown)))
        #expect(ContextClickCatcherNSView.isContextClick(mouseEvent(.leftMouseDown, flags: .control)))
        #expect(!ContextClickCatcherNSView.isContextClick(mouseEvent(.leftMouseDown)))
        #expect(!ContextClickCatcherNSView.isContextClick(mouseEvent(.leftMouseDown, flags: .command)))
        #expect(!ContextClickCatcherNSView.isContextClick(mouseEvent(.otherMouseDown)))
    }
}
