#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Thread-safe process environment snapshot and `@MainActor`-serialized mutation cache.
/// Eliminates data races between `@MainActor` `setenv`/`unsetenv` calls and background threads
/// reading `ProcessInfo.processInfo.environment` / C `environ`.
internal final class ProcessEnvironmentStore: @unchecked Sendable {
    static let shared = ProcessEnvironmentStore()

    private let lock = NSLock()
    private var snapshot: [String: String]

    private init() {
        self.snapshot = ProcessInfo.processInfo.environment
    }

    /// Returns a thread-safe copy of the environment without touching global C `environ`.
    func currentEnvironment() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    /// Updates a process environment variable on `@MainActor`, skipping redundant `setenv`/`unsetenv`
    /// calls when the cached value already matches.
    @MainActor
    @discardableResult
    func apply(key: String, value: String?) -> Bool {
        let normalizedValue: String? = (value?.isEmpty == false) ? value : nil

        lock.lock()
        let current = snapshot[key]
        if current == normalizedValue {
            lock.unlock()
            return false
        }
        if let normalizedValue {
            snapshot[key] = normalizedValue
        } else {
            snapshot.removeValue(forKey: key)
        }
        lock.unlock()

        #if canImport(Darwin)
        if let normalizedValue {
            setenv(key, normalizedValue, 1)
        } else {
            unsetenv(key)
        }
        #endif
        return true
    }
}

/// Thread-safe handle allowing callers on any actor to terminate a running child `Process`.
/// Escalates from `SIGTERM` to `SIGKILL` after 2 seconds if the child ignores `SIGTERM`.
public final class ProcessCancellationHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var escalationScheduled = false

    public init() {}

    internal func attach(_ process: Process) {
        lock.lock()
        self.process = process
        self.escalationScheduled = false
        let shouldTerminate = cancelled
        lock.unlock()
        if shouldTerminate {
            terminateWithEscalation(process)
        }
    }

    internal func detach() {
        lock.lock()
        process = nil
        escalationScheduled = false
        lock.unlock()
    }

    /// Sends `SIGTERM` to the attached child process (or immediately upon launch if not started yet),
    /// escalating to `SIGKILL` after 2 seconds if the process is still running.
    public func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc {
            terminateWithEscalation(proc)
        }
    }

    private func terminateWithEscalation(_ proc: Process) {
        guard proc.isRunning else { return }
        let targetPID = proc.processIdentifier
        proc.terminate()

        lock.lock()
        let shouldSchedule = !escalationScheduled && (self.process === proc)
        if shouldSchedule {
            escalationScheduled = true
        }
        lock.unlock()

        guard shouldSchedule, targetPID > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.process
            let running = (current?.processIdentifier == targetPID) && (current?.isRunning == true)
            self.lock.unlock()

            #if canImport(Darwin)
            if running {
                Darwin.kill(targetPID, SIGKILL)
            }
            #endif
        }
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Structured result returned by `ProcessRunner.runCapture` and `ProcessRunner.runStreaming`.
public struct ProcessCaptureResult: Sendable, Equatable {
    public let exitCode: Int32
    public let outputData: Data
    public let stderrData: Data
    public let timedOut: Bool
    public let launchError: String?
    public let terminatedBySignal: Bool

    public init(
        exitCode: Int32,
        outputData: Data = Data(),
        timedOut: Bool = false,
        launchError: String? = nil,
        stderrData: Data = Data(),
        terminatedBySignal: Bool = false
    ) {
        self.exitCode = exitCode
        self.outputData = outputData
        self.stderrData = stderrData
        self.timedOut = timedOut
        self.launchError = launchError
        self.terminatedBySignal = terminatedBySignal
    }

    public var outputString: String {
        String(decoding: outputData, as: UTF8.self)
    }

    public var stderrString: String {
        String(decoding: stderrData, as: UTF8.self)
    }
}

/// Deadlock-free, EOF-safe subprocess runner shared across `DiscCore` and `DiscTools`.
/// Uses non-blocking POSIX `poll()` + `read()` on dedicated reader threads (avoiding ObjC
/// `NSFileHandleOperationException`, FD close races, and grandchild pipe hangs) and snapshots
/// process environment safely without racing on C `environ`.
public enum ProcessRunner {
    /// Returns a thread-safe snapshot of the current process environment.
    public static func environmentSnapshot() -> [String: String] {
        ProcessEnvironmentStore.shared.currentEnvironment()
    }

