#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import Foundation
import Darwin
import BentoFilePreviewKit

/// Remote `FilePreviewSource` for macOS SSH sessions.
///
/// Opens a single multiplexed SFTP v3 subsystem channel (`ssh -s <alias> sftp`)
/// over the session's existing OpenSSH `ControlMaster` socket (`SSHControlSockets`),
/// avoiding secondary login/2FA prompts and preserving `ProxyJump` / `Include` / agent
/// settings from `~/.ssh/config`.
actor OpenSSHSFTPFileSource: FilePreviewSource {
    nonisolated let alias: String
    private let preferredControlPath: String?
    private let controlPathCandidates: @Sendable @MainActor () -> [String?]

    private var activeChannel: Channel?
    private var channelTask: Task<Channel, Error>?
    private var home: String?
    private var homeTask: Task<String?, Never>?
    private var nextRequestID: UInt32 = 1
    private var closed = false

    init(
        alias: String,
        controlPath: String?,
        controlPathCandidates: @escaping @Sendable @MainActor () -> [String?]
    ) {
        self.alias = alias
        self.preferredControlPath = controlPath
        self.controlPathCandidates = controlPathCandidates
    }

    deinit {
        activeChannel?.shutdown()
    }

    nonisolated var supportsRangedRead: Bool { true }

    // MARK: - FilePreviewSource

    func stat(path: String, cwd: String?) async throws -> (resolvedPath: String, stat: FilePreviewStat) {
        let channel = try await ensureChannel()
        if home == nil {
            home = await resolveHome(in: channel)
        }
        var resolved = try FilePathResolver.resolve(path: path, cwd: cwd, home: home)
        if !resolved.hasPrefix("/") {
            resolved = try await realPath(resolved, in: channel)
        }

        let response = try await send(in: channel) { id in
            SFTPWireCodec.encodeStat(id: id, path: resolved)
        }
        switch response {
        case .attrs(_, let attrs):
            return (resolved, FilePreviewStat(
                size: Int64(attrs.size ?? 0),
                isDirectory: attrs.isDirectory,
                isRegular: attrs.isRegular,
                modified: attrs.modificationDate
            ))
        case .status(_, .noSuchFile, _):
            throw FilePreviewError.notFound(resolved)
        case .status(_, _, let message):
            throw FilePreviewError.unavailable(message.isEmpty ? "Unable to inspect \(resolved)." : message)
        default:
            throw FilePreviewError.unavailable("Unexpected SFTP response inspecting \(resolved).")
        }
    }

    func read(resolvedPath: String, maxBytes: Int) async throws -> Data {
        try await read(resolvedPath: resolvedPath, offset: 0, length: maxBytes)
    }

    func read(resolvedPath: String, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let channel = try await ensureChannel()
        let handle = try await openFile(path: resolvedPath, in: channel)
        defer {
            Task { await self.closeHandleSilently(handle, in: channel) }
        }

        var output = Data()
        var currentOffset = offset
        let chunkLimit = 32 * 1024

        while output.count < length {
            try Task.checkCancellation()
            let remaining = length - output.count
            let toRead = UInt32(min(remaining, chunkLimit))
            let resp = try await send(in: channel) { id in
                SFTPWireCodec.encodeRead(id: id, handle: handle, offset: currentOffset, length: toRead)
            }
            switch resp {
            case .data(_, let bytes):
                if bytes.isEmpty { return output }
                output.append(bytes)
                currentOffset += UInt64(bytes.count)
                if bytes.count < Int(toRead) {
                    // Server returned fewer bytes than requested; next loop or EOF confirms end.
                    continue
                }
            case .status(_, .eof, _):
                return output
            case .status(_, .noSuchFile, _):
                throw FilePreviewError.notFound(resolvedPath)
            case .status(_, _, let message):
                throw FilePreviewError.unavailable(message.isEmpty ? "Failed to read \(resolvedPath)." : message)
            default:
                throw FilePreviewError.unavailable("Unexpected SFTP read response.")
            }
        }
        return output
    }

    func listDirectory(path: String, request: DirectoryListRequest) async throws -> DirectoryListResult {
        let channel = try await ensureChannel()
        let targetPath: String
        if path == "~" || path.hasPrefix("~/") {
            if home == nil { home = await resolveHome(in: channel) }
            targetPath = try FilePathResolver.resolve(path: path, cwd: nil, home: home)
        } else {
            targetPath = path
        }

        let handle = try await openDir(path: targetPath, in: channel, timeout: request.timeBudget)
        defer {
            Task { await self.closeHandleSilently(handle, in: channel) }
        }

        var collected: [SFTPNameEntry] = []
        while true {
            try Task.checkCancellation()
            let resp = try await send(in: channel, timeout: request.timeBudget) { id in
                SFTPWireCodec.encodeReadDir(id: id, handle: handle)
            }
            switch resp {
            case .name(_, let entries):
                collected.append(contentsOf: entries)
            case .status(_, .eof, _):
                let filtered = collected
                    .filter { $0.filename != "." && $0.filename != ".." }
                    .sorted { $0.filename < $1.filename }
                let truncated = filtered.count > request.maxChildren
                let entries = filtered.prefix(request.maxChildren).map {
                    DirectoryEntry(name: $0.filename, isDir: $0.attrs.isDirectory)
                }
                return DirectoryListResult(entries: entries, truncated: truncated)
            case .status(_, .noSuchFile, _):
                throw FilePreviewError.notFound(targetPath)
            case .status(_, _, let message):
                throw FilePreviewError.unavailable(message.isEmpty ? "Unable to list \(targetPath)." : message)
            default:
                throw FilePreviewError.unavailable("Unexpected SFTP directory listing response.")
            }
        }
    }

    func close() {
        closed = true
        channelTask?.cancel()
        channelTask = nil
        if let activeChannel {
            self.activeChannel = nil
            activeChannel.shutdown()
        }
    }

    // MARK: - SFTP Operations

    private func resolveHome(in channel: Channel) async -> String? {
        if let homeTask { return await homeTask.value }
        let task = Task<String?, Never> {
            try? await self.realPath(".", in: channel)
        }
        homeTask = task
        defer { homeTask = nil }
        return await task.value
    }

    private func realPath(_ path: String, in channel: Channel) async throws -> String {
        let resp = try await send(in: channel) { id in
            SFTPWireCodec.encodeRealPath(id: id, path: path)
        }
        switch resp {
        case .name(_, let entries):
            guard let first = entries.first else {
                throw FilePreviewError.notFound(path)
            }
            return first.filename
        case .status(_, .noSuchFile, _):
            throw FilePreviewError.notFound(path)
        case .status(_, _, let message):
            throw FilePreviewError.unavailable(message.isEmpty ? "Cannot resolve \(path)." : message)
        default:
            throw FilePreviewError.unavailable("Unexpected REALPATH response.")
        }
    }

    private func openFile(path: String, in channel: Channel) async throws -> Data {
        let resp = try await send(in: channel) { id in
            SFTPWireCodec.encodeOpen(id: id, path: path, pflags: SFTPWireCodec.OpenFlags.read)
        }
        switch resp {
        case .handle(_, let handle):
            return handle
        case .status(_, .noSuchFile, _):
            throw FilePreviewError.notFound(path)
        case .status(_, _, let message):
            throw FilePreviewError.unavailable(message.isEmpty ? "Unable to open \(path)." : message)
        default:
            throw FilePreviewError.unavailable("Unexpected SFTP open response.")
        }
    }

    private func openDir(path: String, in channel: Channel, timeout: TimeInterval) async throws -> Data {
        let resp = try await send(in: channel, timeout: timeout) { id in
            SFTPWireCodec.encodeOpenDir(id: id, path: path)
        }
        switch resp {
        case .handle(_, let handle):
            return handle
        case .status(_, .noSuchFile, _):
            throw FilePreviewError.notFound(path)
        case .status(_, _, let message):
            throw FilePreviewError.unavailable(message.isEmpty ? "Unable to open directory \(path)." : message)
        default:
            throw FilePreviewError.unavailable("Unexpected SFTP opendir response.")
        }
    }

    private func closeHandleSilently(_ handle: Data, in channel: Channel) async {
        guard channel === activeChannel, channel.isAlive else { return }
        _ = try? await send(in: channel, timeout: 2.0) { id in
            SFTPWireCodec.encodeClose(id: id, handle: handle)
        }
    }

    // MARK: - Channel Lifecycle & Multiplexing

    private func ensureChannel() async throws -> Channel {
        guard !closed else {
            throw FilePreviewError.unavailable("SSH session has been closed.")
        }
        if let activeChannel, activeChannel.isAlive {
            return activeChannel
        }
        if let channelTask {
            return try await channelTask.value
        }

        let task = Task<Channel, Error> {
            let candidates = await self.orderedControlPaths()
            var lastError: Error?
            for candidate in candidates {
                try Task.checkCancellation()
                do {
                    let ch = try await self.openChannel(controlPath: candidate)
                    return ch
                } catch {
                    lastError = error
                }
            }
            throw lastError ?? FilePreviewError.unavailable("Unable to open SFTP channel on \(self.alias).")
        }
        channelTask = task
        do {
            let channel = try await task.value
            channelTask = nil
            if closed {
                channel.shutdown()
                throw FilePreviewError.unavailable("SSH session has been closed.")
            }
            activeChannel = channel
            return channel
        } catch {
            channelTask = nil
            throw error
        }
    }

    private func orderedControlPaths() async -> [String?] {
        let live = await MainActor.run { controlPathCandidates() }
        var result: [String?] = []
        if let preferredControlPath {
            result.append(preferredControlPath)
        }
        for path in live {
            if !result.contains(where: { $0 == path }) {
                result.append(path)
            }
        }
        if result.isEmpty {
            result.append(nil)
        }
        return result
    }

    private func openChannel(controlPath: String?) async throws -> Channel {
        let channel = try Channel(alias: alias, controlPath: controlPath)
        Task { [weak self, weak channel] in
            guard let self, let channel else { return }
            await self.consumeEvents(of: channel)
        }
        do {
            let resp = try await sendHandshake(in: channel, timeout: 8.0)
            guard case .version = resp else {
                channel.shutdown()
                throw FilePreviewError.unavailable("Unexpected SFTP handshake response on \(alias).")
            }
            return channel
        } catch {
            channel.shutdown()
            throw error
        }
    }

    private func consumeEvents(of channel: Channel) async {
        for await event in channel.events {
            switch event {
            case .packet(let response):
                if case .version = response {
                    channel.completeHandshake(.success(response))
                } else if let reqID = response.requestID {
                    channel.completeRequest(id: reqID, result: .success(response))
                }
            case .eof(let stderrText):
                let detail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                let message = detail.isEmpty
                    ? "SFTP channel closed on \(alias). Check sshd sftp subsystem configuration."
                    : detail
                channel.failAll(with: FilePreviewError.unavailable(message))
                if activeChannel === channel {
                    activeChannel = nil
                }
            case .decodeError(let error):
                channel.failAll(with: error)
                if activeChannel === channel {
                    activeChannel = nil
                }
            }
        }
    }

    private func sendHandshake(in channel: Channel, timeout: TimeInterval) async throws -> SFTPResponse {
        try await withCheckedThrowingContinuation { continuation in
            channel.registerHandshake(continuation)
            let packet = SFTPWireCodec.encodeInit(version: 3)
            do {
                try channel.write(packet)
            } catch {
                channel.completeHandshake(.failure(error))
                return
            }
            Task { [weak channel] in
                try? await Task.sleep(for: .seconds(timeout))
                channel?.completeHandshake(.failure(FilePreviewError.unavailable("Timed out waiting for SFTP on \(alias).")))
            }
        }
    }

    private func send(in channel: Channel,
                      timeout: TimeInterval = 10.0,
                      build: (UInt32) -> Data) async throws -> SFTPResponse {
        guard channel.isAlive else {
            throw FilePreviewError.unavailable("SFTP channel is not open.")
        }
        let reqID = allocateRequestID()
        let packet = build(reqID)
        return try await withCheckedThrowingContinuation { continuation in
            channel.registerRequest(id: reqID, continuation: continuation)
            do {
                try channel.write(packet)
            } catch {
                channel.completeRequest(id: reqID, result: .failure(error))
                return
            }
            Task { [weak channel] in
                try? await Task.sleep(for: .seconds(max(timeout, 2.0)))
                channel?.completeRequest(
                    id: reqID,
                    result: .failure(FilePreviewError.unavailable("Timed out waiting for \(self.alias)."))
                )
            }
        }
    }

    private func allocateRequestID() -> UInt32 {
        let id = nextRequestID
        nextRequestID &+= 1
        if nextRequestID == 0 { nextRequestID = 1 }
        return id
    }
}

