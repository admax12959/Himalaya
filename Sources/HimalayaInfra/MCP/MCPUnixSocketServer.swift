public import Foundation
public import HimalayaCore
import Darwin
import os

public enum MCPTransportError: LocalizedError, Sendable, Equatable {
    case socketPathTooLong(String)
    case socketCreateFailed(Int32)
    case socketBindFailed(Int32, String)
    case socketListenFailed(Int32)
    case socketPermissionFailed(Int32)
    case serverUnavailable(String)
    case frameTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Unix socket path exceeds macOS 103-byte limit: \(path)"
        case .socketCreateFailed(let code):
            return "Failed creating Unix socket (errno \(code))"
        case .socketBindFailed(let code, let path):
            return "Failed binding Unix socket at \(path) (errno \(code))"
        case .socketListenFailed(let code):
            return "Failed listening on Unix socket (errno \(code))"
        case .socketPermissionFailed(let code):
            return "Failed setting 0600 permissions on Unix socket (errno \(code))"
        case .serverUnavailable(let detail):
            return detail
        case .frameTooLarge(let limit):
            return "MCP JSON-RPC frame exceeded \(limit) bytes"
        }
    }
}

public enum MCPServerLifecyclePhase: Sendable, Equatable {
    case stopped
    case running(socketPath: String)
    case failed(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Local same-UID Unix domain socket server hosting newline-delimited JSON-RPC 2.0 MCP sessions.
/// Enforces `0o600` socket file mode and `getpeereid` UID verification on every accepted peer.
public final class MCPUnixSocketServer: Sendable {
    public static let maxFrameBytes: Int = 4 * 1024 * 1024
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "MCPUnixSocketServer")

    private struct State {
        var listenFD: Int32 = -1
        var isRunning: Bool = false
        var activeClientFDs: Set<Int32> = []
        var activeClientTasks: [UUID: Task<Void, Never>] = [:]
    }

    public let socketURL: URL
    private let router: MCPServerRouter
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let acceptQueue = DispatchQueue(label: "dev.himalaya.mcp.unix.accept", qos: .userInitiated)

    public init(socketURL: URL, router: MCPServerRouter) {
        self.socketURL = socketURL.standardizedFileURL
        self.router = router
    }

    public var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    public func start() throws {
        if state.withLock({ $0.isRunning }) {
            return
        }

        let path = socketURL.path
        let pathBytes = Array(path.utf8)
        // sockaddr_un.sun_path on macOS is 104 bytes including NUL terminator.
        guard !pathBytes.isEmpty, pathBytes.count < 104 else {
            throw MCPTransportError.socketPathTooLong(path)
        }

        let parentDir = socketURL.deletingLastPathComponent()
        try AtomicFileStore.rejectIfSymlink(at: parentDir)
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try AtomicFileStore.rejectIfSymlink(at: socketURL)

        var existingStat = stat()
        if lstat(path, &existingStat) == 0 {
            if (existingStat.st_mode & S_IFMT) == S_IFSOCK {
                _ = Darwin.unlink(path)
            } else {
                throw MCPTransportError.socketBindFailed(EEXIST, path)
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCPTransportError.socketCreateFailed(errno)
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: 104) { cStr in
                for (index, byte) in pathBytes.enumerated() {
                    cStr[index] = CChar(bitPattern: byte)
                }
                cStr[pathBytes.count] = 0
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw MCPTransportError.socketBindFailed(err, path)
        }

        guard Darwin.chmod(path, 0o600) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(path)
            throw MCPTransportError.socketPermissionFailed(err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(path)
            throw MCPTransportError.socketListenFailed(err)
        }

        state.withLock { st in
            st.listenFD = fd
            st.isRunning = true
        }

        let expectedUID = Darwin.getuid()
        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd, expectedUID: expectedUID)
        }
        Self.logger.info("MCP Unix socket server started")
    }

    public func stop() {
        let snapshot: (listenFD: Int32, clients: [Int32], tasks: [Task<Void, Never>], wasRunning: Bool) = state.withLock { st in
            let listenFD = st.listenFD
            let clients = Array(st.activeClientFDs)
            let tasks = Array(st.activeClientTasks.values)
            let wasRunning = st.isRunning
            st.listenFD = -1
            st.isRunning = false
            st.activeClientFDs.removeAll()
            st.activeClientTasks.removeAll()
            return (listenFD, clients, tasks, wasRunning)
        }

        guard snapshot.wasRunning || snapshot.listenFD >= 0 else { return }

        if snapshot.listenFD >= 0 {
            _ = Darwin.shutdown(snapshot.listenFD, SHUT_RDWR)
            _ = Darwin.close(snapshot.listenFD)
        }
        for clientFD in snapshot.clients {
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            _ = Darwin.close(clientFD)
        }
        for task in snapshot.tasks {
            task.cancel()
        }

        var st = stat()
        if lstat(socketURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
            _ = Darwin.unlink(socketURL.path)
        }
        Self.logger.info("MCP Unix socket server stopped")
    }