    /// Runs a child process and captures stdout (plus merged or separate stderr) concurrently without pipe deadlocks.
    public static func runCapture(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval? = nil,
        cancellation: ProcessCancellationHandle? = nil,
        mergeStderr: Bool = true
    ) async -> ProcessCaptureResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = runCaptureSync(
                    executable: executable,
                    arguments: arguments,
                    extraEnvironment: extraEnvironment,
                    timeoutSeconds: timeoutSeconds,
                    cancellation: cancellation,
                    mergeStderr: mergeStderr
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runCaptureSync(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String],
        timeoutSeconds: TimeInterval?,
        cancellation: ProcessCancellationHandle?,
        mergeStderr: Bool
    ) -> ProcessCaptureResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = mergedEnvironment(extraEnvironment)

        let stdoutPipe = Pipe()
        let stderrPipe: Pipe? = mergeStderr ? nil : Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe ?? stdoutPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            if let stderrPipe {
                try? stderrPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForReading.close()
            }
            return ProcessCaptureResult(
                exitCode: -1,
                outputData: Data(),
                timedOut: false,
                launchError: error.localizedDescription
            )
        }

        // Close parent's write ends immediately so EOF propagates cleanly once child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe?.fileHandleForWriting.close()
        cancellation?.attach(process)

        // Drain pipe(s) concurrently BEFORE waiting for exit (prevents 64 KB pipe buffer deadlock).
        let outputBox = DataAccumulator()
        let stderrBox = DataAccumulator()
        let drainController = PipeDrainController()
        let readGroup = DispatchGroup()

        let stdoutReader = stdoutPipe.fileHandleForReading
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drainPipeSafely(readHandle: stdoutReader, controller: drainController) { chunk in
                outputBox.append(chunk)
            }
            readGroup.leave()
        }

        if let stderrPipe {
            let stderrReader = stderrPipe.fileHandleForReading
            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                drainPipeSafely(readHandle: stderrReader, controller: drainController) { chunk in
                    stderrBox.append(chunk)
                }
                readGroup.leave()
            }
        }

        let didTimeout = waitForExit(
            process: process,
            exitSemaphore: exitSemaphore,
            timeoutSeconds: timeoutSeconds
        )
        cancellation?.detach()

        let cancelled = cancellation?.isCancelled == true
        drainController.markProcessFinished(graceSeconds: (didTimeout || cancelled) ? 0.15 : 0.5)
        readGroup.wait()

        let stillRunning = process.isRunning
        let exitCode: Int32 = stillRunning ? -15 : process.terminationStatus
        let terminatedBySignal = !stillRunning && (process.terminationReason == .uncaughtSignal)
        let effectiveTimedOut = didTimeout || stillRunning

        return ProcessCaptureResult(
            exitCode: exitCode,
            outputData: outputBox.snapshot(),
            timedOut: effectiveTimedOut,
            launchError: nil,
            stderrData: stderrBox.snapshot(),
            terminatedBySignal: terminatedBySignal
        )
    }

    /// Runs a child process and streams complete `\n`/`\r`-delimited lines on a single dedicated
    /// POSIX read loop with optional watchdog timeout and cancellation escalation.
    public static func runStreaming(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval? = nil,
        cancellation: ProcessCancellationHandle? = nil,
        onLine: @escaping @Sendable (String) -> Void
    ) async -> ProcessCaptureResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = runStreamingSync(
                    executable: executable,
                    arguments: arguments,
                    extraEnvironment: extraEnvironment,
                    timeoutSeconds: timeoutSeconds,
                    cancellation: cancellation,
                    onLine: onLine
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runStreamingSync(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String],
        timeoutSeconds: TimeInterval?,
        cancellation: ProcessCancellationHandle?,
        onLine: @escaping @Sendable (String) -> Void
    ) -> ProcessCaptureResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = mergedEnvironment(extraEnvironment)

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            return ProcessCaptureResult(
                exitCode: -1,
                outputData: Data(),
                timedOut: false,
                launchError: error.localizedDescription
            )
        }

        try? pipe.fileHandleForWriting.close()
        cancellation?.attach(process)

        let lineBuffer = StreamingLineBuffer()
        let drainController = PipeDrainController()
        let readGroup = DispatchGroup()
        let readHandle = pipe.fileHandleForReading

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drainPipeSafely(readHandle: readHandle, controller: drainController) { chunk in
                for line in lineBuffer.appendAndExtractLines(chunk) {
                    onLine(line)
                }
            }
            readGroup.leave()
        }

        let didTimeout = waitForExit(
            process: process,
            exitSemaphore: exitSemaphore,
            timeoutSeconds: timeoutSeconds
        )
        cancellation?.detach()

        let cancelled = cancellation?.isCancelled == true
        drainController.markProcessFinished(graceSeconds: (didTimeout || cancelled) ? 0.15 : 0.5)
        readGroup.wait()

        if let finalLine = lineBuffer.flushRemainder() {
            onLine(finalLine)
        }

        let stillRunning = process.isRunning
        let exitCode: Int32 = stillRunning ? -15 : process.terminationStatus
        let terminatedBySignal = !stillRunning && (process.terminationReason == .uncaughtSignal)
        let effectiveTimedOut = didTimeout || stillRunning

        return ProcessCaptureResult(
            exitCode: exitCode,
            outputData: Data(),
            timedOut: effectiveTimedOut,
            launchError: nil,
            terminatedBySignal: terminatedBySignal
        )
    }

    private static func mergedEnvironment(_ extraEnvironment: [String: String]) -> [String: String] {
        var env = ProcessEnvironmentStore.shared.currentEnvironment()
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        return env
    }

    private static func waitForExit(
        process: Process,
        exitSemaphore: DispatchSemaphore,
        timeoutSeconds: TimeInterval?
    ) -> Bool {
        if let timeoutSeconds {
            let waitResult = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
            if waitResult == .timedOut {
                if process.isRunning {
                    process.terminate()
                    if exitSemaphore.wait(timeout: .now() + 2.0) == .timedOut && process.isRunning {
                        #if canImport(Darwin)
                        let pid = process.processIdentifier
                        if pid > 0 {
                            Darwin.kill(pid, SIGKILL)
                        }
                        #endif
                        _ = exitSemaphore.wait(timeout: .now() + 1.0)
                    }
                }
                return true
            }
            return false
        } else {
            exitSemaphore.wait()
            return false
        }
    }

    /// Reads from `readHandle` using POSIX `poll()` + `read()` and owns closing the read file
    /// descriptor exclusively on the reader thread (eliminating ObjC exceptions, EBADF cross-thread
    /// close races, and grandchild pipe hangs after timeout/cancellation).
    private static func drainPipeSafely(
        readHandle: FileHandle,
        controller: PipeDrainController,
        onChunk: (Data) -> Void
    ) {
        defer { try? readHandle.close() }

        #if canImport(Darwin)
        let fd = readHandle.fileDescriptor
        guard fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if controller.hasExpired() {
                return
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 {
                if controller.hasExpired() {
                    return
                }
                continue
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                return
            }

            // `poll()` reported readability or hangup on a single-reader pipe, so a single
            // `Darwin.read` returns immediately with available bytes (> 0) or EOF (0).
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if bytesRead > 0 {
                onChunk(Data(bytes: buffer, count: bytesRead))
            } else if bytesRead == 0 {
                return
            } else {
                let err = errno
                if err == EINTR { continue }
                if (err == EAGAIN || err == EWOULDBLOCK) && (pfd.revents & Int16(POLLHUP | POLLERR)) == 0 {
                    continue
                }
                return
            }
        }
        #else
        while let chunk = try? readHandle.read(upToCount: 16_384), !chunk.isEmpty {
            onChunk(chunk)
        }
        #endif
    }
}

