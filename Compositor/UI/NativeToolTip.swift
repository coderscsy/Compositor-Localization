import AppKit
import SwiftUI

extension View {
    /// Displays a reliable, prompt native-styled AppKit tooltip on hover without relying on SwiftUI's
    /// `.help(...)`, which can fail to trigger on `.buttonStyle(.plain)`, custom `ButtonStyle`, or
    /// `ScrollView`-hosted controls on macOS.
    func nativeToolTip(_ text: String) -> some View {
        modifier(NativeToolTipModifier(text: text))
    }
}

private struct NativeToolTipModifier: ViewModifier {
    let text: String
    @State private var globalFrame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { newFrame in
                globalFrame = newFrame
            }
            .background(NativeToolTipBridge(text: text, globalFrame: globalFrame))
    }
}

private struct NativeToolTipBridge: NSViewRepresentable {
    let text: String
    let globalFrame: CGRect

    func makeNSView(context: Context) -> NativeToolTipNSView {
        let view = NativeToolTipNSView()
        view.tipText = text
        view.swiftUIGlobalFrame = globalFrame
        return view
    }

    func updateNSView(_ nsView: NativeToolTipNSView, context: Context) {
        nsView.tipText = text
        nsView.swiftUIGlobalFrame = globalFrame
    }
}

final class NativeToolTipNSView: NSView {
    var tipText: String = "" {
        didSet {
            if tipText != oldValue {
                NativeToolTipPresenter.shared.updateIfShowing(owner: self, text: tipText)
            }
        }
    }

    /// Exact frame reported by SwiftUI's `GeometryProxy.frame(in: .global)` (top-left origin in the root hosting view).
    var swiftUIGlobalFrame: CGRect = .zero

    private var tracking: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Never intercept clicks, drags, scrolls, or cursor updates meant for the button.
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installTrackingArea()
            NativeToolTipPresenter.shared.register(self)
        } else {
            NativeToolTipPresenter.shared.unregister(self)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea()
    }

    private func installTrackingArea() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !tipText.isEmpty else { return }
        NativeToolTipPresenter.shared.schedule(for: self, text: tipText)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        NativeToolTipPresenter.shared.cancel(for: self)
    }

    /// Screen rectangle currently visible (clipped by any enclosing ScrollView and window bounds).
    var visibleScreenRect: NSRect? {
        guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor else { return nil }
        guard swiftUIGlobalFrame.width > 1, swiftUIGlobalFrame.height > 1 else { return nil }
        let g = swiftUIGlobalFrame
        // SwiftUI `.global` has origin at the top-left of `window.frame` (y downward);
        // AppKit window coordinates have origin at the bottom-left of `window.frame` (y upward).
        var inWindow = NSRect(
            x: g.minX,
            y: window.frame.height - g.maxY,
            width: g.width,
            height: g.height
        )
        inWindow = inWindow.intersection(NSRect(origin: .zero, size: window.frame.size))
        if let clipView = enclosingScrollView?.contentView {
            let clipInWindow = clipView.convert(clipView.bounds, to: nil)
            inWindow = inWindow.intersection(clipInWindow)
        }
        guard !inWindow.isNull, inWindow.width > 1, inWindow.height > 1 else { return nil }
        return window.convertToScreen(inWindow)
    }

    deinit {
        MainActor.assumeIsolated {
            NativeToolTipPresenter.shared.unregister(self)
        }
    }
}

@MainActor
final class NativeToolTipPresenter {
    static let shared = NativeToolTipPresenter()

    private(set) var currentText: String?
    private weak var activeOwner: NativeToolTipNSView?
    private weak var pendingOwner: NativeToolTipNSView?
    private var pendingTask: Task<Void, Never>?
    private var lastHideTime: ContinuousClock.Instant?
    private let registered = NSHashTable<NativeToolTipNSView>.weakObjects()
    private var pointerMonitor: Any?
    private var dismissMonitor: Any?
    private var resignObserver: Any?