    deinit {
        stop()
    }

    private func acceptLoop(listenFD: Int32, expectedUID: uid_t) {
        while true {
            var clientAddr = sockaddr_un()
            var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &addrLen)
                }
            }
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                if !state.withLock({ $0.isRunning }) { break }
                if err == EBADF || err == EINVAL { break }
                continue
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            // Verify peer belongs to the exact same local macOS user UID.
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard Darwin.getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == expectedUID else {
                _ = Darwin.close(clientFD)
                Self.logger.warning("Rejected MCP client with mismatched peer UID")
                continue
            }

            let connID = UUID()
            let shouldProceed = state.withLock { st -> Bool in
                guard st.isRunning else { return false }
                st.activeClientFDs.insert(clientFD)
                return true
            }
            guard shouldProceed else {
                _ = Darwin.close(clientFD)
                break
            }

            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    _ = Darwin.close(clientFD)
                    return
                }
                await self.handleClientConnection(fd: clientFD, connID: connID)
            }
            state.withLock { st in
                if st.isRunning {
                    st.activeClientTasks[connID] = task
                } else {
                    task.cancel()
                }
            }
        }
    }

    private func handleClientConnection(fd: Int32, connID: UUID) async {
        defer {
            let shouldClose = state.withLock { st -> Bool in
                st.activeClientTasks.removeValue(forKey: connID)
                return st.activeClientFDs.remove(fd) != nil
            }
            if shouldClose {
                _ = Darwin.close(fd)
            }
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while !Task.isCancelled {
            let bytesRead: Int = chunk.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if bytesRead == 0 {
                break
            }
            if bytesRead < 0 {
                let err = errno
                if err == EINTR { continue }
                break
            }

            buffer.append(contentsOf: chunk[0..<bytesRead])
            if buffer.count > Self.maxFrameBytes {
                let errPayload = MCPJSONRPCResponse(
                    id: nil,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.invalidRequest,
                        message: "JSON-RPC message exceeded maximum frame size"
                    )
                )
                if let encoded = try? JSONEncoder().encode(errPayload) {
                    _ = Self.writeLine(encoded, to: fd)
                }
                break
            }

            while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                var lineData = Data(buffer[..<newlineIdx])
                buffer.removeSubrange(...newlineIdx)
                if lineData.last == 0x0D {
                    lineData.removeLast()
                }
                if lineData.isEmpty {
                    continue
                }
                if let responseData = await router.handleMessageData(lineData) {
                    if !Self.writeLine(responseData, to: fd) {
                        return
                    }
                }
            }
        }
    }

    internal static func writeLine(_ data: Data, to fd: Int32) -> Bool {
        var frame = data
        frame.append(0x0A)
        return writeAll(frame, to: fd)
    }

    internal static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 {
                    return false
                }
                offset += written
            }
            return true
        }
    }
}

/// Thin `stdio` ↔ Unix socket bridge used by `Himalaya --mcp`.
/// Never prints diagnostic logs to `stdout` (all logs go strictly to `stderr`),
/// and automatically connects/reconnects to the running Himalaya desktop app's `mcp.sock`.
public enum MCPStdioBridge {
    public struct Options: Sendable, Equatable {
        public var appSupportDirectory: URL?
        public var socketURL: URL?

        public init(appSupportDirectory: URL? = nil, socketURL: URL? = nil) {
            self.appSupportDirectory = appSupportDirectory
            self.socketURL = socketURL
        }

        public var resolvedSocketURL: URL {
            if let socketURL {
                return socketURL.standardizedFileURL
            }
            return AppSupportPaths(rootURL: appSupportDirectory).mcpSocketURL
        }

