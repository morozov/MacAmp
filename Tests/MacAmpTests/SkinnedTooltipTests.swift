import AppKit
import SwiftUI
import Testing
@testable import MacAmp

@MainActor
@Suite("Skinned tooltip propagation")
struct SkinnedTooltipTests {
    @Test("Titlebar help stays on the existing native drag owner",
          arguments: [WindowKind.main, .equalizer, .playlist, .video, .milkdrop])
    func titlebarOwner(_ kind: WindowKind) throws {
        let view = TitlebarDragCaptureNSView(windowKind: kind)
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 14)
        #expect(view.windowKind == kind)
        #expect(view.hitTest(NSPoint(x: 5, y: 5)) === view)
        #expect(!(try #require(view.toolTip)).isEmpty)
        #expect(view.initialMouseLocation == .zero)
        #expect(!view.isDragging)
        #expect(view.window == nil)
        #expect(view.subviews.isEmpty)
    }

    @Test("Spectrum updates preserve its native owner and providers while replacing help")
    func spectrumUpdates() {
        let view = SpectrumAnalyzerNSView(frame: NSRect(x: 0, y: 0, width: 76, height: 16))
        let firstHelp = "Choose another mode"
        let first = SpectrumAnalyzerLayer(colors: [.red], bands: { [1, 2] }, isRendering: { true }, help: firstHelp)
        first.configure(view)
        #expect(view.toolTip == firstHelp)
        #expect(view.bandsProvider?() == [1, 2])
        #expect(view.isRenderingProvider?() == true)
        let colors = view.colors
        let owner = view.hitTest(NSPoint(x: 5, y: 5))

        let nextHelp = "Choose a different mode"
        let next = SpectrumAnalyzerLayer(colors: [.red], bands: { [3] }, isRendering: { false }, help: nextHelp)
        next.configure(view)
        #expect(view.toolTip == nextHelp)
        #expect(view.bandsProvider?() == [3])
        #expect(view.isRenderingProvider?() == false)
        #expect(view.colors == colors)
        #expect(view.hitTest(NSPoint(x: 5, y: 5)) === owner)
        #expect(view.window == nil)
        #expect(view.subviews.isEmpty)
    }
}