// MARK: - Subprocess Transport Channel

private extension OpenSSHSFTPFileSource {
    enum ChannelEvent: Sendable {
        case packet(SFTPResponse)
        case eof(stderr: String)
        case decodeError(Error)
    }

    final class Channel: @unchecked Sendable {
        private let process = Process()
        private let stdinPipe = Pipe()
        private let stdoutPipe = Pipe()
        private let stderrPipe = Pipe()
        private let stateLock = NSLock()

        private var terminated = false
        private var handshakeWaiter: CheckedContinuation<SFTPResponse, Error>?
        private var pending: [UInt32: CheckedContinuation<SFTPResponse, Error>] = [:]
        private var stderrData = Data()

        let events: AsyncStream<ChannelEvent>
        private let eventContinuation: AsyncStream<ChannelEvent>.Continuation

        var isAlive: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return !terminated && process.isRunning
        }

        init(alias: String, controlPath: String?) throws {
            var cont: AsyncStream<ChannelEvent>.Continuation!
            self.events = AsyncStream { cont = $0 }
            self.eventContinuation = cont

            var args = [
                "-o", "ControlMaster=no",
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=6",
            ]
            if let controlPath {
                args += ["-S", controlPath]
            }
            args += ["-s", alias, "sftp"]

            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = args
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            // Avoid SIGPIPE crashes when remote sshd closes the subsystem pipe mid-write.
            _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

            try process.run()
            startReaders()
        }

