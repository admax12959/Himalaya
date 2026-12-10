public import Foundation
import AppKit
import SwiftUI

// MARK: - Non-Activating Floating Toast Models & CJK Duration Formula

public enum HimalayaToastTone: Sendable, Equatable, Hashable {
    case info
    case success
    case warning
    case error
    case loading
}

public struct HimalayaToastAction: Sendable {
    public let title: String
    public let handler: @MainActor @Sendable () -> Void

    public init(title: String, handler: @escaping @MainActor @Sendable () -> Void) {
        self.title = title
        self.handler = handler
    }
}

public struct HimalayaToastItem: Identifiable, Sendable {
    public let id: UUID
    public let deduplicationKey: String?
    public let message: String
    public let tone: HimalayaToastTone
    public let action: HimalayaToastAction?
    public let durationSeconds: Double

    public init(
        id: UUID = UUID(),
        deduplicationKey: String? = nil,
        message: String,
        tone: HimalayaToastTone = .info,
        action: HimalayaToastAction? = nil,
        durationSeconds: Double? = nil
    ) {
        self.id = id
        self.deduplicationKey = deduplicationKey
        self.message = message
        self.tone = tone
        self.action = action
        self.durationSeconds = durationSeconds
            ?? HimalayaToastCenter.computeDuration(message: message, hasAction: action != nil)
    }
}

// MARK: - Toast Queue Controller (@MainActor, Max 3 Visible, Loading Exempt, Hover Linger)

@MainActor
@Observable
public final class HimalayaToastCenter {
    public static let shared = HimalayaToastCenter()
    public static let maxVisibleCount = 3
    public static let hoverLingerDurationSeconds: Double = 1.0

    public private(set) var visibleItems: [HimalayaToastItem] = []
    public private(set) var theme: HimalayaTheme = HimalayaTheme()
    public private(set) var dismissHelpText: String = "Dismiss"

    public var isHovering: Bool {
        hoverState == .hovering
    }

    @ObservationIgnored private let presentsPanel: Bool
    @ObservationIgnored private var dismissTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var hoverState: ToastHoverState = .idle
    @ObservationIgnored private var panelController: ToastPanelController?

    private enum ToastHoverState: Equatable {
        case idle
        case hovering
    }

    public init(presentsPanel: Bool = true) {
        self.presentsPanel = presentsPanel
    }

    /// CJK-weighted dynamic dwell time:
    /// CJK/Kana/Hangul scalar = `1.0` unit, ASCII/other = `0.5` unit;
    /// `min(6.0, max(1.5, 1.0 + units * 0.08))`; toasts with an action stay `5.0s`.
    public nonisolated static func computeDuration(message: String, hasAction: Bool) -> Double {
        if hasAction {
            return 5.0
        }
        var units = 0.0
        for scalar in message.unicodeScalars {
            if isEastAsianWideScalar(scalar.value) {
                units += 1.0
            } else {
                units += 0.5
            }
        }
        return min(6.0, max(1.5, 1.0 + units * 0.08))
    }

