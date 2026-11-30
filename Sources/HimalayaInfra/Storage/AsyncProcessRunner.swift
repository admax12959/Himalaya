public import Foundation
import Darwin
import os

/// Captured result of a subprocess execution.
public struct SubprocessOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

/// Non-blocking subprocess runner that concurrently drains stdout and stderr on dedicated GCD I/O queues.
/// Eliminates 64 KB pipe deadlocks and prevents blocking the Swift Cooperative Thread Pool.
public enum AsyncProcessRunner {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "AsyncProcessRunner")
    private static let ioQueue = DispatchQueue(
        label: "dev.himalaya.infra.process.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private struct ExecutionState: Sendable {
        var stdoutData = Data()
        var stderrData = Data()
        var exitCode: Int32 = -1
        var launched = false
        var terminated = false
        var cancelled = false
        var timedOut = false
    }

    /// Runs a subprocess asynchronously without blocking Swift's cooperative executor threads.
    /// Supports cooperative Task cancellation and optional wall-clock timeout.
    public static func run(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: Duration? = nil
    ) async -> SubprocessOutput {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let state = OSAllocatedUnfairLock(initialState: ExecutionState())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let abortEarly = state.withLock { st -> Bool in
                    if st.cancelled || Task.isCancelled {
                        st.cancelled = true
                        st.terminated = true
                        return true
                    }
                    return false
                }
                if abortEarly {
                    closeReadHandle(outPipe.fileHandleForReading, stream: "stdout")
                    closeReadHandle(errPipe.fileHandleForReading, stream: "stderr")
                    continuation.resume(returning: SubprocessOutput(exitCode: -1, stdout: "", stderr: "Cancelled"))
                    return
                }

                let group = DispatchGroup()
                group.enter()

                proc.terminationHandler = { terminatedProc in
                    state.withLock {
                        $0.exitCode = terminatedProc.terminationStatus
                        $0.terminated = true
                    }
                    group.leave()
                }

                do {
                    try proc.run()
                } catch {
                    proc.terminationHandler = nil
                    state.withLock { $0.terminated = true }
                    group.leave()
                    closeReadHandle(outPipe.fileHandleForReading, stream: "stdout")
                    closeReadHandle(errPipe.fileHandleForReading, stream: "stderr")
                    logger.error("Failed to launch \(executable.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: SubprocessOutput(
                        exitCode: -1,
                        stdout: "",
                        stderr: error.localizedDescription
                    ))
                    return
                }

                let cancelledDuringLaunch = state.withLock { st -> Bool in
                    st.launched = true
                    return st.cancelled
                }
                if cancelledDuringLaunch {
                    terminateProcess(proc, state: state)
                }

                let timeoutWorkItem = scheduleTimeoutIfNeeded(
                    timeout: timeout,
                    executablePath: executable.path,
                    proc: proc,
                    state: state
                )

                drainPipesConcurrently(outPipe: outPipe, errPipe: errPipe, group: group, state: state)

                group.notify(queue: ioQueue) {
                    timeoutWorkItem?.cancel()
                    proc.terminationHandler = nil
                    continuation.resume(returning: buildOutput(from: state))
                }
            }
        } onCancel: {
            let shouldTerminate = state.withLock { st -> Bool in
                st.cancelled = true
                return st.launched && !st.terminated
            }
            if shouldTerminate {
                terminateProcess(proc, state: state)
            }
        }
    }

    /// Synchronous subprocess execution with concurrent stdout/stderr pipe draining (no 64 KB pipe deadlock).
    /// Intended only for synchronous APIs (such as `RuntimeBuilder.buildIsolatedCopy`) that run outside the cooperative pool.
    public static func runSync(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: Duration? = nil
    ) -> SubprocessOutput {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let state = OSAllocatedUnfairLock(initialState: ExecutionState())
        let group = DispatchGroup()
        group.enter()

        proc.terminationHandler = { terminatedProc in
            state.withLock {
                $0.exitCode = terminatedProc.terminationStatus
                $0.terminated = true
            }
            group.leave()
        }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            state.withLock { $0.terminated = true }
            group.leave()
            closeReadHandle(outPipe.fileHandleForReading, stream: "stdout")
            closeReadHandle(errPipe.fileHandleForReading, stream: "stderr")
            logger.error("Failed to launch \(executable.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return SubprocessOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        state.withLock { $0.launched = true }

        let timeoutWorkItem = scheduleTimeoutIfNeeded(
            timeout: timeout,
            executablePath: executable.path,
            proc: proc,
            state: state
        )

        drainPipesConcurrently(outPipe: outPipe, errPipe: errPipe, group: group, state: state)

        group.wait()
        timeoutWorkItem?.cancel()
        proc.terminationHandler = nil
        return buildOutput(from: state)
    }

    // MARK: - Internal Helpers

    private static func drainPipesConcurrently(
        outPipe: Pipe,
        errPipe: Pipe,
        group: DispatchGroup,
        state: OSAllocatedUnfairLock<ExecutionState>
    ) {
        group.enter()
        ioQueue.async {
            let data = readAllAndClose(outPipe.fileHandleForReading, stream: "stdout")
            state.withLock { $0.stdoutData = data }
            group.leave()
        }

        group.enter()
        ioQueue.async {
            let data = readAllAndClose(errPipe.fileHandleForReading, stream: "stderr")
            state.withLock { $0.stderrData = data }
            group.leave()
        }
    }

    private static func scheduleTimeoutIfNeeded(
        timeout: Duration?,
        executablePath: String,
        proc: Process,
        state: OSAllocatedUnfairLock<ExecutionState>
    ) -> DispatchWorkItem? {
        guard let timeout else { return nil }
        let ms = durationToMilliseconds(timeout)
        let item = DispatchWorkItem {
            let shouldKill = state.withLock { st -> Bool in
                guard !st.terminated else { return false }
                st.timedOut = true
                return true
            }
            if shouldKill {
                logger.warning("Subprocess timed out after \(ms)ms: \(executablePath, privacy: .public)")
                terminateProcess(proc, state: state)
            }
        }
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        return item
    }

    private static func terminateProcess(
        _ proc: Process,
        state: OSAllocatedUnfairLock<ExecutionState>
    ) {
        proc.terminate()
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(500)) {
            let stillAlive = state.withLock { !$0.terminated }
            if stillAlive && proc.isRunning {
                let pid = proc.processIdentifier
                if pid > 0 {
                    _ = kill(pid, SIGKILL)
                }
            }
        }
    }

    private static func readAllAndClose(_ handle: FileHandle, stream: String) -> Data {
        defer { closeReadHandle(handle, stream: stream) }
        do {
            return try handle.readToEnd() ?? Data()
        } catch {
            logger.error("Failed reading subprocess \(stream, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return Data()
        }
    }

    private static func closeReadHandle(_ handle: FileHandle, stream: String) {
        do {
            try handle.close()
        } catch {
            logger.debug("Failed closing subprocess \(stream, privacy: .public) handle: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func buildOutput(from state: OSAllocatedUnfairLock<ExecutionState>) -> SubprocessOutput {
        let snapshot = state.withLock { $0 }
        let stdout = String(data: snapshot.stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: snapshot.stderrData, encoding: .utf8) ?? ""
        let exitCode: Int32 = snapshot.timedOut ? -1 : snapshot.exitCode
        return SubprocessOutput(
            exitCode: exitCode,
            stdout: stdout,
            stderr: stderr,
            timedOut: snapshot.timedOut
        )
    }

    private static func durationToMilliseconds(_ duration: Duration) -> Int {
        let clampedSeconds = min(max(duration.components.seconds, 0), 86_400)
        let subsecMs = max(duration.components.attoseconds, 0) / 1_000_000_000_000_000
        return max(1, Int(clampedSeconds) * 1_000 + Int(subsecMs))
    }
}