        private func startReaders() {
            let errHandle = stderrPipe.fileHandleForReading
            DispatchQueue.global(qos: .utility).async { [weak self] in
                while true {
                    let chunk = autoreleasepool { errHandle.availableData }
                    if chunk.isEmpty { break }
                    self?.appendStderr(chunk)
                }
            }

            let outHandle = stdoutPipe.fileHandleForReading
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var decoder = SFTPFrameDecoder()
                while true {
                    let chunk = autoreleasepool { outHandle.availableData }
                    if chunk.isEmpty {
                        self?.emitEOF()
                        break
                    }
                    do {
                        let frames = try decoder.feed(chunk)
                        for frame in frames {
                            let response = try SFTPWireCodec.decodeResponse(frame)
                            self?.eventContinuation.yield(.packet(response))
                        }
                    } catch {
                        self?.eventContinuation.yield(.decodeError(error))
                        self?.eventContinuation.finish()
                        return
                    }
                }
            }
        }

        private func appendStderr(_ chunk: Data) {
            stateLock.lock()
            if stderrData.count < 8192 {
                stderrData.append(chunk)
            }
            stateLock.unlock()
        }

        private func emitEOF() {
            stateLock.lock()
            let errText = String(decoding: stderrData, as: UTF8.self)
            stateLock.unlock()
            eventContinuation.yield(.eof(stderr: errText))
            eventContinuation.finish()
        }

        func registerHandshake(_ continuation: CheckedContinuation<SFTPResponse, Error>) {
            stateLock.lock()
            if terminated {
                stateLock.unlock()
                continuation.resume(throwing: FilePreviewError.unavailable("SFTP channel closed."))
                return
            }
            handshakeWaiter = continuation
            stateLock.unlock()
        }

        func completeHandshake(_ result: Result<SFTPResponse, Error>) {
            stateLock.lock()
            let waiter = handshakeWaiter
            handshakeWaiter = nil
            stateLock.unlock()
            waiter?.resume(with: result)
        }

        func registerRequest(id: UInt32, continuation: CheckedContinuation<SFTPResponse, Error>) {
            stateLock.lock()
            if terminated {
                stateLock.unlock()
                continuation.resume(throwing: FilePreviewError.unavailable("SFTP channel closed."))
                return
            }
            pending[id] = continuation
            stateLock.unlock()
        }

        func completeRequest(id: UInt32, result: Result<SFTPResponse, Error>) {
            stateLock.lock()
            let continuation = pending.removeValue(forKey: id)
            stateLock.unlock()
            continuation?.resume(with: result)
        }

        func failAll(with error: Error) {
            stateLock.lock()
            terminated = true
            let hs = handshakeWaiter
            handshakeWaiter = nil
            let waiters = Array(pending.values)
            pending.removeAll()
            stateLock.unlock()
            hs?.resume(throwing: error)
            for waiter in waiters {
                waiter.resume(throwing: error)
            }
        }

        func write(_ packet: Data) throws {
            stateLock.lock()
            let dead = terminated
            stateLock.unlock()
            guard !dead else {
                throw FilePreviewError.unavailable("SFTP channel closed.")
            }
            try stdinPipe.fileHandleForWriting.write(contentsOf: packet)
        }

        func shutdown() {
            failAll(with: FilePreviewError.unavailable("SFTP channel closed."))
            try? stdinPipe.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
            }
            eventContinuation.finish()
        }
    }
}
#endif
