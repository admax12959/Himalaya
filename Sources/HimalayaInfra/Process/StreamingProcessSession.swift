public import Foundation
import Darwin
import os

/// Real-time events emitted by `StreamingProcessSession`.
public enum StreamingProcessEvent: Sendable, Equatable {
    case stdoutLine(String)
    case stderrLine(String)
    case exited(StreamingProcessExitResult)
}

/// Terminal outcome of a `StreamingProcessSession`.
public struct StreamingProcessExitResult: Sendable, Equatable {
    public let exitCode: Int32
    public let timedOut: Bool
    public let oauthPromptDetected: Bool
    public let cancelled: Bool

    public init(
        exitCode: Int32,
        timedOut: Bool = false,
        oauthPromptDetected: Bool = false,
        cancelled: Bool = false
    ) {
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.oauthPromptDetected = oauthPromptDetected
        self.cancelled = cancelled
    }
}

/// Typed error surface for `StreamingProcessSession` and tunnel command builders.
public enum StreamingProcessError: LocalizedError, Sendable, Equatable {
    case pipeCreationFailed(Int32, String)
    case spawnFailed(Int32, String)
    case stdinUnavailable
    case stdinWriteFailed(Int32)
    case invalidPort(String, Int)
    case forbiddenRemotePort(Int)
    case invalidTunnelParameter(String)

    public var errorDescription: String? {
        switch self {
        case .pipeCreationFailed(let code, let context):
            return "Pipe creation failed (\(code)) for \(context)"
        case .spawnFailed(let code, let context):
            return "Process spawn failed (\(code)) for \(context)"
        case .stdinUnavailable:
            return "Standard input pipe is not enabled or already closed"
        case .stdinWriteFailed(let code):
            return "Writing to standard input pipe failed (\(code))"
        case .invalidPort(let label, let port):
            return "Invalid \(label) port: \(port)"
        case .forbiddenRemotePort(let port):
            return "Remote port \(port) is reserved by the Colab runtime and cannot be forwarded"
        case .invalidTunnelParameter(let detail):
            return "Invalid SSH tunnel parameter: \(detail)"
        }
    }
}

/// Launch specification for `StreamingProcessSession`.
public struct StreamingProcessConfiguration: Sendable, Equatable {
    public static let defaultOAuthTriggerPhrase = "To authorize colab-cli"
    public static let defaultMaxLineBufferBytes = 1_048_576

    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]?
    public let enableStdin: Bool
    public let timeout: Duration?
    public let abortOnNonInteractiveOAuthPrompt: Bool
    public let oauthTriggerPhrase: String
    public let maxLineBufferBytes: Int

    public init(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        enableStdin: Bool = false,
        timeout: Duration? = nil,
        abortOnNonInteractiveOAuthPrompt: Bool = true,
        oauthTriggerPhrase: String = StreamingProcessConfiguration.defaultOAuthTriggerPhrase,
        maxLineBufferBytes: Int = StreamingProcessConfiguration.defaultMaxLineBufferBytes
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.enableStdin = enableStdin
        self.timeout = timeout
        self.abortOnNonInteractiveOAuthPrompt = abortOnNonInteractiveOAuthPrompt
        self.oauthTriggerPhrase = oauthTriggerPhrase
        self.maxLineBufferBytes = max(1024, maxLineBufferBytes)
    }
}

/// Builds a POSIX shell wrapper that duplicates parent-owned stdin (FD 0) onto FD 3 before
/// redirecting FD 0 to `/dev/null` and launching the target command in the background.
///
/// Why FD 3? POSIX shells redirect FD 0 of background jobs (`&`) to `/dev/null`. Copying FD 0
/// to FD 3 first ensures the watcher subshell blocks solely on the parent-held pipe: if Himalaya
/// exits, crashes, or receives `SIGKILL`, the kernel closes the write end immediately, FD 3 hits
/// EOF, and the watcher sends `SIGTERM` followed by bounded `SIGKILL` escalation to the exact
/// target PID (zero indiscriminate process killing).
public enum ParentDeathGuardBuilder {
    public static let shellExecutableURL = URL(fileURLWithPath: "/bin/sh")
    public static let guardArg0 = "himalaya-fd3-guard"

    /// Constructs the POSIX shell script with a bounded `SIGTERM` -> `SIGKILL` grace window.
    public static func buildShellScript(gracePeriodMs: Int = 500) -> String {
        let clampedMs = min(max(gracePeriodMs, 50), 5_000)
        let pollSteps = max(1, (clampedMs + 49) / 50)
        return """
        set -u
        exec 3<&0 </dev/null
        "$@" 3<&- &
        TARGET_PID=$!
        (
          exec >/dev/null 2>&1
          while IFS= read -r _ <&3; do :; done
          trap '' TERM
          kill -TERM "$TARGET_PID" 2>/dev/null || true
          i=0
          while [ "$i" -lt \(pollSteps) ]; do
            kill -0 "$TARGET_PID" 2>/dev/null || break
            sleep 0.05
            i=$((i + 1))
          done
          if kill -0 "$TARGET_PID" 2>/dev/null; then
            kill -KILL "$TARGET_PID" 2>/dev/null || true
          fi
          kill -TERM -$$ 2>/dev/null || true
          sleep 0.05
          kill -KILL -$$ 2>/dev/null || true
        ) &
        WATCHER_PID=$!
        exec 3<&-
        wait "$TARGET_PID" 2>/dev/null
        RC=$?
        kill -TERM "$WATCHER_PID" 2>/dev/null || true
        wait "$WATCHER_PID" 2>/dev/null || true
        exit "$RC"
        """
    }

