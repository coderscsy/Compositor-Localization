import AppKit
import SwiftUI
import Testing
@testable import Compositor

@MainActor
struct NativeToolTipAndShortcutTests {
    private func hostedTipViews<V: View>(in rootView: V, size: CGSize) -> (NSWindow, [NativeToolTipNSView]) {
        let host = NSHostingView(rootView: rootView)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        var found: [NativeToolTipNSView] = []
        func walk(_ view: NSView) {
            if let tip = view as? NativeToolTipNSView { found.append(tip) }
            for sub in view.subviews { walk(sub) }
        }
        walk(host)
        return (window, found)
    }

    @Test func toolRailAndColorPaletteMountReliableTooltipsWithShortcuts() throws {
        let session = EditorSession()
        session.createDocument(width: 200, height: 200)
        let (window, tips) = hostedTipViews(in: ToolRailStack(session: session, columns: 1), size: CGSize(width: 80, height: 960))
        defer { NativeToolTipPresenter.shared.hide(); window.orderOut(nil) }

        // 17 tools + 4 palette buttons (background, foreground, reset D, swap X).
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(tips.count == 21)
        for tip in tips {
            #expect(!tip.tipText.isEmpty)
            #expect(tip.bounds.width > 0 && tip.bounds.height > 0)
            #expect(tip.hitTest(NSPoint(x: tip.bounds.midX, y: tip.bounds.midY)) == nil)
            #expect(!tip.trackingAreas.isEmpty)
            let rect = try #require(tip.visibleScreenRect, "Missing screen rect for \(tip.tipText)")
            let hit = NativeToolTipPresenter.shared.hitTarget(at: NSPoint(x: rect.midX, y: rect.midY), in: window)
            #expect(hit === tip, "ToolRail overlap: tip=\(tip.tipText) rect=\(rect) hit=\(hit?.tipText ?? "nil") hitRect=\(hit?.visibleScreenRect ?? .zero)")
        }
        let allTexts = tips.map(\.tipText)
        for key in ["(V)", "(M)", "(L)", "(W)", "(C)", "(B)", "(J)", "(S)", "(R)", "(O)", "(G)", "(P)", "(U)", "(T)", "(I)", "(H)", "(Z)", "(D)", "(X)"] {
            #expect(allTexts.contains { $0.contains(key) || $0.contains("（\(key.dropFirst().dropLast())）") },
                    "Missing shortcut hint \(key) in tool rail / palette tooltips")
        }

        // Presenting and hiding updates presenter state cleanly.
        let first = try #require(tips.first)
        NativeToolTipPresenter.shared.present(for: first, text: first.tipText)
        #expect(NativeToolTipPresenter.shared.isVisible)
        #expect(NativeToolTipPresenter.shared.currentText == first.tipText)
        NativeToolTipPresenter.shared.hide()
        #expect(!NativeToolTipPresenter.shared.isVisible)
        #expect(NativeToolTipPresenter.shared.currentText == nil)
    }

    @Test func selectionModifyPillProvidesFiveDistinctTooltipsWhenDisabledAndEnabled() {
        let session = EditorSession()
        session.createDocument(width: 200, height: 200)
        session.selectTool(.wand)

        // Even with no active selection (buttons disabled), all 5 modify tooltips mount cleanly.
        let (winDisabled, tipsDisabled) = hostedTipViews(in: LassoControls(session: session), size: CGSize(width: 900, height: 48))
        defer { winDisabled.orderOut(nil) }
        #expect(tipsDisabled.count == 5)
        #expect(Set(tipsDisabled.map(\.tipText)).count == 5)
        for tip in tipsDisabled {
            #expect(tip.bounds.width > 0 && tip.bounds.height > 0)
            #expect(!tip.trackingAreas.isEmpty)
        }

        // With an active selection, all 5 remain distinct and active, and pointer hit-testing resolves each one.
        session.setSelection(DocumentSelection(path: CGPath(rect: CGRect(x: 20, y: 20, width: 80, height: 80), transform: nil)), name: "Box")
        let (winEnabled, tipsEnabled) = hostedTipViews(in: LassoControls(session: session), size: CGSize(width: 1500, height: 48))
        winEnabled.orderBack(nil)
        winEnabled.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        defer { NativeToolTipPresenter.shared.hide(); winEnabled.orderOut(nil) }
        #expect(tipsEnabled.count == 5)
        #expect(Set(tipsEnabled.map(\.tipText)).count == 5)
        let rects = tipsEnabled.map { "\($0.tipText): screen=\($0.visibleScreenRect ?? .zero) global=\($0.swiftUIGlobalFrame)" }
        for tip in tipsEnabled {
            let rect = tip.visibleScreenRect
            #expect(rect != nil, "rects=\(rects)")
            if let rect {
                let hit = NativeToolTipPresenter.shared.hitTarget(at: NSPoint(x: rect.midX, y: rect.midY), in: winEnabled)
                #expect(hit === tip, "details=\(rects)")
            }
        }
    }

    @Test func paletteSwapAndResetShortcutsRespondToCharacterAndPhysicalKeyCode() throws {
        let session = EditorSession()
        session.createDocument(width: 100, height: 100)
        let red = PaletteColor(red: 1, green: 0, blue: 0)
        let blue = PaletteColor(red: 0, green: 0, blue: 1)
        session.setPaletteColor(red, background: false)
        session.setPaletteColor(blue, background: true)

        let canvas = CanvasView(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = canvas

        // Simulate X pressed under an IME / non-ASCII layout using physical keyCode 7.
        let swapEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "×", charactersIgnoringModifiers: "×", isARepeat: false, keyCode: 7
        ))
        canvas.keyDown(with: swapEvent)
        #expect(session.foregroundColor == blue)
        #expect(session.backgroundColor == red)

        // Simulate D pressed using physical keyCode 2.
        let resetEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "∂", charactersIgnoringModifiers: "∂", isARepeat: false, keyCode: 2
        ))
        canvas.keyDown(with: resetEvent)
        #expect(session.foregroundColor == .black)
        #expect(session.backgroundColor == .white)
    }

    @Test func simplifiedChineseBundleTranslatesPreviouslyUntranslatedToolHints() throws {
        let zhPath = try #require(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
        let zhBundle = try #require(Bundle(path: zhPath))
        let requiredKeys = [
            "Brush blend mode",
            "Expand the selection by this many pixels",
            "Contract the selection by this many pixels",
            "Feather the selection by this many pixels",
            "Border the selection by this many pixels",
            "Smooth the selection by this many pixels",
            "Swap foreground and background (X)",
            "Reset colors to black and white (D)",
            "Sponge Mode",
            "Same for all",
            "Zoom in",
            "Zoom out",
            "Liquify pushes pixels · Blur softens · Smudge drags color · Sharpen crisps edges",
            "Dodge lightens · Burn darkens · Sponge shifts saturation (Tab)",
        ]
        for key in requiredKeys {
            let localized = zhBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
            #expect(localized != "__MISSING__", "Missing zh-Hans entry for \(key)")
            #expect(localized != key, "Untranslated English fallback in zh-Hans for \(key)")
        }
    }
}
