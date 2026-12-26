#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Thread-safe handle allowing callers on any actor to terminate a running child `Process`.
public final class ProcessCancellationHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    public init() {}

    internal func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldTerminate = cancelled
        lock.unlock()
        if shouldTerminate && process.isRunning {
            process.terminate()
        }
    }

    internal func detach() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    /// Sends `SIGTERM` to the attached child process (or immediately upon launch if not started yet).
    public func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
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
    public let timedOut: Bool
    public let launchError: String?

    public init(
        exitCode: Int32,
        outputData: Data = Data(),
        timedOut: Bool = false,
        launchError: String? = nil
    ) {
        self.exitCode = exitCode
        self.outputData = outputData
        self.timedOut = timedOut
        self.launchError = launchError
    }

    public var outputString: String {
        String(decoding: outputData, as: UTF8.self)
    }
}

/// Deadlock-free, EOF-safe subprocess runner shared across `DiscCore` and `DiscTools`.
/// Always drains stdout/stderr concurrently with child execution so outputs >64 KB never deadlock,
/// clears `readabilityHandler` on EOF so dispatch threads never spin at 100% CPU, and buffers
/// partial lines across arbitrary pipe read chunks.
public enum ProcessRunner {
    /// Runs a child process and captures combined stdout + stderr concurrently without pipe deadlocks.
    public static func runCapture(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval? = nil,
        cancellation: ProcessCancellationHandle? = nil
    ) async -> ProcessCaptureResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = runCaptureSync(
                    executable: executable,
                    arguments: arguments,
                    extraEnvironment: extraEnvironment,
                    timeoutSeconds: timeoutSeconds,
                    cancellation: cancellation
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
        cancellation: ProcessCancellationHandle?
    ) -> ProcessCaptureResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if !extraEnvironment.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in extraEnvironment { env[k] = v }
            process.environment = env
        }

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
            return ProcessCaptureResult(
                exitCode: -1,
                outputData: Data(),
                timedOut: false,
                launchError: error.localizedDescription
            )
        }

        // Close parent's write end immediately so EOF propagates cleanly once child exits.
        try? pipe.fileHandleForWriting.close()
        cancellation?.attach(process)

        // Drain pipe concurrently BEFORE waiting for exit (prevents 64 KB pipe buffer deadlock).
        let outputBox = DataAccumulator()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            outputBox.append(data)
            readGroup.leave()
        }

        var didTimeout = false
        if let timeoutSeconds {
            let waitResult = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
            if waitResult == .timedOut {
                didTimeout = true
                if process.isRunning {
                    process.terminate()
                    if exitSemaphore.wait(timeout: .now() + 2.0) == .timedOut && process.isRunning {
                        #if canImport(Darwin)
                        kill(process.processIdentifier, SIGKILL)
                        #endif
                        _ = exitSemaphore.wait(timeout: .now() + 1.0)
                    }
                }
            }
        } else {
            exitSemaphore.wait()
        }

        cancellation?.detach()
        _ = readGroup.wait(timeout: .now() + 5.0)
        try? pipe.fileHandleForReading.close()

        return ProcessCaptureResult(
            exitCode: process.terminationStatus,
            outputData: outputBox.snapshot(),
            timedOut: didTimeout,
            launchError: nil
        )
    }

    /// Runs a child process and streams complete `\n`/`\r`-delimited lines with proper chunk buffering
    /// and immediate EOF handler cleanup (no 100% CPU spin on EOF).
    public static func runStreaming(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        cancellation: ProcessCancellationHandle? = nil,
        onLine: @escaping @Sendable (String) -> Void
    ) async -> ProcessCaptureResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = runStreamingSync(
                    executable: executable,
                    arguments: arguments,
                    extraEnvironment: extraEnvironment,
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
        cancellation: ProcessCancellationHandle?,
        onLine: @escaping @Sendable (String) -> Void
    ) -> ProcessCaptureResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if !extraEnvironment.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in extraEnvironment { env[k] = v }
            process.environment = env
        }

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        let eofSemaphore = DispatchSemaphore(value: 0)
        let lineBuffer = StreamingLineBuffer()
        let eofFlag = OnceFlag()

        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                // Critical: clear handler immediately on EOF to prevent 100% CPU spin.
                handle.readabilityHandler = nil
                if eofFlag.markDone() {
                    eofSemaphore.signal()
                }
                return
            }
            let lines = lineBuffer.appendAndExtractLines(data)
            for line in lines {
                onLine(line)
            }
        }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return ProcessCaptureResult(
                exitCode: -1,
                outputData: Data(),
                timedOut: false,
                launchError: error.localizedDescription
            )
        }

        try? pipe.fileHandleForWriting.close()
        cancellation?.attach(process)

        exitSemaphore.wait()
        cancellation?.detach()

        // Wait briefly for the readabilityHandler to observe EOF and flush remaining chunks.
        _ = eofSemaphore.wait(timeout: .now() + 1.0)
        pipe.fileHandleForReading.readabilityHandler = nil

        // Drain any residual bytes buffered in the kernel pipe after handler removal.
        let tailData = pipe.fileHandleForReading.readDataToEndOfFile()
        if !tailData.isEmpty {
            for line in lineBuffer.appendAndExtractLines(tailData) {
                onLine(line)
            }
        }
        if let finalLine = lineBuffer.flushRemainder() {
            onLine(finalLine)
        }

        try? pipe.fileHandleForReading.close()

        return ProcessCaptureResult(
            exitCode: process.terminationStatus,
            outputData: Data(),
            timedOut: false,
            launchError: nil
        )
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

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func markDone() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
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