    /// Wraps `targetExecutable` + `targetArguments` in the FD-3 parent-death guard with `enableStdin: true`.
    public static func makeConfiguration(
        targetExecutable: URL,
        targetArguments: [String],
        environment: [String: String]? = nil,
        timeout: Duration? = nil,
        gracePeriodMs: Int = 500,
        abortOnNonInteractiveOAuthPrompt: Bool = true
    ) -> StreamingProcessConfiguration {
        let script = buildShellScript(gracePeriodMs: gracePeriodMs)
        let args = ["-c", script, guardArg0, targetExecutable.path] + targetArguments
        return StreamingProcessConfiguration(
            executable: shellExecutableURL,
            arguments: args,
            environment: environment,
            enableStdin: true,
            timeout: timeout,
            abortOnNonInteractiveOAuthPrompt: abortOnNonInteractiveOAuthPrompt
        )
    }
}

/// Specification for constructing a hardened OpenSSH local-forwarding tunnel into a Colab runtime.
public struct OpenSSHTunnelSpec: Sendable, Equatable {
    public let localPort: Int
    public let remotePort: Int
    public let proxyCommand: String
    public let remoteHost: String
    public let remoteUser: String
    public let identityFilePath: String?
    public let serverAliveIntervalSeconds: Int
    public let serverAliveCountMax: Int
    public let connectTimeoutSeconds: Int
    public let sshExecutableURL: URL
    public let controlMaster: String?
    public let controlPath: String?

    public init(
        localPort: Int,
        remotePort: Int,
        proxyCommand: String,
        remoteHost: String = "colab-runtime",
        remoteUser: String = "root",
        identityFilePath: String? = nil,
        serverAliveIntervalSeconds: Int = 5,
        serverAliveCountMax: Int = 2,
        connectTimeoutSeconds: Int = 10,
        sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        controlMaster: String? = nil,
        controlPath: String? = nil
    ) {
        self.localPort = localPort
        self.remotePort = remotePort
        self.proxyCommand = proxyCommand
        self.remoteHost = remoteHost
        self.remoteUser = remoteUser
        self.identityFilePath = identityFilePath
        self.serverAliveIntervalSeconds = serverAliveIntervalSeconds
        self.serverAliveCountMax = serverAliveCountMax
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.sshExecutableURL = sshExecutableURL
        self.controlMaster = controlMaster
        self.controlPath = controlPath
    }
}

/// Specification for constructing a hardened OpenSSH one-shot remote command over `proxy_guard.py`.
public struct OpenSSHExecSpec: Sendable, Equatable {
    public let proxyCommand: String
    public let remoteCommand: String
    public let remoteHost: String
    public let remoteUser: String
    public let identityFilePath: String?
    public let serverAliveIntervalSeconds: Int
    public let serverAliveCountMax: Int
    public let connectTimeoutSeconds: Int
    public let sshExecutableURL: URL
    public let controlMaster: String?
    public let controlPath: String?
    public let compression: Bool

    public init(
        proxyCommand: String,
        remoteCommand: String,
        remoteHost: String = "colab-runtime",
        remoteUser: String = "root",
        identityFilePath: String? = nil,
        serverAliveIntervalSeconds: Int = 5,
        serverAliveCountMax: Int = 2,
        connectTimeoutSeconds: Int = 10,
        sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        controlMaster: String? = nil,
        controlPath: String? = nil,
        compression: Bool = false
    ) {
        self.proxyCommand = proxyCommand
        self.remoteCommand = remoteCommand
        self.remoteHost = remoteHost
        self.remoteUser = remoteUser
        self.identityFilePath = identityFilePath
        self.serverAliveIntervalSeconds = serverAliveIntervalSeconds
        self.serverAliveCountMax = serverAliveCountMax
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.sshExecutableURL = sshExecutableURL
        self.controlMaster = controlMaster
        self.controlPath = controlPath
        self.compression = compression
    }
}

/// Fail-closed OpenSSH tunnel command builder enforcing:
/// - `-N -T -F /dev/null -o ExitOnForwardFailure=yes -o BatchMode=yes`
/// - Loopback-only forwarding `-L 127.0.0.1:<local>:127.0.0.1:<remote>` (forbidding remote port `8080`)
/// - Strict `%` -> `%%` escaping inside `-o ProxyCommand=...` to neutralize OpenSSH token expansion
/// - Rejection of control characters (`NUL`, `CR`, `LF`) in all SSH parameters
public enum OpenSSHTunnelCommandBuilder {
    public static let reservedColabRemotePort = 8080