    private lazy var panel: NSPanel = {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 26),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.level = .statusBar
        p.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        p.hidesOnDeactivate = true
        p.contentView = backgroundView
        return p
    }()

    private lazy var backgroundView: NSVisualEffectView = {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 6
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 0.5
        view.addSubview(label)
        return view
    }()

    private lazy var label: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = NSFont.toolTipsFont(ofSize: 12)
        field.textColor = .labelColor
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 4
        field.preferredMaxLayoutWidth = 300
        return field
    }()

    private init() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    var isVisible: Bool { panel.isVisible }

    func register(_ view: NativeToolTipNSView) {
        registered.add(view)
        installPointerMonitorIfNeeded()
    }

    func unregister(_ view: NativeToolTipNSView) {
        registered.remove(view)
        cancel(for: view)
    }

    /// Finds the topmost registered tooltip target whose visible screen rect contains `screenPoint`.
    func hitTarget(at screenPoint: NSPoint, in targetWindow: NSWindow? = nil) -> NativeToolTipNSView? {
        let window = targetWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        guard let window, window.isVisible else { return nil }
        var best: NativeToolTipNSView?
        var bestArea = CGFloat.greatestFiniteMagnitude
        for view in registered.allObjects {
            guard view.window === window, !view.tipText.isEmpty,
                  let rect = view.visibleScreenRect, rect.contains(screenPoint) else { continue }
            let area = rect.width * rect.height
            if area < bestArea {
                bestArea = area
                best = view
            }
        }
        return best
    }

    func handlePointerMoved(at screenPoint: NSPoint, in window: NSWindow? = nil) {
        guard NSEvent.pressedMouseButtons == 0 else { hide(); return }
        if let hit = hitTarget(at: screenPoint, in: window) {
            if activeOwner === hit, isVisible { return }
            if pendingOwner === hit { return }
            schedule(for: hit, text: hit.tipText)
        } else {
            if activeOwner != nil || pendingOwner != nil { hide() }
        }
    }

    func schedule(for owner: NativeToolTipNSView, text: String) {
        guard !text.isEmpty else { return }
        if activeOwner === owner, isVisible, currentText == text { return }
        pendingTask?.cancel()
        pendingOwner = owner

        // Fast scrub delay when gliding across adjacent tool buttons.
        let fast = isVisible || (lastHideTime.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false)
        let delay: Duration = fast ? .milliseconds(120) : .milliseconds(350)

        installDismissMonitorIfNeeded()
        pendingTask = Task { [weak self, weak owner] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let owner, self.pendingOwner === owner else { return }
            guard let screenRect = owner.visibleScreenRect else { return }
            guard screenRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) else { return }
            self.present(for: owner, text: owner.tipText)
        }
    }

    func updateIfShowing(owner: NativeToolTipNSView, text: String) {
        if activeOwner === owner, isVisible {
            if text.isEmpty { hide() } else { present(for: owner, text: text) }
        }
    }

    func cancel(for owner: NativeToolTipNSView) {
        if pendingOwner === owner {
            pendingTask?.cancel()
            pendingTask = nil
            pendingOwner = nil
        }
        if activeOwner === owner {
            hide()
        }
    }

    func present(for owner: NativeToolTipNSView, text: String) {
        guard !text.isEmpty, let window = owner.window else { return }
        activeOwner = owner
        currentText = text
        panel.appearance = owner.effectiveAppearance
        backgroundView.layer?.borderColor = NSColor.separatorColor.cgColor

        label.stringValue = text
        let maxTextWidth: CGFloat = 300
        let measured = label.sizeThatFits(NSSize(width: maxTextWidth, height: 200))
        let padX: CGFloat = 9
        let padY: CGFloat = 5
        let width = ceil(measured.width) + padX * 2
        let height = ceil(measured.height) + padY * 2

        label.frame = NSRect(x: padX, y: padY, width: ceil(measured.width), height: ceil(measured.height))
        backgroundView.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let anchor = owner.visibleScreenRect ?? window.convertToScreen(owner.convert(owner.bounds, to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = anchor.midX - width / 2
        x = max(screen.minX + 6, min(x, screen.maxX - width - 6))
        var y = anchor.minY - height - 6
        if y < screen.minY + 6 {
            y = min(screen.maxY - height - 6, anchor.maxY + 6)
        }

        panel.setFrame(NSRect(x: round(x), y: round(y), width: width, height: height), display: true)
        installDismissMonitorIfNeeded()
        panel.orderFrontRegardless()
    }

    func hide() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingOwner = nil
        if panel.isVisible {
            panel.orderOut(nil)
            lastHideTime = .now
        }
        activeOwner = nil
        currentText = nil
        removeDismissMonitor()
    }

    private func installPointerMonitorIfNeeded() {
        guard pointerMonitor == nil else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, NSApp.isActive else { return }
                self.handlePointerMoved(at: NSEvent.mouseLocation, in: event.window)
            }
            return event
        }
    }

    private func installDismissMonitorIfNeeded() {
        guard dismissMonitor == nil else { return }
        dismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.hide() }
            return event
        }
    }

    private func removeDismissMonitor() {
        if let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
    }
}
