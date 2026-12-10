import Dispatch
import Foundation
import SpectroCommon
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Builds a project's migration executable quietly, then runs it directly.
///
/// `swift run --quiet` is not used: SwiftPM 6.4 then hides the compiler's errors,
/// and it still prints dependency resolution. Building with captured output shows
/// nothing on success and everything SwiftPM printed when the build fails.
///
/// With the rich terminal on a terminal, `up`, `down` and `status` ask the executable
/// for its JSON Lines stream and draw it; otherwise its output passes through.
enum MigrationProjectLauncher {
    /// How long a build runs before the user is told that the project is being built.
    static let buildNotice: Duration = .seconds(2)

    static func run(project: MigrationProject, arguments: [String]) async throws -> Int32 {
        let swiftPM = ["swift", "build", "--package-path", project.root.path]
        let build = try await captured(swiftPM + ["--product", project.product], in: project.root) { process in
            await showProgress(of: process, product: project.product)
        }
        guard build.status == 0 else {
            FileHandle.standardError.write(build.output)
            return build.status
        }
        let binPath = try await captured(swiftPM + ["--show-bin-path"], in: project.root)
        guard binPath.status == 0 else {
            FileHandle.standardError.write(binPath.output)
            return binPath.status
        }
        let directory = String(decoding: binPath.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: directory).appendingPathComponent(project.product)
        process.arguments = arguments
        process.currentDirectoryURL = project.root
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        #if RichTerminal
        if isatty(STDOUT_FILENO) != 0, let command = arguments.first, ["up", "down", "status"].contains(command) {
            return try await launchDrawn(process)
        }
        #endif
        return try await launch(process)
    }

    #if RichTerminal
    /// Asks the executable for JSON Lines and draws them; other output passes through.
    ///
    /// The executable's standard error is held until it exits, then written unchanged:
    /// lines written under a spinner would be erased when the spinner redraws.
    private static func launchDrawn(_ process: Process) async throws -> Int32 {
        process.environment?[MigrationStreamLine.formatVariable] = "json"
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let held = chunks(of: errors.fileHandleForReading)
        let status = try await launch(process) { _ in
            // Only the child may hold the write ends, so reading ends when it exits.
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            await MigrationStreamRenderer.render(chunks(of: output.fileHandleForReading))
        }
        for await chunk in held { FileHandle.standardError.write(chunk) }
        return status
    }

    /// Reads a file handle on its own thread, yielding data as it arrives until end of file.
    private static func chunks(of handle: FileHandle) -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        Thread.detachNewThread {
            while case let data = handle.availableData, !data.isEmpty { continuation.yield(data) }
            continuation.finish()
        }
        return stream
    }
    #endif

    /// Runs a SwiftPM command with its output and errors captured in a temporary file.
    ///
    /// A file, unlike a pipe, cannot fill up and stall the command while it is not read.
    private static func captured(
        _ command: [String], in directory: URL, whileRunning: (@Sendable (Process) async -> Void)? = nil
    ) async throws -> (status: Int32, output: Data) {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("spectro-build-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: log.path])
        }
        defer { try? FileManager.default.removeItem(at: log) }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        let status = try await launch(process, whileRunning: whileRunning)
        return (status, try Data(contentsOf: log))
    }

    /// Shows a progress step on standard error once a build outlasts ``buildNotice``.
    private static func showProgress(of process: Process, product: String) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: buildNotice)
        while process.isRunning, clock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        guard process.isRunning else { return }
        struct BuildFailed: Error {}
        try? await SpectroUI.status.progressStep(
            message: "Building \(product)", successMessage: "Built \(product)",
            errorMessage: "Building \(product) failed", showSpinner: true
        ) { _ in
            while process.isRunning { try await Task.sleep(for: .milliseconds(25)) }
            if process.terminationReason != .exit || process.terminationStatus != 0 { throw BuildFailed() }
        }
    }

    /// Runs a process in its own group with SIGINT and SIGTERM forwarded to it, and
    /// returns its exit status as a shell reports it (128 + N for signal N).
    private static func launch(
        _ process: Process, whileRunning: (@Sendable (Process) async -> Void)? = nil
    ) async throws -> Int32 {
        // A signal that arrived between two children stops the launch here.
        if let pending = signals.attach(process) { return 128 + pending }
        defer { signals.detach() }
        let (terminations, terminated) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { child in
            terminated.yield(child.terminationReason == .uncaughtSignal ? 128 + child.terminationStatus : child.terminationStatus)
            terminated.finish()
        }
        do {
            // Swift's Linux worker threads block signals. Foundation Process
            // inherits that mask; a child spawned here must receive normal signals.
            var emptyMask = sigset_t()
            var previousMask = sigset_t()
            sigemptyset(&emptyMask)
            pthread_sigmask(SIG_SETMASK, &emptyMask, &previousMask)
            defer { pthread_sigmask(SIG_SETMASK, &previousMask, nil) }
            try process.run()
        }
        signals.started()
        await whileRunning?(process)
        for await status in terminations { return status }
        return process.terminationStatus
    }

    private static let signals = SignalForwarder()
}

/// Forwards SIGINT and SIGTERM to the process group of the child being launched.
///
/// It is installed once for the life of the command and never removed: on Linux,
/// libdispatch installs its handler only for the first source of a signal, so
/// installing dispositions again for a second child would swallow later signals.
/// Foundation launches Process in its own process group on Darwin and Linux, so the
/// child does not receive a terminal's signals itself.
// `lock` guards `child` and `pending`: the handlers run on `queue`, launches elsewhere.
private final class SignalForwarder: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var pending: Int32?
    private var sources: [any DispatchSourceSignal] = []

    init() {
        // Caught dispositions reset on exec; SIG_IGN would be inherited by the
        // Linux child and make forwarded termination signals ineffective.
        signal(SIGINT) { _ in }
        signal(SIGTERM) { _ in }
        let queue = DispatchQueue(label: "spectro.migration-signals")
        sources = [SIGINT, SIGTERM].map { number -> any DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { self.received(number) }
            source.resume()
            return source
        }
    }

    private func received(_ number: Int32) {
        lock.withLock {
            if let child, child.isRunning { kill(-child.processIdentifier, number) }
            else if pending == nil { pending = number }
        }
    }

    /// Targets `process`, or returns a signal that arrived while no child was running.
    func attach(_ process: Process) -> Int32? {
        lock.withLock {
            if let pending { return pending }
            child = process
            return nil
        }
    }

    /// Delivers a signal that arrived while the attached child was being spawned.
    func started() {
        lock.withLock {
            if let pending, let child, child.isRunning { kill(-child.processIdentifier, pending) }
        }
    }

    func detach() { lock.withLock { child = nil } }
}