    /// Escapes every `%` in `rawCommand` as `%%` for safe interpolation into OpenSSH `-o ProxyCommand=...`.
    public static func escapeProxyCommand(_ rawCommand: String) throws -> String {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw StreamingProcessError.invalidTunnelParameter("ProxyCommand must not be empty")
        }
        try validateNoControlScalars(trimmed, label: "ProxyCommand")
        return trimmed.replacingOccurrences(of: "%", with: "%%")
    }

    /// Validates `spec` and produces the exact OpenSSH argv array.
    public static func buildArguments(spec: OpenSSHTunnelSpec) throws -> [String] {
        guard (1...65_535).contains(spec.localPort) else {
            throw StreamingProcessError.invalidPort("local", spec.localPort)
        }
        guard (1...65_535).contains(spec.remotePort) else {
            throw StreamingProcessError.invalidPort("remote", spec.remotePort)
        }
        guard spec.remotePort != reservedColabRemotePort else {
            throw StreamingProcessError.forbiddenRemotePort(spec.remotePort)
        }

        let host = spec.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = spec.remoteUser.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !host.hasPrefix("-") else {
            throw StreamingProcessError.invalidTunnelParameter("Invalid remoteHost")
        }
        guard !user.isEmpty, !user.hasPrefix("-") else {
            throw StreamingProcessError.invalidTunnelParameter("Invalid remoteUser")
        }
        try validateNoControlScalars(host, label: "remoteHost")
        try validateNoControlScalars(user, label: "remoteUser")

        let escapedProxyCommand = try escapeProxyCommand(spec.proxyCommand)
        let aliveInterval = min(max(spec.serverAliveIntervalSeconds, 5), 120)
        let aliveCountMax = min(max(spec.serverAliveCountMax, 1), 10)
        let connectTimeout = min(max(spec.connectTimeoutSeconds, 3), 60)

        var args: [String] = [
            "-N",
            "-T",
            "-F", "/dev/null",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=\(connectTimeout)",
            "-o", "ServerAliveInterval=\(aliveInterval)",
            "-o", "ServerAliveCountMax=\(aliveCountMax)",
            "-o", "ProxyCommand=\(escapedProxyCommand)",
            "-L", "127.0.0.1:\(spec.localPort):127.0.0.1:\(spec.remotePort)"
        ]

        if let identityPath = spec.identityFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identityPath.isEmpty
        {
            try validateNoControlScalars(identityPath, label: "identityFilePath")
            args.append(contentsOf: ["-i", identityPath, "-o", "IdentitiesOnly=yes"])
        }

        try appendControlMultiplexArguments(
            to: &args,
            controlMaster: spec.controlMaster,
            controlPath: spec.controlPath
        )

        args.append("\(user)@\(host)")
        return args
    }

    /// Validates `spec` and produces hardened OpenSSH arguments for a one-shot non-interactive remote command
    /// (zero port forwarding, `-T -F /dev/null -o BatchMode=yes`, `%` -> `%%` ProxyCommand escaping).
    public static func buildExecArguments(spec: OpenSSHExecSpec) throws -> [String] {
        let host = spec.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = spec.remoteUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteCommand = spec.remoteCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !host.hasPrefix("-") else {
            throw StreamingProcessError.invalidTunnelParameter("Invalid remoteHost")
        }
        guard !user.isEmpty, !user.hasPrefix("-") else {
            throw StreamingProcessError.invalidTunnelParameter("Invalid remoteUser")
        }
        guard !remoteCommand.isEmpty else {
            throw StreamingProcessError.invalidTunnelParameter("remoteCommand must not be empty")
        }
        try validateNoControlScalars(host, label: "remoteHost")
        try validateNoControlScalars(user, label: "remoteUser")
        try validateNoControlScalars(remoteCommand, label: "remoteCommand")

        let escapedProxyCommand = try escapeProxyCommand(spec.proxyCommand)
        let aliveInterval = min(max(spec.serverAliveIntervalSeconds, 5), 120)
        let aliveCountMax = min(max(spec.serverAliveCountMax, 1), 10)
        let connectTimeout = min(max(spec.connectTimeoutSeconds, 3), 60)

        var args: [String] = [
            "-T",
            "-F", "/dev/null",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=\(connectTimeout)",
            "-o", "ServerAliveInterval=\(aliveInterval)",
            "-o", "ServerAliveCountMax=\(aliveCountMax)",
            "-o", "ProxyCommand=\(escapedProxyCommand)"
        ]

        if let identityPath = spec.identityFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identityPath.isEmpty
        {
            try validateNoControlScalars(identityPath, label: "identityFilePath")
            args.append(contentsOf: ["-i", identityPath, "-o", "IdentitiesOnly=yes"])
        }

        if spec.compression {
            args.append("-C")
        }
        try appendControlMultiplexArguments(
            to: &args,
            controlMaster: spec.controlMaster,
            controlPath: spec.controlPath
        )

        args.append("\(user)@\(host)")
        args.append(remoteCommand)
        return args
    }

    /// Builds a `StreamingProcessConfiguration` running OpenSSH inside the FD-3 parent-death guard.
    public static func buildGuardedConfiguration(
        spec: OpenSSHTunnelSpec,
        environment: [String: String]? = nil,
        gracePeriodMs: Int = 500
    ) throws -> StreamingProcessConfiguration {
        let sshArgs = try buildArguments(spec: spec)
        return ParentDeathGuardBuilder.makeConfiguration(
            targetExecutable: spec.sshExecutableURL,
            targetArguments: sshArgs,
            environment: environment,
            timeout: nil,
            gracePeriodMs: gracePeriodMs,
            abortOnNonInteractiveOAuthPrompt: true
        )
    }

    private static let allowedControlMasterModes: Set<String> = ["auto", "yes", "no", "autoask", "ask"]

    private static func appendControlMultiplexArguments(
        to args: inout [String],
        controlMaster: String?,
        controlPath: String?
    ) throws {
        if let rawMaster = controlMaster?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMaster.isEmpty {
            try validateNoControlScalars(rawMaster, label: "controlMaster")
            guard allowedControlMasterModes.contains(rawMaster) else {
                throw StreamingProcessError.invalidTunnelParameter("Unsupported ControlMaster value")
            }
            args.append(contentsOf: ["-o", "ControlMaster=\(rawMaster)"])
        }
        if let rawPath = controlPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            try validateNoControlScalars(rawPath, label: "controlPath")
            guard rawPath.utf8.count < 95 else {
                throw StreamingProcessError.invalidTunnelParameter("ControlPath exceeds POSIX sun_path safe limit")
            }
            let escapedPath = rawPath.replacingOccurrences(of: "%", with: "%%")
            args.append(contentsOf: ["-o", "ControlPath=\(escapedPath)"])
        }
    }

    private static func validateNoControlScalars(_ value: String, label: String) throws {
        if value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw StreamingProcessError.invalidTunnelParameter("\(label) contains forbidden control characters")
        }
    }
}