private final class PipeDrainController: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: Date?

    func markProcessFinished(graceSeconds: TimeInterval) {
        lock.lock()
        deadline = Date().addingTimeInterval(graceSeconds)
        lock.unlock()
    }

    func hasExpired() -> Bool {
        lock.lock()
        let currentDeadline = deadline
        lock.unlock()
        guard let currentDeadline else { return false }
        return Date() >= currentDeadline
    }
}

private final class DataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Thread-safe byte buffer that reassembles lines split across arbitrary `Pipe` read chunks
/// without splitting multi-byte UTF-8 sequences or truncating `PRGV:` progress lines.
internal final class StreamingLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func appendAndExtractLines(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }

        buffer.append(chunk)
        var lines: [String] = []
        var lineStart = buffer.startIndex

        var idx = buffer.startIndex
        while idx < buffer.endIndex {
            let byte = buffer[idx]
            if byte == 0x0A || byte == 0x0D { // '\n' or '\r'
                if idx > lineStart {
                    let slice = buffer[lineStart..<idx]
                    let decoded = String(decoding: slice, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !decoded.isEmpty {
                        lines.append(decoded)
                    }
                }
                let nextIdx = buffer.index(after: idx)
                // Collapse CRLF into a single delimiter.
                if byte == 0x0D && nextIdx < buffer.endIndex && buffer[nextIdx] == 0x0A {
                    idx = buffer.index(after: nextIdx)
                } else {
                    idx = nextIdx
                }
                lineStart = idx
            } else {
                idx = buffer.index(after: idx)
            }
        }

        if lineStart > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<lineStart)
        }
        return lines
    }

    func flushRemainder() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        let remainder = String(decoding: buffer, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        buffer.removeAll(keepingCapacity: false)
        return remainder.isEmpty ? nil : remainder
    }
}
