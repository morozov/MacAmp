import AppKit

/// The context menu for playlist entries. Each command acts on the selection
/// when chosen. Commands without an implementation stay disabled.
@MainActor
enum PlaylistEntryMenu {
    struct Actions {
        var play: () -> Void
        var remove: () -> Void
        var crop: () -> Void
        var fileInfo: () -> Void
        var playlistEntry: () -> Void
        var exploreFolder: () -> Void
    }

    static let ratingTitles = ["*****", "****", "***", "**", "*", "No rating"]

    static func make(_ actions: Actions) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(command("Play item(s)", action: actions.play))
        menu.addItem(.separator())
        menu.addItem(command("Remove item(s)", key: backspace, action: actions.remove))
        menu.addItem(command("Crop files", key: backspace, modifiers: .command, action: actions.crop))
        menu.addItem(.separator())
        menu.addItem(unavailable("Edit metadata for selection..."))
        menu.addItem(command("View file info...", action: actions.fileInfo))
        menu.addItem(command("Playlist entry", action: actions.playlistEntry))
        menu.addItem(unavailable("Bookmark item(s)"))
        menu.addItem(.separator())
        let rate = unavailable("Rate items")
        rate.submenu = NSMenu()
        rate.submenu?.autoenablesItems = false
        for title in ratingTitles { rate.submenu?.addItem(unavailable(title)) }
        menu.addItem(rate)
        menu.addItem(.separator())
        menu.addItem(command("Explore item(s) folder", key: "f", modifiers: .command, action: actions.exploreFolder))
        return menu
    }

    private static let backspace = "\u{8}"

    private static func command(
        _ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [], action: @escaping () -> Void
    ) -> NSMenuItem {
        MenuItemFactory.createMenuItem(title: title, keyEquivalent: key, modifiers: modifiers, action: action)
    }

    private static func unavailable(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}
