import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

@main
struct HimalayaEntry {
    @MainActor
    static func main() {
        let args = CommandLine.arguments

        if args.contains("--cli-status") {
            let exitCode = runCLIStatusBlocking()
            exit(exitCode)
        }

        if let idx = args.firstIndex(of: "--dump-ui-snapshots"), idx + 1 < args.count {
            let dirURL = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            do {
                try SnapshotRenderer.renderAll(to: dirURL)
                print("Rendered \(SnapshotRenderer.standardSpecs.count) 2x Retina snapshots to \(dirURL.path)")
                exit(0)
            } catch {
                fputs("Snapshot error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        HimalayaDesktopApp.main()
    }

    private static func runCLIStatusBlocking() -> Int32 {
        let sema = DispatchSemaphore(value: 0)
        final class ExitBox: @unchecked Sendable { var code: Int32 = 0 }
        let box = ExitBox()

        Task.detached {
            do {
                let paths = AppSupportPaths()
                let prefs = (try? AtomicFileStore.readJSON(AppPreferences.self, from: paths.preferencesURL)) ?? AppPreferences()
                let config = (try? AtomicFileStore.readJSON(ProxyConfig.self, from: paths.configURL)) ?? ProxyConfig()
                let profile = (try? AtomicFileStore.readJSON(SingBoxProfileConfig.self, from: paths.singBoxProfileURL)) ?? SingBoxProfileConfig()
                let sbController = ManagedSingBoxController(paths: paths)
                let sbStatus = await sbController.inspectStatus()
                let health = await ProxyHealthProbe.probe(config: config, timeoutMs: 400)
                let apps = AppDiscovery.discoverAntigravityApps()
                let runtimeExists = FileManager.default.fileExists(atPath: paths.runtimeAppURL(appName: "Antigravity.app").path)

                let payload = CLIStatusPayload(
                    app: "Himalaya",
                    bundleIdentifier: "dev.himalaya.macos",
                    appearance: prefs.appearance.rawValue,
                    palette: prefs.palette.rawValue,
                    language: prefs.language.rawValue,
                    sourceMode: config.sourceMode.rawValue,
                    managedSingBoxInstalled: sbStatus.isInstalled,
                    managedSingBoxRunning: sbStatus.isRunning,
                    managedSingBoxPort: profile.listenPort,
                    proxy: config,
                    proxyHealth: health,
                    discoveredApps: apps,
                    runtimeExists: runtimeExists
                )

                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(payload)
                if let json = String(data: data, encoding: .utf8) {
                    print(json)
                }
                box.code = 0
            } catch {
                fputs("CLI status error: \(error.localizedDescription)\n", stderr)
                box.code = 1
            }
            sema.signal()
        }

        sema.wait()
        return box.code
    }
}

public struct CLIStatusPayload: Codable, Sendable {
    public let app: String
    public let bundleIdentifier: String
    public let appearance: String
    public let palette: String
    public let language: String
    public let sourceMode: String
    public let managedSingBoxInstalled: Bool
    public let managedSingBoxRunning: Bool
    public let managedSingBoxPort: Int
    public let proxy: ProxyConfig
    public let proxyHealth: ProxyHealthReport
    public let discoveredApps: [DiscoveredApp]
    public let runtimeExists: Bool
}

// MARK: - AppDelegate (P0 Anti-Ghost-Process Invariant)

@MainActor
final class HimalayaAppDelegate: NSObject, NSApplicationDelegate {
    weak var preferencesController: AppPreferencesController?
    var onReopenMainWindow: (() -> Void)?

    private var windowCloseObserver: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let closing = notification.object as? NSWindow else { return }
            Task { @MainActor [weak self] in
                self?.handleWindowWillClose(closing)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            onReopenMainWindow?()
        }
        return true
    }

    private func handleWindowWillClose(_ closingWindow: NSWindow) {
        let otherVisible = NSApp.windows.contains { win in
            win !== closingWindow && win.isVisible && win.canBecomeMain
        }
        guard !otherVisible else { return }

        // P0 Invariant: ONLY hide Dock icon when menuBarEnabled == true; otherwise keep Dock icon visible.
        if preferencesController?.preferences.menuBarEnabled == true {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
        }
    }
}

// MARK: - SwiftUI Desktop App

struct HimalayaDesktopApp: App {
    @NSApplicationDelegateAdaptor(HimalayaAppDelegate.self) private var appDelegate

    @State private var preferencesController: AppPreferencesController
    @State private var proxyHubViewModel: ProxyHubViewModel
    @State private var antigravityViewModel: AntigravityViewModel
    @State private var selectedModule: WorkspaceModuleID = .proxy
    @State private var isSidebarCollapsed: Bool = false
    @State private var hasBootstrapped: Bool = false

    @Environment(\.openWindow) private var openWindow

    private static let cachedMenuBarTemplateImage: NSImage? = {
        guard let url = Bundle.main.url(forResource: "menubar-36", withExtension: "png"),
              let img = NSImage(contentsOf: url)
        else {
            return nil
        }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = true
        return img
    }()

    init() {
        let paths = AppSupportPaths()
        let prefs = AppPreferencesController(paths: paths)
        let proxyVM = ProxyHubViewModel(paths: paths)
        let agVM = AntigravityViewModel(proxyHub: proxyVM, paths: paths)
        _preferencesController = State(initialValue: prefs)
        _proxyHubViewModel = State(initialValue: proxyVM)
        _antigravityViewModel = State(initialValue: agVM)
    }

    var body: some Scene {
        Window("Himalaya", id: "main") {
            MainWorkspaceRootView(
                preferencesController: preferencesController,
                proxyHubViewModel: proxyHubViewModel,
                antigravityViewModel: antigravityViewModel,
                selectedModule: $selectedModule,
                isSidebarCollapsed: $isSidebarCollapsed
            )
            .background(WindowChromeConfigurator())
            .onAppear {
                appDelegate.preferencesController = preferencesController
                appDelegate.onReopenMainWindow = {
                    openWindow(id: "main")
                }
                preferencesController.applyAppearanceIfNeeded()
                guard !hasBootstrapped else { return }
                hasBootstrapped = true
                Task {
                    await proxyHubViewModel.bootstrap()
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 640)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .sidebar) {
                Button(preferencesController.l10n.toggleSidebar) {
                    isSidebarCollapsed.toggle()
                }
                .keyboardShortcut("s", modifiers: [.option, .command])
            }

            CommandMenu("Workspace") {
                ForEach(WorkspaceModuleRegistry.primaryModules) { module in
                    if let key = module.shortcutKey.first {
                        Button(module.title(l10n: preferencesController.l10n)) {
                            selectedModule = module.id
                        }
                        .keyboardShortcut(KeyEquivalent(key), modifiers: .command)
                    }
                }
            }

            CommandGroup(replacing: .appSettings) {
                Button(preferencesController.l10n.moduleSettings) {
                    selectedModule = .settings
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }

        MenuBarExtra(
            isInserted: Binding(
                get: { preferencesController.preferences.menuBarEnabled },
                set: { newValue in
                    // Critical: MenuBarExtraController KVO echoes set(true) on every updateConfiguration;
                    // guarding equality BEFORE touching @Observable prevents an infinite ObservationRegistrar.willSet loop.
                    guard preferencesController.preferences.menuBarEnabled != newValue else { return }
                    preferencesController.preferences.menuBarEnabled = newValue
                }
            )
        ) {
            MenuBarContentView(
                preferencesController: preferencesController,
                proxyHubViewModel: proxyHubViewModel,
                antigravityViewModel: antigravityViewModel
            ) {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
        } label: {
            menuBarIconLabel
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarIconLabel: some View {
        Group {
            if let img = Self.cachedMenuBarTemplateImage {
                Image(nsImage: img)
            } else {
                Image(systemName: "mountain.2.fill")
            }
        }
    }
}

private struct MainWorkspaceRootView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    @Binding var selectedModule: WorkspaceModuleID
    @Binding var isSidebarCollapsed: Bool

    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.preferences.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let isDark = effectiveScheme == .dark
        let theme = HimalayaTheme(
            palette: preferencesController.preferences.palette,
            colorScheme: effectiveScheme
        )
        let l10n = preferencesController.l10n

        AppShellView(
            selectedModule: $selectedModule,
            isSidebarCollapsed: $isSidebarCollapsed,
            autoCollapseSidebar: preferencesController.preferences.autoCollapseSidebar,
            l10n: l10n,
            moduleBadgeColor: { moduleID in
                switch moduleID {
                case .proxy:
                    return proxyHubViewModel.sidebarBadgeColor(isDark: isDark)
                case .antigravity, .settings:
                    return nil
                }
            }
        ) { moduleID in
            switch moduleID {
            case .proxy:
                ProxyHubModuleView(viewModel: proxyHubViewModel, l10n: l10n)
            case .antigravity:
                AntigravityModuleView(viewModel: antigravityViewModel, l10n: l10n)
            case .settings:
                SettingsModuleView(preferencesController: preferencesController, l10n: l10n)
            }
        }
        .preferredColorScheme(preferencesController.preferredColorScheme)
        .environment(\.himalayaTheme, theme)
    }
}

/// Configures native macOS full-size transparent titlebar & window drag ergonomics once per window.
private struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configure(window: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(window: nsView.window)
        }
    }

    @MainActor
    private func configure(window: NSWindow?) {
        guard let window else { return }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
    }
}

private struct MenuBarContentView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    let onOpenMainWindow: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let l10n = preferencesController.l10n
        let isDark = colorScheme == .dark

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HimalayaPeakMark(style: .micro, size: 18)
                HimalayaWordmark(fontSize: 14)
                Spacer()
                StatusPill(
                    tone: proxyHubViewModel.statusPillTone,
                    text: proxyHubViewModel.statusPillText(l10n: l10n),
                    isLoading: proxyHubViewModel.isManualProbing,
                    isConfirmed: proxyHubViewModel.activeConfirmation == .statusProbe
                ) {
                    proxyHubViewModel.testProxy()
                }
            }

            HimalayaRowDivider()

            HimalayaPrimaryButton(
                l10n.launchAntigravity,
                systemImage: "play.fill",
                size: .standard,
                isLoading: antigravityViewModel.isLaunching,
                isDisabled: antigravityViewModel.discoveredApps.isEmpty
            ) {
                antigravityViewModel.launchAntigravity()
            }

            HStack(spacing: 8) {
                HimalayaSecondaryButton(l10n.openHimalaya, systemImage: "macwindow") {
                    onOpenMainWindow()
                }
                Spacer()
                HimalayaSecondaryButton(l10n.quitHimalaya, systemImage: "power") {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
        .background(HimalayaColor.cardSurface(isDark))
        .environment(
            \.himalayaTheme,
            HimalayaTheme(
                palette: preferencesController.preferences.palette,
                colorScheme: colorScheme
            )
        )
    }
}