        public static func parse(arguments: [String]) -> Options {
            var options = Options()
            var index = 1
            while index < arguments.count {
                let arg = arguments[index]
                if arg == "--app-support-dir", index + 1 < arguments.count {
                    let raw = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty, !raw.hasPrefix("--") {
                        options.appSupportDirectory = URL(fileURLWithPath: raw, isDirectory: true)
                    }
                    index += 2
                    continue
                }
                if arg.hasPrefix("--app-support-dir=") {
                    let raw = String(arg.dropFirst("--app-support-dir=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty {
                        options.appSupportDirectory = URL(fileURLWithPath: raw, isDirectory: true)
                    }
                    index += 1
                    continue
                }
                if arg == "--socket", index + 1 < arguments.count {
                    let raw = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty, !raw.hasPrefix("--") {
                        options.socketURL = URL(fileURLWithPath: raw, isDirectory: false)
                    }
                    index += 2
                    continue
                }
                if arg.hasPrefix("--socket=") {
                    let raw = String(arg.dropFirst("--socket=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty {
                        options.socketURL = URL(fileURLWithPath: raw, isDirectory: false)
                    }
                    index += 1
                    continue
                }
                index += 1
            }
            return options
        }
    }

    public static func run(arguments: [String] = CommandLine.arguments) -> Int32 {
        let options = Options.parse(arguments: arguments)
        return run(
            socketURL: options.resolvedSocketURL,
            inputFD: STDIN_FILENO,
            outputFD: STDOUT_FILENO,
            errorFD: STDERR_FILENO
        )
    }

    public static func run(
        socketURL: URL,
        inputFD: Int32,
        outputFD: Int32,
        errorFD: Int32
    ) -> Int32 {
        var activeSocketFD: Int32 = -1
        defer {
            if activeSocketFD >= 0 {
                _ = Darwin.close(activeSocketFD)
            }
        }

        var inBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let nRead: Int = chunk.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(inputFD, base, rawBuf.count)
            }
            if nRead == 0 {
                break
            }
            if nRead < 0 {
                if errno == EINTR { continue }
                return 1
            }

            inBuffer.append(contentsOf: chunk[0..<nRead])
            if inBuffer.count > MCPUnixSocketServer.maxFrameBytes {
                let errText = "MCP stdio frame exceeded maximum limit\n"
                _ = MCPUnixSocketServer.writeAll(Data(errText.utf8), to: errorFD)
                return 1
            }

            while let newlineIdx = inBuffer.firstIndex(of: 0x0A) {
                var lineData = Data(inBuffer[..<newlineIdx])
                inBuffer.removeSubrange(...newlineIdx)
                if lineData.last == 0x0D {
                    lineData.removeLast()
                }
                if lineData.isEmpty {
                    continue
                }

                let decodedRequest = try? JSONDecoder().decode(MCPJSONRPCRequest.self, from: lineData)
                let expectsResponse = (decodedRequest == nil) || (decodedRequest?.id != nil)

                if activeSocketFD < 0 {
                    activeSocketFD = connectUnixSocket(at: socketURL)
                }

                guard activeSocketFD >= 0 else {
                    if expectsResponse {
                        let unavailable = MCPJSONRPCResponse(
                            id: decodedRequest?.id,
                            error: MCPJSONRPCError(
                                code: MCPJSONRPCError.serverUnavailable,
                                message: "Himalaya MCP server is unavailable. Launch Himalaya.app and enable MCP Server in Settings."
                            )
                        )
                        if let encoded = encodeResponse(unavailable) {
                            _ = MCPUnixSocketServer.writeLine(encoded, to: outputFD)
                        }
                    }
                    continue
                }

                if !MCPUnixSocketServer.writeLine(lineData, to: activeSocketFD) {
                    _ = Darwin.close(activeSocketFD)
                    activeSocketFD = connectUnixSocket(at: socketURL)
                    guard activeSocketFD >= 0, MCPUnixSocketServer.writeLine(lineData, to: activeSocketFD) else {
                        if activeSocketFD >= 0 {
                            _ = Darwin.close(activeSocketFD)
                            activeSocketFD = -1
                        }
                        if expectsResponse {
                            let unavailable = MCPJSONRPCResponse(
                                id: decodedRequest?.id,
                                error: MCPJSONRPCError(
                                    code: MCPJSONRPCError.serverUnavailable,
                                    message: "Lost connection to Himalaya MCP server. Ensure Himalaya.app is running with MCP Server enabled."
                                )
                            )
                            if let encoded = encodeResponse(unavailable) {
                                _ = MCPUnixSocketServer.writeLine(encoded, to: outputFD)
                            }
                        }
                        continue
                    }
                }

                guard expectsResponse else {
                    continue
                }

                guard let responseLine = readSingleLine(from: activeSocketFD) else {
                    _ = Darwin.close(activeSocketFD)
                    activeSocketFD = -1
                    let disconnected = MCPJSONRPCResponse(
                        id: decodedRequest?.id,
                        error: MCPJSONRPCError(
                            code: MCPJSONRPCError.serverUnavailable,
                            message: "Himalaya MCP server closed the connection before responding."
                        )
                    )
                    if let encoded = encodeResponse(disconnected) {
                        _ = MCPUnixSocketServer.writeLine(encoded, to: outputFD)
                    }
                    continue
                }

                if !MCPUnixSocketServer.writeLine(responseLine, to: outputFD) {
                    return 0
                }
            }
        }
        return 0
    }

    public static func connectUnixSocket(at socketURL: URL) -> Int32 {
        let path = socketURL.standardizedFileURL.path
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < 104 else { return -1 }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: 104) { cStr in
                for (index, byte) in bytes.enumerated() {
                    cStr[index] = CChar(bitPattern: byte)
                }
                cStr[bytes.count] = 0
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            _ = Darwin.close(fd)
            return -1
        }
        return fd
    }

    private static func readSingleLine(from fd: Int32) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count < MCPUnixSocketServer.maxFrameBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n == 0 {
                return line.isEmpty ? nil : line
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if byte == 0x0A {
                if line.last == 0x0D {
                    line.removeLast()
                }
                return line
            }
            line.append(byte)
        }
        return nil
    }

    private static func encodeResponse(_ response: MCPJSONRPCResponse) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(response)
    }
}