    private nonisolated static func isEastAsianWideScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x3000...0x303F, // CJK punctuation & symbols
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7AF, // Hangul Syllables
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }

    public func updateTheme(_ newTheme: HimalayaTheme) {
        guard theme != newTheme else { return }
        theme = newTheme
        syncPanelPresentation()
    }

    public func updateDismissHelpText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, dismissHelpText != trimmed else { return }
        dismissHelpText = trimmed
        syncPanelPresentation()
    }

    @discardableResult
    public func show(
        _ message: String,
        tone: HimalayaToastTone = .info,
        deduplicationKey: String? = nil,
        action: HimalayaToastAction? = nil
    ) -> UUID {
        let duration = Self.computeDuration(message: message, hasAction: action != nil)

        // Deduplicate by explicit key or identical (message, tone)
        if let existingIndex = visibleItems.firstIndex(where: { item in
            if let deduplicationKey, !deduplicationKey.isEmpty {
                return item.deduplicationKey == deduplicationKey
            }
            return item.message == message && item.tone == tone
        }) {
            let existingID = visibleItems[existingIndex].id
            let refreshed = HimalayaToastItem(
                id: existingID,
                deduplicationKey: deduplicationKey ?? visibleItems[existingIndex].deduplicationKey,
                message: message,
                tone: tone,
                action: action,
                durationSeconds: duration
            )
            visibleItems[existingIndex] = refreshed
            scheduleAutoDismissIfNeeded(for: refreshed, delay: duration)
            syncPanelPresentation()
            return existingID
        }

        let item = HimalayaToastItem(
            deduplicationKey: deduplicationKey,
            message: message,
            tone: tone,
            action: action,
            durationSeconds: duration
        )
        visibleItems.append(item)
        evictExcessNonLoadingItems()
        scheduleAutoDismissIfNeeded(for: item, delay: duration)
        syncPanelPresentation()
        return item.id
    }

    public func update(
        id: UUID,
        message: String,
        tone: HimalayaToastTone,
        action: HimalayaToastAction? = nil
    ) {
        guard let index = visibleItems.firstIndex(where: { $0.id == id }) else { return }
        let duration = Self.computeDuration(message: message, hasAction: action != nil)
        let updated = HimalayaToastItem(
            id: id,
            deduplicationKey: visibleItems[index].deduplicationKey,
            message: message,
            tone: tone,
            action: action,
            durationSeconds: duration
        )
        visibleItems[index] = updated
        evictExcessNonLoadingItems()
        scheduleAutoDismissIfNeeded(for: updated, delay: duration)
        syncPanelPresentation()
    }

    public func dismiss(id: UUID) {
        dismissTasks[id]?.cancel()
        dismissTasks[id] = nil
        visibleItems.removeAll { $0.id == id }
        if visibleItems.isEmpty {
            hoverState = .idle
        }
        syncPanelPresentation()
    }

    public func dismissAll() {
        for task in dismissTasks.values {
            task.cancel()
        }
        dismissTasks.removeAll()
        visibleItems.removeAll()
        hoverState = .idle
        syncPanelPresentation()
    }

    /// Hover Linger: pauses all countdowns on pointer enter;
    /// schedules a `1.0s` linger countdown for non-loading toasts on pointer exit.
    public func setHovering(_ hovering: Bool) {
        let nextState: ToastHoverState = hovering ? .hovering : .idle
        guard hoverState != nextState else { return }
        hoverState = nextState

        if hovering {
            for task in dismissTasks.values {
                task.cancel()
            }
            dismissTasks.removeAll()
        } else {
            for item in visibleItems where item.tone != .loading {
                scheduleAutoDismissIfNeeded(for: item, delay: Self.hoverLingerDurationSeconds)
            }
        }
    }

    /// Reconciles hover state after panel resizing/shrinking so dismissing a toast while hovered
    /// never leaves `hoverState` permanently stuck when the pointer falls outside the shrunk bounds.
    public func reconcileHoverState(pointerInsideBounds: Bool) {
        if !pointerInsideBounds && hoverState == .hovering {
            setHovering(false)
        }
    }

    /// Evaluates the live floating panel's tracking bounds against `screenMouseLocation` (defaulting to
    /// `NSEvent.mouseLocation`) and exits hover-pause when the pointer is outside the shrunk panel.
    public func reconcilePanelHoverIfNeeded(screenMouseLocation: NSPoint? = nil) {
        panelController?.reconcileHoverState(screenMouseLocation: screenMouseLocation ?? NSEvent.mouseLocation)
    }

    private func evictExcessNonLoadingItems() {
        while visibleItems.count > Self.maxVisibleCount {
            guard let evictIndex = visibleItems.firstIndex(where: { $0.tone != .loading }) else {
                break
            }
            let evicted = visibleItems.remove(at: evictIndex)
            dismissTasks[evicted.id]?.cancel()
            dismissTasks[evicted.id] = nil
        }
    }

    private func scheduleAutoDismissIfNeeded(for item: HimalayaToastItem, delay: Double) {
        dismissTasks[item.id]?.cancel()
        dismissTasks[item.id] = nil

        guard item.tone != .loading else { return }
        guard hoverState == .idle else { return }

        let targetID = item.id
        let milliseconds = Int((delay * 1000.0).rounded())
        dismissTasks[targetID] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(milliseconds))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.dismiss(id: targetID)
        }
    }

    private func syncPanelPresentation() {
        guard presentsPanel, NSApp != nil else { return }
        if visibleItems.isEmpty {
            panelController?.hide()
            return
        }
        let controller = panelController ?? {
            let created = ToastPanelController(center: self)
            panelController = created
            return created
        }()
        controller.presentOrUpdate()
    }
}

// MARK: - Non-Activating Floating NSPanel & NSTrackingArea Hover Host

private final class NonActivatingToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ToastTrackingContainerView: NSView {
    var onHoverChanged: (@MainActor (Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        reconcilePointerHoverState()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isPointerInside = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isPointerInside = false
        onHoverChanged?(false)
    }

    func reconcilePointerHoverState(screenMouseLocation: NSPoint = NSEvent.mouseLocation) {
        guard let window, window.isVisible else {
            isPointerInside = false
            onHoverChanged?(false)
            return
        }
        let windowPoint = window.convertPoint(fromScreen: screenMouseLocation)
        let localPoint = convert(windowPoint, from: nil)
        let currentlyInside = bounds.contains(localPoint)
        if currentlyInside {
            isPointerInside = true
        } else {
            isPointerInside = false
            onHoverChanged?(false)
        }
    }

    func resetPointerHoverState() {
        isPointerInside = false
    }
}

@MainActor
private final class ToastPanelController {
    private weak var center: HimalayaToastCenter?
    private let panel: NonActivatingToastPanel
    private let containerView: ToastTrackingContainerView
    private let hostingView: NSHostingView<ToastStackHostView>

    init(center: HimalayaToastCenter) {
        self.center = center
        self.panel = NonActivatingToastPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        self.containerView = ToastTrackingContainerView(frame: .zero)
        self.hostingView = NSHostingView(rootView: Self.makeRootView(center: center))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: containerView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
        ])

