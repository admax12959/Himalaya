import Foundation
import HimalayaCore
import HimalayaInfra

/// App-level controller owning the embedded local MCP Unix socket server and
/// module-agnostic `MCPServerRouter`. Disabled by default until enabled in Settings.
@MainActor
@Observable
public final class MCPServerController {
    public private(set) var phase: MCPServerLifecyclePhase = .stopped
    public let socketURL: URL

    @ObservationIgnored private let router: MCPServerRouter
    @ObservationIgnored private let server: MCPUnixSocketServer
    @ObservationIgnored private let logCenter: AppLogCenter
    @ObservationIgnored private let enableIO: Bool

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        serverVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
        providers: [any MCPToolProvider] = [],
        logCenter: AppLogCenter = .shared,
        enableIO: Bool = true
    ) {
        self.socketURL = paths.mcpSocketURL
        self.router = MCPServerRouter(serverName: "Himalaya", serverVersion: serverVersion, providers: providers)
        self.server = MCPUnixSocketServer(socketURL: paths.mcpSocketURL, router: router)
        self.logCenter = logCenter
        self.enableIO = enableIO
    }

    public func register(provider: any MCPToolProvider) {
        let targetRouter = router
        Task {
            await targetRouter.register(provider: provider)
        }
    }

    public func setEnabled(_ enabled: Bool) {
        guard enableIO else {
            phase = enabled ? .running(socketPath: socketURL.path) : .stopped
            return
        }
        if enabled {
            startIfNeeded()
        } else {
            stop()
        }
    }

    public func startIfNeeded() {
        guard enableIO else {
            phase = .running(socketPath: socketURL.path)
            return
        }
        if server.isRunning {
            phase = .running(socketPath: socketURL.path)
            return
        }
        do {
            try server.start()
            phase = .running(socketPath: socketURL.path)
            logCenter.info(category: .app, source: "MCP", "Local MCP server listening on Unix socket")
        } catch {
            phase = .failed(error.localizedDescription)
            logCenter.error(category: .app, source: "MCP", "Failed starting local MCP server: \(error.localizedDescription)")
        }
    }

    public func stop() {
        server.stop()
        phase = .stopped
        logCenter.info(category: .app, source: "MCP", "Local MCP server stopped")
    }

    public func shutdown() {
        server.stop()
        phase = .stopped
    }

    public static func runStdioBridge(arguments: [String] = CommandLine.arguments) -> Int32 {
        MCPStdioBridge.run(arguments: arguments)
    }

    /// Generates a ready-to-paste JSON snippet for MCP clients (Antigravity, Claude Code, Codex, Cursor).
    public static func clientConfigSnippet(executablePath: String? = nil) -> String {
        let resolvedExec = executablePath
            ?? Bundle.main.executableURL?.path
            ?? "/Applications/Himalaya.app/Contents/MacOS/Himalaya"
        let escapedExec = resolvedExec
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "himalaya": {
              "command": "\(escapedExec)",
              "args": ["--mcp"]
            }
          }
        }
        """
    }
}
