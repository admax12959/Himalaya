import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Configures native macOS full-size unified compact toolbar chrome once per `NSWindow`,
/// synchronizes `NSWindow.appearance` and `NSWindow.backgroundColor` with the active theme,
/// and tracks full-screen transitions so traffic-light clearance collapses cleanly in full screen.
///
/// Key invariants:
/// - Mounts an empty `NSToolbar` with `.unifiedCompact` so macOS centers traffic lights inside the 40pt top chrome band.
/// - Disables `window.isMovableByWindowBackground` so cards, scroll views, inputs, and buttons are never hijacked by window drag.
/// - Explicitly resets `window.appearance` and `window.backgroundColor` on appearance changes so switching `.dark -> .system/.light`
///   never leaves stale dark window backing behind SwiftUI layers.
public struct WindowChromeConfigurator: NSViewRepresentable {
    @Binding public var isFullScreen: Bool
    public let appearance: AppAppearance
    public let isDark: Bool

    public static let toolbarIdentifier = NSToolbar.Identifier("HimalayaUnifiedToolbar")

    public init(
        isFullScreen: Binding<Bool>,
        appearance: AppAppearance = .system,
        isDark: Bool = false
    ) {
        self._isFullScreen = isFullScreen
        self.appearance = appearance
        self.isDark = isDark
    }

    public func makeNSView(context: Context) -> NSView {
        let view = WindowChromeObserverView()
        view.updateAppearance(appearance, isDark: isDark)
        view.onFullScreenChanged = { [weak coordinator = context.coordinator] fullScreen in
            coordinator?.updateFullScreen(fullScreen)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isFullScreenBinding = $isFullScreen
        if let observerView = nsView as? WindowChromeObserverView {
            observerView.updateAppearance(appearance, isDark: isDark)
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(isFullScreenBinding: $isFullScreen)
    }

    /// Authoritative window chrome configuration shared between production scenes and `--gui-smoke`.
    @MainActor
    public static func configure(window: NSWindow) {
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false

        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: toolbarIdentifier)
            toolbar.showsBaselineSeparator = false
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
        } else {
            window.toolbar?.showsBaselineSeparator = false
        }
        window.toolbarStyle = .unifiedCompact
    }

    /// Authoritative `NSWindow` appearance & opaque background synchronization shared between production scenes and `--gui-smoke`.
    @MainActor
    public static func syncAppearance(
        window: NSWindow,
        appearance: AppAppearance,
        isDark: Bool
    ) {
        switch appearance {
        case .system:
            window.appearance = nil
            window.backgroundColor = NSColor(name: nil) { effectiveAppearance in
                let isDarkEffective = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return NSColor(HimalayaColor.canvas(isDarkEffective))
            }
        case .light:
            window.appearance = NSAppearance(named: .aqua)
            window.backgroundColor = NSColor(HimalayaColor.canvas(false))
        case .dark:
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(HimalayaColor.canvas(true))
        }
    }

    @MainActor
    public final class Coordinator {
        var isFullScreenBinding: Binding<Bool>

        init(isFullScreenBinding: Binding<Bool>) {
            self.isFullScreenBinding = isFullScreenBinding
        }

        func updateFullScreen(_ fullScreen: Bool) {
            guard isFullScreenBinding.wrappedValue != fullScreen else { return }
            isFullScreenBinding.wrappedValue = fullScreen
        }
    }
}

private struct WindowAppearanceSyncState: Equatable {
    let appearance: AppAppearance
    let isDark: Bool
}

private final class WindowChromeObserverView: NSView {
    private weak var configuredWindow: NSWindow?
    private var desiredState = WindowAppearanceSyncState(appearance: .system, isDark: false)
    private var lastSyncedState: WindowAppearanceSyncState?
    var onFullScreenChanged: ((Bool) -> Void)?

    func updateAppearance(_ appearance: AppAppearance, isDark: Bool) {
        desiredState = WindowAppearanceSyncState(appearance: appearance, isDark: isDark)
        guard let window = configuredWindow ?? self.window else { return }
        syncAppearanceIfNeeded(for: window)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== configuredWindow {
            NotificationCenter.default.removeObserver(self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            configuredWindow = nil
            lastSyncedState = nil
            return
        }
        guard configuredWindow !== window else {
            syncAppearanceIfNeeded(for: window)
            return
        }

        configuredWindow = window
        lastSyncedState = nil
        WindowChromeConfigurator.configure(window: window)
        syncAppearanceIfNeeded(for: window)
        registerFullScreenObservers(for: window)
        syncFullScreenState(for: window)
    }

    private func syncAppearanceIfNeeded(for window: NSWindow) {
        guard lastSyncedState != desiredState else { return }
        lastSyncedState = desiredState
        WindowChromeConfigurator.syncAppearance(
            window: window,
            appearance: desiredState.appearance,
            isDark: desiredState.isDark
        )
    }

    private func registerFullScreenObservers(for window: NSWindow) {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleWillEnterFullScreen(_:)),
            name: NSWindow.willEnterFullScreenNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleDidEnterFullScreen(_:)),
            name: NSWindow.didEnterFullScreenNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleWillExitFullScreen(_:)),
            name: NSWindow.willExitFullScreenNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleDidExitFullScreen(_:)),
            name: NSWindow.didExitFullScreenNotification,
            object: window
        )
    }

    private func syncFullScreenState(for window: NSWindow) {
        let fullScreen = window.styleMask.contains(.fullScreen)
        onFullScreenChanged?(fullScreen)
    }

    @objc private func handleWillEnterFullScreen(_ notification: Notification) {
        onFullScreenChanged?(true)
    }

    @objc private func handleDidEnterFullScreen(_ notification: Notification) {
        onFullScreenChanged?(true)
    }

    @objc private func handleWillExitFullScreen(_ notification: Notification) {
        onFullScreenChanged?(false)
    }

    @objc private func handleDidExitFullScreen(_ notification: Notification) {
        onFullScreenChanged?(false)
    }
}

/// Native macOS `.headerView` vibrancy material used for `MainStageChromeBar` scroll-edge cover.
public struct HeaderMaterialBackdropView: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .headerView
        view.blendingMode = .withinWindow
        view.state = .followsWindowActiveState
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != .headerView {
            nsView.material = .headerView
        }
        if nsView.blendingMode != .withinWindow {
            nsView.blendingMode = .withinWindow
        }
        if nsView.state != .followsWindowActiveState {
            nsView.state = .followsWindowActiveState
        }
    }
}

/// Dedicated titlebar drag surface that enables native macOS window dragging & titlebar double-click
/// without turning on global `window.isMovableByWindowBackground`.
public struct WindowDragArea: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        DraggableChromeNSView()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class DraggableChromeNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            switch action {
            case "Minimize":
                window.miniaturize(nil)
            case "None":
                break
            default:
                window.zoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }
}
