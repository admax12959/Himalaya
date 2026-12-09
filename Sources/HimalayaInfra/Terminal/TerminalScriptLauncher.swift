import AppKit
public import Foundation
public import HimalayaCore
import UniformTypeIdentifiers

public enum TerminalScriptLaunchError: LocalizedError, Sendable, Equatable {
    case terminalAppNotFound
    case preferredTerminalNotFound(AgyTerminalPreference)
    case scriptWriteFailed(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .terminalAppNotFound:
            return "macOS Terminal.app could not be located"
        case .preferredTerminalNotFound(let preference):
            return "Selected terminal app (\(preference.rawValue)) could not be located"
        case .scriptWriteFailed(let detail):
            return "Failed preparing Terminal launch script: \(detail)"
        case .launchFailed(let detail):
            return "Failed opening Terminal: \(detail)"
        }
    }
}

/// Generic zero-TCC terminal launcher: writes a `0700` `.command` script atomically into an isolated `0700`
/// directory and opens it with the resolved terminal app through `NSWorkspace` (no AppleScript Automation prompt).
/// Tests MUST inject `terminalOpener` and never launch the host `Terminal.app`.
public enum TerminalScriptLauncher {
    public typealias TerminalAppResolver = @Sendable (AgyTerminalPreference) -> URL?
    public typealias TerminalOpener = @MainActor (URL) async throws -> Void

    public static let defaultTerminalAppURL = URL(
        fileURLWithPath: "/System/Applications/Utilities/Terminal.app",
        isDirectory: true
    )

    public static let defaultTerminalAppResolver: TerminalAppResolver = { preference in
        resolveTerminalAppURL(for: preference)
    }

    /// Resolves the macOS `.app` bundle URL for `preference` strictly read-only.
    /// For `.systemDefault`, resolves the LaunchServices default handler for `.command` scripts first,
    /// falling back to `Terminal.app`; `.terminal` stays pinned strictly to `com.apple.Terminal`.
    public static func resolveTerminalAppURL(
        for preference: AgyTerminalPreference,
        bundleURLProvider: (@Sendable (String) -> URL?)? = nil,
        defaultCommandHandlerProvider: (@Sendable () -> URL?)? = nil,
        fileExists: @Sendable (String) -> Bool = { path in
            FileManager.default.fileExists(atPath: path)
        }
    ) -> URL? {
        let resolveBundleURL: @Sendable (String) -> URL? = bundleURLProvider ?? { bundleID in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }

        if preference == .systemDefault {
            let resolveDefaultCommandHandler: @Sendable () -> URL? = defaultCommandHandlerProvider ?? {
                if let contentType = UTType(filenameExtension: "command"),
                   let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: contentType)
                {
                    return handlerURL
                }
                let probeURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("himalaya-launch-probe.command", isDirectory: false)
                return NSWorkspace.shared.urlForApplication(toOpen: probeURL)
            }
            if let defaultURL = resolveDefaultCommandHandler(), fileExists(defaultURL.path) {
                return defaultURL.standardizedFileURL
            }
        }

        let candidates: (bundleIDs: [String], fallbackPaths: [String])
        switch preference {
        case .systemDefault, .terminal:
            candidates = (bundleIDs: ["com.apple.Terminal"], fallbackPaths: [defaultTerminalAppURL.path])
        case .iTerm2:
            candidates = (bundleIDs: ["com.googlecode.iterm2"], fallbackPaths: ["/Applications/iTerm.app"])
        case .ghostty:
            candidates = (bundleIDs: ["com.mitchellh.ghostty"], fallbackPaths: ["/Applications/Ghostty.app"])
        case .warp:
            candidates = (bundleIDs: ["dev.warp.Warp-Stable", "dev.warp.Warp"], fallbackPaths: ["/Applications/Warp.app"])
        case .kitty:
            candidates = (bundleIDs: ["net.kovidgoyal.kitty"], fallbackPaths: ["/Applications/kitty.app"])
        case .alacritty:
            candidates = (bundleIDs: ["org.alacritty", "io.alacritty"], fallbackPaths: ["/Applications/Alacritty.app"])
        }

        for bundleID in candidates.bundleIDs {
            if let url = resolveBundleURL(bundleID), fileExists(url.path) {
                return url.standardizedFileURL
            }
        }
        for path in candidates.fallbackPaths where fileExists(path) {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return nil
    }

    /// Writes `<filePrefix>-<uuid>.command` (`0700`) atomically into `directory` (created `0700`, symlinks rejected).
    /// `filePrefix` must be a plain `[A-Za-z0-9-]` token so it can never escape the script directory.
    public static func writeCommandScript(
        contents: String,
        filePrefix: String,
        in directory: URL
    ) throws -> URL {
        let fm = FileManager.default
        do {
            guard !filePrefix.isEmpty,
                  filePrefix.unicodeScalars.allSatisfy({
                      ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "-"
                  })
            else {
                throw TerminalScriptLaunchError.scriptWriteFailed("invalid script file prefix")
            }
            try AtomicFileStore.rejectIfSymlink(at: directory)
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            try AtomicFileStore.rejectIfSymlink(at: directory)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: directory.path)
            let scriptURL = directory.appendingPathComponent("\(filePrefix)-\(UUID().uuidString).command", isDirectory: false)
            try AtomicFileStore.writeAtomically(Data(contents.utf8), to: scriptURL, permissions: 0o700)
            return scriptURL
        } catch let error as TerminalScriptLaunchError {
            throw error
        } catch {
            throw TerminalScriptLaunchError.scriptWriteFailed(error.localizedDescription)
        }
    }

    /// Writes the script and opens it in the preferred terminal. An injected `terminalOpener` replaces
    /// `NSWorkspace` entirely and its errors propagate unchanged; the script is removed on every failure path.
    @MainActor
    @discardableResult
    public static func open(
        contents: String,
        filePrefix: String,
        scriptDirectory: URL,
        terminalPreference: AgyTerminalPreference,
        terminalAppURL: URL? = nil,
        terminalAppResolver: TerminalAppResolver? = nil,
        terminalOpener: TerminalOpener? = nil
    ) async throws -> URL {
        let scriptURL = try await Task.detached(priority: .userInitiated) {
            try writeCommandScript(contents: contents, filePrefix: filePrefix, in: scriptDirectory)
        }.value

        if let terminalOpener {
            do {
                try await terminalOpener(scriptURL)
                return scriptURL
            } catch {
                try? FileManager.default.removeItem(at: scriptURL)
                throw error
            }
        }

        let resolver = terminalAppResolver ?? defaultTerminalAppResolver
        let resolvedTerminalURL: URL
        if let explicit = terminalAppURL, FileManager.default.fileExists(atPath: explicit.path) {
            resolvedTerminalURL = explicit
        } else if let resolved = resolver(terminalPreference) {
            resolvedTerminalURL = resolved
        } else {
            try? FileManager.default.removeItem(at: scriptURL)
            if terminalPreference == .systemDefault || terminalPreference == .terminal {
                throw TerminalScriptLaunchError.terminalAppNotFound
            }
            throw TerminalScriptLaunchError.preferredTerminalNotFound(terminalPreference)
        }

        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.open([scriptURL], withApplicationAt: resolvedTerminalURL, configuration: configuration)
            return scriptURL
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            throw TerminalScriptLaunchError.launchFailed(error.localizedDescription)
        }
    }
}