        containerView.onHoverChanged = { [weak center] hovering in
            center?.setHovering(hovering)
        }
        panel.contentView = containerView
    }

    private static func makeRootView(center: HimalayaToastCenter) -> ToastStackHostView {
        ToastStackHostView(
            items: center.visibleItems,
            theme: center.theme,
            dismissHelpText: center.dismissHelpText,
            onDismiss: { [weak center] id in
                center?.dismiss(id: id)
            }
        )
    }

    func presentOrUpdate() {
        guard let center else { return }
        guard !center.visibleItems.isEmpty else {
            hide()
            return
        }
        hostingView.rootView = Self.makeRootView(center: center)
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let width = max(280, min(420, fittingSize.width))
        let height = max(48, fittingSize.height)

        let anchorRect = NSApp?.keyWindow?.frame
            ?? NSApp?.mainWindow?.frame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 800)

        let originX = anchorRect.maxX - width - 20
        let originY = anchorRect.minY + 20
        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        panel.ignoresMouseEvents = false
        panel.orderFront(nil)
        containerView.reconcilePointerHoverState()
    }

    func reconcileHoverState(screenMouseLocation: NSPoint) {
        containerView.reconcilePointerHoverState(screenMouseLocation: screenMouseLocation)
    }

    func hide() {
        containerView.resetPointerHoverState()
        panel.ignoresMouseEvents = true
        if let center {
            hostingView.rootView = Self.makeRootView(center: center)
        }
        panel.orderOut(nil)
    }
}

// MARK: - SwiftUI Toast Stack & Row Rendering (DisplayLink-Safe @Sendable ForEach, Zero Retain Cycle)

private struct ToastStackHostView: View {
    let items: [HimalayaToastItem]
    let theme: HimalayaTheme
    let dismissHelpText: String
    let onDismiss: @MainActor @Sendable (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let dismissLabel = dismissHelpText
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(items) { @Sendable item in
                ToastRowView(
                    item: item,
                    isDark: theme.isDark,
                    accent: theme.accent,
                    dismissHelpText: dismissLabel,
                    onDismiss: onDismiss
                )
            }
        }
        .padding(8)
        .frame(width: 340, alignment: .trailing)
        .environment(\.himalayaTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: items.map(\.id))
    }
}

private struct ToastRowView: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let item: HimalayaToastItem
    let isDark: Bool
    let accent: Color
    let dismissHelpText: String
    let onDismiss: @MainActor @Sendable (UUID) -> Void

    nonisolated init(
        item: HimalayaToastItem,
        isDark: Bool,
        accent: Color,
        dismissHelpText: String = "Dismiss",
        onDismiss: @escaping @MainActor @Sendable (UUID) -> Void
    ) {
        self.item = item
        self.isDark = isDark
        self.accent = accent
        self.dismissHelpText = dismissHelpText
        self.onDismiss = onDismiss
    }

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control + 3, style: .continuous)
        let toneTint = resolvedToneColor()

        HStack(spacing: 10) {
            LeadingIndicatorSlot(
                idleContent: idleIndicator(tint: toneTint),
                isLoading: item.tone == .loading,
                isConfirmed: false,
                checkmarkSize: 12,
                checkmarkColor: HimalayaColor.statusGreen(isDark),
                spinnerTint: toneTint
            )

            Text(item.message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if let action = item.action {
                Button(action.title) {
                    HimalayaHaptics.tap()
                    action.handler()
                    onDismiss(item.id)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent)
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }

            if item.tone != .loading {
                ToastDismissButton(
                    isDark: isDark,
                    helpText: dismissHelpText
                ) {
                    onDismiss(item.id)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.cardSurface(isDark), in: shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(isDark ? 0.36 : 0.12),
            radius: 10,
            x: 0,
            y: 4
        )
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: item.tone)
        .transition(.opacity)
    }

    private func resolvedToneColor() -> Color {
        switch item.tone {
        case .info, .loading:
            return accent
        case .success:
            return HimalayaColor.statusGreen(isDark)
        case .warning:
            return HimalayaColor.statusAmber(isDark)
        case .error:
            return HimalayaColor.statusRed(isDark)
        }
    }

    private func idleIndicator(tint: Color) -> LeadingIndicatorIdleContent {
        switch item.tone {
        case .info:
            return .symbol(name: "info.circle.fill", size: 13, color: tint)
        case .success:
            return .symbol(name: "checkmark.circle.fill", size: 13, color: tint)
        case .warning:
            return .symbol(name: "exclamationmark.triangle.fill", size: 13, color: tint)
        case .error:
            return .symbol(name: "xmark.octagon.fill", size: 13, color: tint)
        case .loading:
            return .dot(color: tint, diameter: 7)
        }
    }
}

private struct ToastDismissButton: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isDark: Bool
    let helpText: String
    let action: @MainActor () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HimalayaIcon("xmark", size: 10.5)
                .foregroundStyle(
                    isHovered
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .frame(width: 24, height: 24)
                .background(
                    isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            isHovered
                                ? HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
                                : Color.clear,
                            lineWidth: 1
                        )
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                    .allowsHitTesting(false)
                )
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(helpText)
        .help(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}