/// Real-time streaming subprocess session using `posix_spawn` + `POSIX_SPAWN_SETPGROUP`,
/// non-blocking `Darwin.poll` pipe draining, optional writable `stdin`, immediate process-group
/// `SIGKILL` on non-interactive OAuth prompt stderr detection, and `ManagedProcessInspector`
/// process identity snapshots `(pid, uid, startTimestamp, executablePath)` against PID reuse.
public final class StreamingProcessSession: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "StreamingProcessSession")
    private static let ioQueue = DispatchQueue(
        label: "dev.himalaya.infra.streaming-process.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private struct SessionState: Sendable {
        var pid: pid_t = 0
        var identitySnapshot: ProcessIdentitySnapshot?
        var stdinWriteFD: Int32 = -1
        var wakeReadFD: Int32 = -1
        var wakeWriteFD: Int32 = -1
        var exitCode: Int32 = -1
        var processExited = false
        var completed = false
        var terminating = false
        var timedOut = false
        var cancelled = false
        var oauthPromptDetected = false
        var finalResult: StreamingProcessExitResult?
        var exitWaiters: [CheckedContinuation<StreamingProcessExitResult, Never>] = []
    }

    private struct SpawnPipes {
        let inReadFD: Int32
        let inWriteFD: Int32
        let outReadFD: Int32
        let outWriteFD: Int32
        let errReadFD: Int32
        let errWriteFD: Int32
        let wakeReadFD: Int32
        let wakeWriteFD: Int32

        func closeAll() {
            StreamingProcessSession.closeFDIfValid(inReadFD)
            StreamingProcessSession.closeFDIfValid(inWriteFD)
            StreamingProcessSession.closeFDIfValid(outReadFD)
            StreamingProcessSession.closeFDIfValid(outWriteFD)
            StreamingProcessSession.closeFDIfValid(errReadFD)
            StreamingProcessSession.closeFDIfValid(errWriteFD)
            StreamingProcessSession.closeFDIfValid(wakeReadFD)
            StreamingProcessSession.closeFDIfValid(wakeWriteFD)
        }
    }

    public let pid: pid_t
    public let identitySnapshot: ProcessIdentitySnapshot?
    public let events: AsyncStream<StreamingProcessEvent>

    private let state: OSAllocatedUnfairLock<SessionState>
    private let inspector: ManagedProcessInspector

    private init(
        pid: pid_t,
        identitySnapshot: ProcessIdentitySnapshot?,
        events: AsyncStream<StreamingProcessEvent>,
        state: OSAllocatedUnfairLock<SessionState>,
        inspector: ManagedProcessInspector
    ) {
        self.pid = pid
        self.identitySnapshot = identitySnapshot
        self.events = events
        self.state = state
        self.inspector = inspector
    }

    /// Launches a streaming child process in its own process group (`POSIX_SPAWN_SETPGROUP`).
    public static func launch(
        configuration: StreamingProcessConfiguration,
        inspector: ManagedProcessInspector = .live()
    ) throws -> StreamingProcessSession {
        let pipes = try createSpawnPipes(enableStdin: configuration.enableStdin)

        let childPID: pid_t
        do {
            childPID = try spawnProcessGroupLeader(
                executable: configuration.executable,
                arguments: configuration.arguments,
                environment: configuration.environment,
                inReadFD: configuration.enableStdin ? pipes.inReadFD : -1,
                outWriteFD: pipes.outWriteFD,
                errWriteFD: pipes.errWriteFD
            )
        } catch {
            pipes.closeAll()
            throw error
        }

        // Parent closes child-side endpoints immediately so EOF propagates accurately.
        closeFDIfValid(pipes.inReadFD)
        closeFDIfValid(pipes.outWriteFD)
        closeFDIfValid(pipes.errWriteFD)

        let snapshot = inspector.inspect(pid: childPID)
        let state = OSAllocatedUnfairLock(
            initialState: SessionState(
                pid: childPID,
                identitySnapshot: snapshot,
                stdinWriteFD: configuration.enableStdin ? pipes.inWriteFD : -1,
                wakeReadFD: pipes.wakeReadFD,
                wakeWriteFD: pipes.wakeWriteFD
            )
        )

        let (stream, continuation) = AsyncStream.makeStream(of: StreamingProcessEvent.self)

        let group = DispatchGroup()
        startWaitPID(pid: childPID, group: group, state: state)
        startPipeDrain(
            outReadFD: pipes.outReadFD,
            errReadFD: pipes.errReadFD,
            wakeReadFD: pipes.wakeReadFD,
            configuration: configuration,
            continuation: continuation,
            inspector: inspector,
            group: group,
            state: state
        )

        let timeoutWorkItem = scheduleTimeoutIfNeeded(
            timeout: configuration.timeout,
            executablePath: configuration.executable.path,
            inspector: inspector,
            state: state
        )

        group.notify(queue: ioQueue) {
            timeoutWorkItem?.cancel()
            let (result, waiters) = finalizeAndExtractWaiters(state: state)
            continuation.yield(.exited(result))
            continuation.finish()
            for waiter in waiters {
                waiter.resume(returning: result)
            }
        }

        return StreamingProcessSession(
            pid: childPID,
            identitySnapshot: snapshot,
            events: stream,
            state: state,
            inspector: inspector
        )
    }

    /// Returns `true` iff the child process is still alive AND matches its recorded identity tuple.
    public func isSameProcessAlive() -> Bool {
        let (targetPID, snapshot, exited) = state.withLock { st in
            (st.pid, st.identitySnapshot, st.processExited || st.completed)
        }
        guard !exited, targetPID > 0 else { return false }
        return inspector.isSameProcessAlive(
            pid: targetPID,
            expectedStartTimestamp: snapshot?.startTimestamp
        )
    }

    /// Writes raw bytes to the child's stdin pipe (requires `enableStdin: true`).
    public func writeStdin(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let totalCount = data.count
        var offset = 0

        while offset < totalCount {
            enum StepResult: Sendable {
                case wrote(Int)
                case retryImmediate
                case wouldBlock
                case unavailable
                case failed(Int32)
            }

            let currentOffset = offset
            let step: StepResult = state.withLock { st in
                let fd = st.stdinWriteFD
                guard fd >= 0 else { return .unavailable }
                return data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress, currentOffset < rawBuf.count else {
                        return .wrote(0)
                    }
                    let written = Darwin.write(fd, base.advanced(by: currentOffset), rawBuf.count - currentOffset)
                    if written > 0 {
                        return .wrote(written)
                    }
                    if written == 0 {
                        return .failed(EPIPE)
                    }
                    let err = errno
                    if err == EINTR {
                        return .retryImmediate
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        return .wouldBlock
                    }
                    return .failed(err)
                }
            }

            switch step {
            case .wrote(let n):
                guard n > 0 else { break }
                offset += n
            case .retryImmediate:
                continue
            case .wouldBlock:
                if ContinuousClock.now >= deadline {
                    throw StreamingProcessError.stdinWriteFailed(EAGAIN)
                }
                Thread.sleep(forTimeInterval: 0.002)
            case .unavailable:
                throw StreamingProcessError.stdinUnavailable
            case .failed(let err):
                throw StreamingProcessError.stdinWriteFailed(err)
            }
        }
    }

    /// Writes a UTF-8 line (appending `\n` if missing) to the child's stdin pipe.
    public func writeStdinLine(_ line: String) throws {
        let payload = line.hasSuffix("\n") ? line : "\(line)\n"
        try writeStdin(Data(payload.utf8))
    }

    /// Closes the parent's write end of `stdin` (triggers immediate EOF on FD-3 parent-death guards).
    public func closeStdin() {
        let fdToClose: Int32 = state.withLock { st in
            let fd = st.stdinWriteFD
            st.stdinWriteFD = -1
            return fd
        }
        Self.closeFDIfValid(fdToClose)
    }

    /// Gracefully terminates the child process group (`SIGTERM` then bounded `SIGKILL` escalation),
    /// guarded by process-exit and `ManagedProcessInspector` identity checks against PID reuse.
    public func terminate(gracePeriodMs: Int = 200) {
        closeStdin()
        Self.terminateProcessGroup(
            state: state,
            inspector: inspector,
            markCancelled: true,
            immediateKill: false,
            gracePeriodMs: gracePeriodMs
        )
    }

    /// Immediately sends `SIGKILL` to the child process group (`-pgid`) and wakes pipe draining.
    public func killImmediately() {
        closeStdin()
        Self.terminateProcessGroup(
            state: state,
            inspector: inspector,
            markCancelled: true,
            immediateKill: true,
            gracePeriodMs: 0
        )
    }

    /// Awaits process exit; cancelling the awaiting Task terminates the process group cleanly.
    public func waitUntilExited() async -> StreamingProcessExitResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let existing: StreamingProcessExitResult? = state.withLock { st in
                    if let result = st.finalResult {
                        return result
                    }
                    st.exitWaiters.append(continuation)
                    return nil
                }
                if let existing {
                    continuation.resume(returning: existing)
                }
            }
        } onCancel: {
            self.terminate()
        }
    }

    // MARK: - POSIX Spawn & Pipe Lifecycle

    private static func createSpawnPipes(enableStdin: Bool) throws -> SpawnPipes {
        var inFDs: [Int32] = [-1, -1]
        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        var wakeFDs: [Int32] = [-1, -1]

        if enableStdin {
            guard Darwin.pipe(&inFDs) == 0 else {
                throw StreamingProcessError.pipeCreationFailed(errno, "stdin")
            }
        }
        guard Darwin.pipe(&outFDs) == 0 else {
            let err = errno
            closeFDIfValid(inFDs[0]); closeFDIfValid(inFDs[1])
            throw StreamingProcessError.pipeCreationFailed(err, "stdout")
        }
        guard Darwin.pipe(&errFDs) == 0 else {
            let err = errno
            closeFDIfValid(inFDs[0]); closeFDIfValid(inFDs[1])
            closeFDIfValid(outFDs[0]); closeFDIfValid(outFDs[1])
            throw StreamingProcessError.pipeCreationFailed(err, "stderr")
        }
        guard Darwin.pipe(&wakeFDs) == 0 else {
            let err = errno
            closeFDIfValid(inFDs[0]); closeFDIfValid(inFDs[1])
            closeFDIfValid(outFDs[0]); closeFDIfValid(outFDs[1])
            closeFDIfValid(errFDs[0]); closeFDIfValid(errFDs[1])
            throw StreamingProcessError.pipeCreationFailed(err, "wake")
        }

        for fd in [inFDs[0], inFDs[1], outFDs[0], outFDs[1], errFDs[0], errFDs[1], wakeFDs[0], wakeFDs[1]] where fd >= 0 {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        if inFDs[1] >= 0 {
            _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
            let flags = fcntl(inFDs[1], F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(inFDs[1], F_SETFL, flags | O_NONBLOCK)
            }
        }
        _ = fcntl(wakeFDs[1], F_SETNOSIGPIPE, 1)
        for fd in [outFDs[0], errFDs[0], wakeFDs[0], wakeFDs[1]] {
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        return SpawnPipes(
            inReadFD: inFDs[0],
            inWriteFD: inFDs[1],
            outReadFD: outFDs[0],
            outWriteFD: outFDs[1],
            errReadFD: errFDs[0],
            errWriteFD: errFDs[1],
            wakeReadFD: wakeFDs[0],
            wakeWriteFD: wakeFDs[1]
        )
    }

    private static func spawnProcessGroupLeader(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        inReadFD: Int32,
        outWriteFD: Int32,
        errWriteFD: Int32
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        let faInitRC = posix_spawn_file_actions_init(&fileActions)
        guard faInitRC == 0 else {
            throw StreamingProcessError.spawnFailed(faInitRC, "posix_spawn_file_actions_init")
        }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        if inReadFD >= 0 {
            _ = posix_spawn_file_actions_adddup2(&fileActions, inReadFD, STDIN_FILENO)
        } else {
            _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        _ = posix_spawn_file_actions_adddup2(&fileActions, outWriteFD, STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, errWriteFD, STDERR_FILENO)

        var attr: posix_spawnattr_t?
        let attrInitRC = posix_spawnattr_init(&attr)
        guard attrInitRC == 0 else {
            throw StreamingProcessError.spawnFailed(attrInitRC, "posix_spawnattr_init")
        }
        defer { _ = posix_spawnattr_destroy(&attr) }

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        _ = posix_spawnattr_setsigmask(&attr, &emptyMask)

        var defaultSigs = sigset_t()
        sigemptyset(&defaultSigs)
        sigaddset(&defaultSigs, SIGPIPE)
        _ = posix_spawnattr_setsigdefault(&attr, &defaultSigs)

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        _ = posix_spawnattr_setflags(&attr, flags)
        _ = posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executable.path] + arguments
        var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argvPtrs.append(nil)
        defer {
            for ptr in argvPtrs {
                if let ptr { free(ptr) }
            }
        }

        let envDict = environment ?? ProcessInfo.processInfo.environment
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        var envPtrs: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envPtrs.append(nil)
        defer {
            for ptr in envPtrs {
                if let ptr { free(ptr) }
            }
        }

        var childPID: pid_t = 0
        let spawnRC = executable.path.withCString { pathCStr in
            posix_spawn(&childPID, pathCStr, &fileActions, &attr, &argvPtrs, &envPtrs)
        }
        guard spawnRC == 0, childPID > 0 else {
            throw StreamingProcessError.spawnFailed(spawnRC, executable.lastPathComponent)
        }
        return childPID
    }

    private static func startWaitPID(
        pid: pid_t,
        group: DispatchGroup,
        state: OSAllocatedUnfairLock<SessionState>
    ) {
        group.enter()
        ioQueue.async {
            defer { group.leave() }
            var status: Int32 = 0
            while true {
                let rc = waitpid(pid, &status, 0)
                if rc < 0 && errno == EINTR {
                    continue
                }
                let exitCode: Int32
                if rc == pid {
                    if (status & 0x7f) == 0 {
                        exitCode = (status >> 8) & 0xff
                    } else {
                        exitCode = 128 + (status & 0x7f)
                    }
                } else {
                    exitCode = -1
                }
                state.withLock { st in
                    st.exitCode = exitCode
                    st.processExited = true
                }
                break
            }
        }
    }

    private static func startPipeDrain(
        outReadFD: Int32,
        errReadFD: Int32,
        wakeReadFD: Int32,
        configuration: StreamingProcessConfiguration,
        continuation: AsyncStream<StreamingProcessEvent>.Continuation,
        inspector: ManagedProcessInspector,
        group: DispatchGroup,
        state: OSAllocatedUnfairLock<SessionState>
    ) {
        group.enter()
        ioQueue.async {
            defer {
                closeFDIfValid(outReadFD)
                closeFDIfValid(errReadFD)
                state.withLock { st in
                    if st.wakeWriteFD >= 0 {
                        _ = Darwin.close(st.wakeWriteFD)
                        st.wakeWriteFD = -1
                    }
                    if st.wakeReadFD >= 0 {
                        _ = Darwin.close(st.wakeReadFD)
                        st.wakeReadFD = -1
                    }
                }
                group.leave()
            }

            var outOpen = true
            var errOpen = true
            var outPending = Data()
            var errPending = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let triggerBytes = Data(configuration.oauthTriggerPhrase.utf8)
            let checkOAuth = configuration.abortOnNonInteractiveOAuthPrompt && !triggerBytes.isEmpty
            let maxLineBytes = configuration.maxLineBufferBytes

            func emitCompletedLines(from pending: inout Data, isStderr: Bool) {
                var cursor = pending.startIndex
                while let nlIndex = pending[cursor...].firstIndex(of: 0x0A) {
                    var lineSlice = pending[cursor..<nlIndex]
                    if lineSlice.last == 0x0D {
                        lineSlice = lineSlice.dropLast()
                    }
                    let line = String(decoding: lineSlice, as: UTF8.self)
                    continuation.yield(isStderr ? .stderrLine(line) : .stdoutLine(line))
                    cursor = pending.index(after: nlIndex)
                }
                if cursor == pending.endIndex {
                    pending.removeAll(keepingCapacity: true)
                } else if cursor > pending.startIndex {
                    pending.removeSubrange(..<cursor)
                }
                if pending.count > maxLineBytes {
                    let overflowLine = String(decoding: pending, as: UTF8.self)
                    pending.removeAll(keepingCapacity: true)
                    continuation.yield(isStderr ? .stderrLine(overflowLine) : .stdoutLine(overflowLine))
                }
            }

            func flushRemainder(_ pending: inout Data, isStderr: Bool) {
                guard !pending.isEmpty else { return }
                var slice = pending[...]
                if slice.last == 0x0D {
                    slice = slice.dropLast()
                }
                let line = String(decoding: slice, as: UTF8.self)
                pending.removeAll(keepingCapacity: false)
                continuation.yield(isStderr ? .stderrLine(line) : .stdoutLine(line))
            }

            func drainNonBlocking(fd: Int32, pending: inout Data, isStderr: Bool) -> (stillOpen: Bool, oauthTriggered: Bool) {
                var oauthTriggered = false
                while true {
                    let n = Darwin.read(fd, &buffer, buffer.count)
                    if n > 0 {
                        pending.append(buffer, count: n)
                        if isStderr && checkOAuth && pending.range(of: triggerBytes) != nil {
                            oauthTriggered = true
                        }
                        emitCompletedLines(from: &pending, isStderr: isStderr)
                        if oauthTriggered {
                            return (false, true)
                        }
                    } else if n == 0 {
                        flushRemainder(&pending, isStderr: isStderr)
                        return (false, oauthTriggered)
                    } else {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            return (true, oauthTriggered)
                        }
                        flushRemainder(&pending, isStderr: isStderr)
                        return (false, oauthTriggered)
                    }
                }
            }

            while outOpen || errOpen {
                var pfds: [pollfd] = []
                pfds.reserveCapacity(3)
                var outIndex: Int?
                var errIndex: Int?

                if outOpen {
                    outIndex = pfds.count
                    pfds.append(pollfd(fd: outReadFD, events: Int16(POLLIN), revents: 0))
                }
                if errOpen {
                    errIndex = pfds.count
                    pfds.append(pollfd(fd: errReadFD, events: Int16(POLLIN), revents: 0))
                }
                let wakeIndex = pfds.count
                pfds.append(pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0))

                let ready = pfds.withUnsafeMutableBufferPointer { buf in
                    Darwin.poll(buf.baseAddress, nfds_t(buf.count), -1)
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }

                let interested = Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)
                if let idx = outIndex, (pfds[idx].revents & interested) != 0 {
                    let res = drainNonBlocking(fd: outReadFD, pending: &outPending, isStderr: false)
                    outOpen = res.stillOpen
                }
                if let idx = errIndex, (pfds[idx].revents & interested) != 0 {
                    let res = drainNonBlocking(fd: errReadFD, pending: &errPending, isStderr: true)
                    errOpen = res.stillOpen
                    if res.oauthTriggered {
                        flushRemainder(&errPending, isStderr: true)
                        logger.warning("Non-interactive OAuth prompt detected on stderr; sending immediate SIGKILL to process group")
                        state.withLock { st in
                            st.oauthPromptDetected = true
                        }
                        terminateProcessGroup(
                            state: state,
                            inspector: inspector,
                            markCancelled: false,
                            immediateKill: true,
                            gracePeriodMs: 0
                        )
                        break
                    }
                }
                if (pfds[wakeIndex].revents & interested) != 0 {
                    if outOpen {
                        _ = drainNonBlocking(fd: outReadFD, pending: &outPending, isStderr: false)
                        flushRemainder(&outPending, isStderr: false)
                    }
                    if errOpen {
                        _ = drainNonBlocking(fd: errReadFD, pending: &errPending, isStderr: true)
                        flushRemainder(&errPending, isStderr: true)
                    }
                    break
                }
            }
        }
    }

    private static func scheduleTimeoutIfNeeded(
        timeout: Duration?,
        executablePath: String,
        inspector: ManagedProcessInspector,
        state: OSAllocatedUnfairLock<SessionState>
    ) -> DispatchWorkItem? {
        guard let timeout else { return nil }
        let ms = durationToMilliseconds(timeout)
        let item = DispatchWorkItem {
            let shouldKill = state.withLock { st -> Bool in
                guard !st.completed else { return false }
                st.timedOut = true
                return true
            }
            if shouldKill {
                logger.warning("Streaming subprocess timed out after \(ms)ms: \(URL(fileURLWithPath: executablePath).lastPathComponent, privacy: .public)")
                terminateProcessGroup(
                    state: state,
                    inspector: inspector,
                    markCancelled: false,
                    immediateKill: false,
                    gracePeriodMs: 200
                )
            }
        }
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        return item
    }

    private static func terminateProcessGroup(
        state: OSAllocatedUnfairLock<SessionState>,
        inspector: ManagedProcessInspector,
        markCancelled: Bool,
        immediateKill: Bool,
        gracePeriodMs: Int
    ) {
        let decision: (pid: pid_t, snapshot: ProcessIdentitySnapshot?, shouldSignal: Bool) = state.withLock { st in
            if markCancelled {
                st.cancelled = true
            }
            if st.stdinWriteFD >= 0 {
                _ = Darwin.close(st.stdinWriteFD)
                st.stdinWriteFD = -1
            }
            guard !st.completed && st.pid > 0 else {
                return (0, nil, false)
            }
            if st.terminating && !immediateKill {
                return (0, nil, false)
            }
            st.terminating = true
            return (st.pid, st.identitySnapshot, true)
        }

        guard decision.shouldSignal, decision.pid > 0 else { return }

        // Fail-closed PID-reuse check when a launch identity snapshot was captured.
        if let expected = decision.snapshot,
           let live = inspector.inspect(pid: decision.pid),
           live.uid != expected.uid || live.startTimestamp != expected.startTimestamp
        {
            logger.warning("Refused signaling PID \(decision.pid, privacy: .public) due to identity mismatch (PID reuse detected)")
            wakePollLoopLocked(state: state)
            return
        }

        if immediateKill {
            _ = kill(-decision.pid, SIGKILL)
            wakePollLoopLocked(state: state)
            return
        }

        let termRC = kill(-decision.pid, SIGTERM)
        if termRC != 0 && errno == ESRCH {
            let leaderExited = state.withLock { $0.processExited }
            if leaderExited {
                wakePollLoopLocked(state: state)
                return
            }
        }
        let clampedGrace = min(max(gracePeriodMs, 50), 5_000)
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(clampedGrace)) {
            let escalation: (pid: pid_t, snapshot: ProcessIdentitySnapshot?)? = state.withLock { st in
                guard !st.completed && st.pid > 0 else { return nil }
                return (st.pid, st.identitySnapshot)
            }
            guard let escalation else { return }
            if let expected = escalation.snapshot,
               let live = inspector.inspect(pid: escalation.pid),
               live.uid != expected.uid || live.startTimestamp != expected.startTimestamp
            {
                wakePollLoopLocked(state: state)
                return
            }
            _ = kill(-escalation.pid, SIGKILL)
            wakePollLoopLocked(state: state)
        }
    }

    private static func wakePollLoopLocked(state: OSAllocatedUnfairLock<SessionState>) {
        state.withLock { st in
            guard !st.completed, st.wakeWriteFD >= 0 else { return }
            var byte: UInt8 = 1
            _ = Darwin.write(st.wakeWriteFD, &byte, 1)
        }
    }

    private static func finalizeAndExtractWaiters(
        state: OSAllocatedUnfairLock<SessionState>
    ) -> (StreamingProcessExitResult, [CheckedContinuation<StreamingProcessExitResult, Never>]) {
        state.withLock { st in
            st.completed = true
            if st.stdinWriteFD >= 0 {
                _ = Darwin.close(st.stdinWriteFD)
                st.stdinWriteFD = -1
            }
            if st.wakeWriteFD >= 0 {
                _ = Darwin.close(st.wakeWriteFD)
                st.wakeWriteFD = -1
            }
            if st.wakeReadFD >= 0 {
                _ = Darwin.close(st.wakeReadFD)
                st.wakeReadFD = -1
            }
            let effectiveCode: Int32 = (st.timedOut || st.cancelled || st.oauthPromptDetected) ? -1 : st.exitCode
            let result = StreamingProcessExitResult(
                exitCode: effectiveCode,
                timedOut: st.timedOut,
                oauthPromptDetected: st.oauthPromptDetected,
                cancelled: st.cancelled
            )
            st.finalResult = result
            let waiters = st.exitWaiters
            st.exitWaiters.removeAll(keepingCapacity: false)
            return (result, waiters)
        }
    }

    private static func closeFDIfValid(_ fd: Int32) {
        if fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    private static func durationToMilliseconds(_ duration: Duration) -> Int {
        let clampedSeconds = min(max(duration.components.seconds, 0), 86_400)
        let subsecMs = max(duration.components.attoseconds, 0) / 1_000_000_000_000_000
        return max(1, Int(clampedSeconds) * 1_000 + Int(subsecMs))
    }
}
