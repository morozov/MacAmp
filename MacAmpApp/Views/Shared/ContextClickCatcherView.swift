import SwiftUI
import AppKit

/// Reports right-clicks and Control-clicks to `onContextClick`. Every other
/// event passes through to the views behind it.
final class ContextClickCatcherNSView: NSView {
    var onContextClick: ((_ event: NSEvent, _ view: NSView) -> Void)?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent, Self.isContextClick(event) else { return nil }
        return super.hitTest(point)
    }

    static func isContextClick(_ event: NSEvent) -> Bool {
        event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
    }

    override func mouseDown(with event: NSEvent) {
        onContextClick?(event, self)
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextClick?(event, self)
    }
}

struct ContextClickCatcherView: NSViewRepresentable {
    let onContextClick: (_ event: NSEvent, _ view: NSView) -> Void

    func makeNSView(context: Context) -> ContextClickCatcherNSView {
        let view = ContextClickCatcherNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: ContextClickCatcherNSView, context: Context) {
        nsView.onContextClick = onContextClick
    }
}
