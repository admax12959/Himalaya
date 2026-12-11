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

/// Non-blocking subprocess runner that spawns each child in its own process group (`POSIX_SPAWN_SETPGROUP`)
/// and concurrently drains stdout/stderr on dedicated GCD I/O queues with a self-pipe wake mechanism.
/// Eliminates 64 KB pipe deadlocks, prevents blocking the Swift Cooperative Thread Pool, and guarantees
/// bounded convergence even when grandchildren inherit stdout/stderr pipe descriptors.
public enum AsyncProcessRunner {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "AsyncProcessRunner")
    private static let ioQueue = DispatchQueue(
        label: "dev.himalaya.infra.process.io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let killEscalationGraceMs: Int = 200

    private struct ExecutionState: Sendable {
        var stdoutData = Data()
        var stderrData = Data()
        var exitCode: Int32 = -1
        var pid: pid_t = 0
        var wakeReadFD: Int32 = -1
        var wakeWriteFD: Int32 = -1
        var launched = false
        var processExited = false
        var completed = false
        var cancelled = false
        var timedOut = false
        var terminating = false
    }

    private struct SpawnPipes {
        let outReadFD: Int32
        let outWriteFD: Int32
        let errReadFD: Int32
        let errWriteFD: Int32
        let wakeReadFD: Int32
        let wakeWriteFD: Int32

        func closeAll() {
            closeFDIfValid(outReadFD)
            closeFDIfValid(outWriteFD)
            closeFDIfValid(errReadFD)
            closeFDIfValid(errWriteFD)
            closeFDIfValid(wakeReadFD)
            closeFDIfValid(wakeWriteFD)
        }
    }

    /// Runs a subprocess asynchronously without blocking Swift's cooperative executor threads.
    /// Supports cooperative Task cancellation and optional wall-clock timeout with full process-group teardown.
    public static func run(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: Duration? = nil
    ) async -> SubprocessOutput {
        let state = OSAllocatedUnfairLock(initialState: ExecutionState())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let abortEarly = state.withLock { st -> Bool in
                    if st.cancelled || Task.isCancelled {
                        st.cancelled = true
                        st.completed = true
                        return true
                    }
                    return false
                }
                if abortEarly {
                    continuation.resume(returning: SubprocessOutput(exitCode: -1, stdout: "", stderr: "Cancelled"))
                    return
                }

                let pipes: SpawnPipes
                do {
                    pipes = try createSpawnPipes()
                } catch {
                    state.withLock { $0.completed = true }
                    logger.error("Failed creating pipes for \(executable.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
                    continuation.resume(returning: SubprocessOutput(
                        exitCode: -1,
                        stdout: "",
                        stderr: error.localizedDescription
                    ))
                    return
                }

                let pid: pid_t
                do {
                    pid = try spawnProcessGroupLeader(
                        executable: executable,
                        arguments: arguments,
                        environment: environment,
                        outWriteFD: pipes.outWriteFD,
                        errWriteFD: pipes.errWriteFD
                    )
                } catch {
                    pipes.closeAll()
                    state.withLock { $0.completed = true }
                    logger.error("Failed to launch \(executable.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
                    continuation.resume(returning: SubprocessOutput(
                        exitCode: -1,
                        stdout: "",
                        stderr: error.localizedDescription
                    ))
                    return
                }

                // Parent closes write ends immediately so EOF arrives once child + grandchildren close them.
                closeFDIfValid(pipes.outWriteFD)
                closeFDIfValid(pipes.errWriteFD)

                let cancelledDuringLaunch = state.withLock { st -> Bool in
                    st.pid = pid
                    st.wakeReadFD = pipes.wakeReadFD
                    st.wakeWriteFD = pipes.wakeWriteFD
                    st.launched = true
                    return st.cancelled
                }

                let group = DispatchGroup()
                startWaitPID(pid: pid, group: group, state: state)
                startPipeDrain(
                    outReadFD: pipes.outReadFD,
                    errReadFD: pipes.errReadFD,
                    wakeReadFD: pipes.wakeReadFD,
                    group: group,
                    state: state
                )

                if cancelledDuringLaunch {
                    terminateProcessGroup(state: state)
                }

                let timeoutWorkItem = scheduleTimeoutIfNeeded(
                    timeout: timeout,
                    executablePath: executable.path,
                    state: state
                )

                group.notify(queue: ioQueue) {
                    timeoutWorkItem?.cancel()
                    let output = finalizeAndBuildOutput(from: state)
                    continuation.resume(returning: output)
                }
            }
        } onCancel: {
            let shouldTerminate = state.withLock { st -> Bool in
                st.cancelled = true
                return st.launched && !st.completed
            }
            if shouldTerminate {
                terminateProcessGroup(state: state)
            }
        }
    }

    /// Synchronous subprocess execution with concurrent stdout/stderr pipe draining (no 64 KB pipe deadlock)
    /// and bounded process-group teardown on timeout.
    /// Intended only for synchronous call sites that run outside the Swift cooperative pool.
    public static func runSync(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: Duration? = nil
    ) -> SubprocessOutput {
        let state = OSAllocatedUnfairLock(initialState: ExecutionState())

        let pipes: SpawnPipes
        do {
            pipes = try createSpawnPipes()
        } catch {
            state.withLock { $0.completed = true }
            logger.error("Failed creating pipes for \(executable.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
            return SubprocessOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let pid: pid_t
        do {
            pid = try spawnProcessGroupLeader(
                executable: executable,
                arguments: arguments,
                environment: environment,
                outWriteFD: pipes.outWriteFD,
                errWriteFD: pipes.errWriteFD
            )
        } catch {
            pipes.closeAll()
            state.withLock { $0.completed = true }
            logger.error("Failed to launch \(executable.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
            return SubprocessOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        closeFDIfValid(pipes.outWriteFD)
        closeFDIfValid(pipes.errWriteFD)

        state.withLock { st in
            st.pid = pid
            st.wakeReadFD = pipes.wakeReadFD
            st.wakeWriteFD = pipes.wakeWriteFD
            st.launched = true
        }

        let group = DispatchGroup()
        startWaitPID(pid: pid, group: group, state: state)
        startPipeDrain(
            outReadFD: pipes.outReadFD,
            errReadFD: pipes.errReadFD,
            wakeReadFD: pipes.wakeReadFD,
            group: group,
            state: state
        )

        let timeoutWorkItem = scheduleTimeoutIfNeeded(
            timeout: timeout,
            executablePath: executable.path,
            state: state
        )

        group.wait()
        timeoutWorkItem?.cancel()
        return finalizeAndBuildOutput(from: state)
    }

    // MARK: - POSIX Spawn & Pipe Lifecycle

    private static func createSpawnPipes() throws -> SpawnPipes {
        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        var wakeFDs: [Int32] = [-1, -1]

        guard Darwin.pipe(&outFDs) == 0 else {
            throw posixError(errno, context: "pipe(stdout)")
        }
        guard Darwin.pipe(&errFDs) == 0 else {
            let err = errno
            closeFDIfValid(outFDs[0]); closeFDIfValid(outFDs[1])
            throw posixError(err, context: "pipe(stderr)")
        }
        guard Darwin.pipe(&wakeFDs) == 0 else {
            let err = errno
            closeFDIfValid(outFDs[0]); closeFDIfValid(outFDs[1])
            closeFDIfValid(errFDs[0]); closeFDIfValid(errFDs[1])
            throw posixError(err, context: "pipe(wake)")
        }

        for fd in [outFDs[0], outFDs[1], errFDs[0], errFDs[1], wakeFDs[0], wakeFDs[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        _ = fcntl(wakeFDs[1], F_SETNOSIGPIPE, 1)
        for fd in [outFDs[0], errFDs[0], wakeFDs[0], wakeFDs[1]] {
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        return SpawnPipes(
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
        outWriteFD: Int32,
        errWriteFD: Int32
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        let faInitRC = posix_spawn_file_actions_init(&fileActions)
        guard faInitRC == 0 else {
            throw posixError(faInitRC, context: "posix_spawn_file_actions_init")
        }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_adddup2(&fileActions, outWriteFD, STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, errWriteFD, STDERR_FILENO)

        var attr: posix_spawnattr_t?
        let attrInitRC = posix_spawnattr_init(&attr)
        guard attrInitRC == 0 else {
            throw posixError(attrInitRC, context: "posix_spawnattr_init")
        }
        defer { _ = posix_spawnattr_destroy(&attr) }

        var defaultSigs = sigset_t()
        sigemptyset(&defaultSigs)
        sigaddset(&defaultSigs, SIGPIPE)
        _ = posix_spawnattr_setsigdefault(&attr, &defaultSigs)

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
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
            throw posixError(spawnRC, context: "posix_spawn(\(executable.path))")
        }
        return childPID
    }

    private static func startWaitPID(
        pid: pid_t,
        group: DispatchGroup,
        state: OSAllocatedUnfairLock<ExecutionState>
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
                        exitCode = status & 0x7f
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
        group: DispatchGroup,
        state: OSAllocatedUnfairLock<ExecutionState>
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
            var stdoutData = Data()
            var stderrData = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)

            func drainNonBlocking(fd: Int32, into data: inout Data) -> Bool {
                while true {
                    let n = Darwin.read(fd, &buffer, buffer.count)
                    if n > 0 {
                        data.append(buffer, count: n)
                    } else if n == 0 {
                        return false
                    } else {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            return true
                        }
                        return false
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
                    outOpen = drainNonBlocking(fd: outReadFD, into: &stdoutData)
                }
                if let idx = errIndex, (pfds[idx].revents & interested) != 0 {
                    errOpen = drainNonBlocking(fd: errReadFD, into: &stderrData)
                }
                if (pfds[wakeIndex].revents & interested) != 0 {
                    // Forced teardown signaled (e.g., timeout/cancel with stubborn grandchild holding write ends).
                    // Perform one final non-blocking drain of buffered output, then exit promptly.
                    if outOpen {
                        _ = drainNonBlocking(fd: outReadFD, into: &stdoutData)
                    }
                    if errOpen {
                        _ = drainNonBlocking(fd: errReadFD, into: &stderrData)
                    }
                    break
                }
            }

            let finalStdout = stdoutData
            let finalStderr = stderrData
            state.withLock { st in
                st.stdoutData = finalStdout
                st.stderrData = finalStderr
            }
        }
    }

    private static func scheduleTimeoutIfNeeded(
        timeout: Duration?,
        executablePath: String,
        state: OSAllocatedUnfairLock<ExecutionState>
    ) -> DispatchWorkItem? {
        guard let timeout else { return nil }
        let ms = durationToMilliseconds(timeout)
        let item = DispatchWorkItem {
            let shouldKill = state.withLock { st -> Bool in
                guard st.launched && !st.completed else { return false }
                st.timedOut = true
                return true
            }
            if shouldKill {
                logger.warning("Subprocess timed out after \(ms)ms: \(executablePath, privacy: .public)")
                terminateProcessGroup(state: state)
            }
        }
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        return item
    }

    private static func terminateProcessGroup(
        state: OSAllocatedUnfairLock<ExecutionState>
    ) {
        let targetPID: pid_t? = state.withLock { st in
            guard st.launched && !st.completed && !st.terminating && st.pid > 0 else {
                return nil
            }
            st.terminating = true
            return st.pid
        }
        guard let pid = targetPID else { return }

        // Signal the isolated child process group (-pid) so both child and any grandchildren receive SIGTERM.
        _ = kill(-pid, SIGTERM)

        ioQueue.asyncAfter(deadline: .now() + .milliseconds(killEscalationGraceMs)) {
            state.withLock { st in
                guard !st.completed else { return }
                if st.pid > 0 {
                    _ = kill(-st.pid, SIGKILL)
                }
                if st.wakeWriteFD >= 0 {
                    var byte: UInt8 = 1
                    _ = Darwin.write(st.wakeWriteFD, &byte, 1)
                }
            }
        }
    }

    private static func finalizeAndBuildOutput(
        from state: OSAllocatedUnfairLock<ExecutionState>
    ) -> SubprocessOutput {
        let snapshot: ExecutionState = state.withLock { st in
            st.completed = true
            if st.wakeWriteFD >= 0 {
                _ = Darwin.close(st.wakeWriteFD)
                st.wakeWriteFD = -1
            }
            if st.wakeReadFD >= 0 {
                _ = Darwin.close(st.wakeReadFD)
                st.wakeReadFD = -1
            }
            return st
        }
        let stdout = String(data: snapshot.stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: snapshot.stderrData, encoding: .utf8) ?? ""
        let exitCode: Int32 = (snapshot.timedOut || snapshot.cancelled) ? -1 : snapshot.exitCode
        return SubprocessOutput(
            exitCode: exitCode,
            stdout: stdout,
            stderr: stderr,
            timedOut: snapshot.timedOut
        )
    }

    private static func closeFDIfValid(_ fd: Int32) {
        if fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    private static func posixError(_ code: Int32, context: String) -> NSError {
        let message = String(cString: strerror(code))
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "\(context): \(message)"]
        )
    }

    private static func durationToMilliseconds(_ duration: Duration) -> Int {
        let clampedSeconds = min(max(duration.components.seconds, 0), 86_400)
        let subsecMs = max(duration.components.attoseconds, 0) / 1_000_000_000_000_000
        return max(1, Int(clampedSeconds) * 1_000 + Int(subsecMs))
    }
}
