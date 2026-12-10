import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@Suite("Swift migration CLI", .serialized)
struct SwiftMigrationCLITests {
    private struct Result { let code: Int32; let output: String }
    private var executableURL: URL {
        if let override = ProcessInfo.processInfo.environment["SPECTRO_CLI_PATH"] {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/spectro")
    }
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spectro project \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "// Keep this manifest unchanged.\n".write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        return root
    }
    private func run(_ arguments: [String], at root: URL, env: [String: String] = [:]) async throws -> Result {
        let output = root.appendingPathComponent("output-\(UUID()).txt")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardOutput = handle
        process.standardError = handle
        process.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
        try process.run()
        try handle.close()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            Issue.record("CLI timed out")
        }
        return Result(code: process.terminationStatus, output: try String(contentsOf: output, encoding: .utf8))
    }
    private func descriptor(_ root: URL, product: String = "AppMigrations", directory: String = "Sources/AppMigrations", version: Int = 1) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "formatVersion": version, "migrations": ["product": product, "sourceDirectory": directory]
        ])
        try data.write(to: root.appendingPathComponent(".spectro.json"))
    }

    @Test("Init and generation are offline and leave the manifest intact")
    func initialize() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let initialized = try await run(["migrate", "init", "--target", "AppMigrations"], at: root, env: ["DB_PORT": "invalid"])
        #expect(initialized.code == 0, "\(initialized.output)")
        #expect(initialized.output.contains(".executableTarget("))
        #expect(initialized.output.contains("SpectroMigrations"))
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(manifest == "// Keep this manifest unchanged.\n")
        let entry = try String(contentsOf: root.appendingPathComponent("Sources/AppMigrations/EntryPoint.swift"), encoding: .utf8)
        #expect(entry.contains("@main"))
        let generated = try await run(["generate", "migration", "CreateHTTPEvents"], at: root, env: ["DB_PORT": "invalid"])
        #expect(generated.code == 0, "\(generated.output)")
        #expect(generated.output.contains("CreateHTTPEvents()"))
        let file = root.appendingPathComponent("Sources/AppMigrations/Migrations/CreateHTTPEvents.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("_create_http_events"))
        #expect(text.contains("var change: MigrationPlan"))
        let again = try await run(["generate", "migration", "CreateHTTPEvents"], at: root)
        #expect(again.code != 0)
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        let repeated = try await run(["migrate", "init", "--target", "OtherMigrations"], at: root)
        #expect(repeated.code != 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/OtherMigrations").path))
    }

    @Test("Init preflights conflicts and rejects invalid target names")
    func conflicts() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Sources/AppMigrations")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "User content".write(to: source.appendingPathComponent("EntryPoint.swift"), atomically: true, encoding: .utf8)
        let result = try await run(["migrate", "init", "--target", "AppMigrations"], at: root)
        #expect(result.code != 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".spectro.json").path))
        for name in ["../Escape", "bad-name", "Self"] {
            let invalid = try await run(["migrate", "init", "--target", name], at: root)
            #expect(invalid.code != 0)
        }
    }

    @Test("Malformed descriptors fail closed", arguments: [
        "{", #"{"formatVersion":2,"migrations":{"product":"App","sourceDirectory":"Sources/App"}}"#,
        #"{"formatVersion":1,"migrations":{"sourceDirectory":"Sources/App"}}"#,
        #"{"formatVersion":1,"migrations":{"product":"-bad","sourceDirectory":"Sources/App"}}"#,
        #"{"formatVersion":1,"migrations":{"product":"App","sourceDirectory":"../outside"}}"#
    ])
    func malformed(json: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try json.write(to: root.appendingPathComponent(".spectro.json"), atomically: true, encoding: .utf8)
        let result = try await run(["generate", "migration", "CreateUsers"], at: root)
        #expect(result.code != 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/Migrations").path))
    }

    @Test("Source symlinks cannot escape the package")
    func escapingSymlink() async throws {
        let root = try fixture(), outside = try fixture()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Sources"), withDestinationURL: outside)
        try descriptor(root)
        let result = try await run(["generate", "migration", "CreateUsers"], at: root)
        #expect(result.code != 0)
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("AppMigrations").path))
    }

    /// Installs a fake `swift` and fake built products in `<root>/tools`.
    ///
    /// The fake `swift build` appends its arguments and a `--` line to `$SPECTRO_ARGV_FILE`,
    /// prints SwiftPM-like chatter, waits `$SPECTRO_BUILD_SLEEP` seconds if set, and exits
    /// `$SPECTRO_BUILD_EXIT` (default 0) after printing a compiler error when non-zero.
    /// `--show-bin-path` prints the tools directory. A product records its arguments and
    /// working directory and `$SPECTRO_MIGRATION_FORMAT` (in `<cwd file>.format`), prints
    /// `$SPECTRO_STUB_JSON` when asked for JSON and it is set, as an executable that speaks the
    /// stream, else `$SPECTRO_STUB_OUTPUT`, as an older one; then `$SPECTRO_STUB_STDERR` on
    /// standard error, and exits `$SPECTRO_STUB_EXIT`.
    /// With `$SPECTRO_PID_FILE`, the phase named by `$SPECTRO_PID_PHASE` (`build` or `run`)
    /// writes its PID there and sleeps instead.
    private func tools(_ root: URL, products: [String]) throws -> URL {
        let bin = root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let swift = """
            #!/bin/sh
            case "$*" in
              *--show-bin-path*) printf '%s\\n' "$(cd "${0%/*}" && pwd -P)"; exit 0 ;;
            esac
            printf '%s\\n' "$@" -- >> "$SPECTRO_ARGV_FILE"
            if [ -n "$SPECTRO_PID_FILE" ] && [ "$SPECTRO_PID_PHASE" = build ]; then
              printf '%s' "$$" > "$SPECTRO_PID_FILE"
              exec /bin/sleep 30
            fi
            printf 'Building for debugging...\\n[Computing dependencies]\\n'
            if [ -n "$SPECTRO_BUILD_SLEEP" ]; then /bin/sleep "$SPECTRO_BUILD_SLEEP"; fi
            if [ "${SPECTRO_BUILD_EXIT:-0}" != 0 ]; then
              printf 'Sources/App/Broken.swift:1:14: error: stub compile failure\\n' >&2
              exit "$SPECTRO_BUILD_EXIT"
            fi
            printf 'Build complete! (0.01 sec)\\n'
            """
        let product = """
            #!/bin/sh
            if [ -n "$SPECTRO_PID_FILE" ] && [ "$SPECTRO_PID_PHASE" = run ]; then
              printf '%s' "$$" > "$SPECTRO_PID_FILE"
              exec /bin/sleep 30
            fi
            printf '%s\\n' "$@" > "$SPECTRO_PRODUCT_ARGV_FILE"
            pwd -P > "$SPECTRO_PRODUCT_CWD_FILE"
            printf '%s\\n' "${SPECTRO_MIGRATION_FORMAT-unset}" > "$SPECTRO_PRODUCT_CWD_FILE.format"
            if [ "$SPECTRO_MIGRATION_FORMAT" = json ] && [ -n "$SPECTRO_STUB_JSON" ]; then
              printf '%s\\n' "$SPECTRO_STUB_JSON"
            else
              printf '%s\\n' "$SPECTRO_STUB_OUTPUT"
            fi
            if [ -n "$SPECTRO_STUB_STDERR" ]; then printf '%s\\n' "$SPECTRO_STUB_STDERR" >&2; fi
            exit "${SPECTRO_STUB_EXIT:-0}"
            """
        for (name, script) in [("swift", swift)] + products.map({ ($0, product) }) {
            let file = bin.appendingPathComponent(name)
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        return bin
    }

    @Test("Launcher builds quietly, then forwards argv, environment, root, project output and exit status")
    func launch() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = try tools(root, products: ["AlphaMigrations", "BetaMigrations"])
        let nested = root.appendingPathComponent("nested folder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let argsFile = root.appendingPathComponent("argv"), productArgs = root.appendingPathComponent("product-argv")
        let cwdFile = root.appendingPathComponent("product-cwd")
        let resolvedRoot = root.resolvingSymlinksInPath().path
        for product in ["AlphaMigrations", "BetaMigrations"] {
            try descriptor(root, product: product)
            try? FileManager.default.removeItem(at: argsFile)
            let env = ["PATH": bin.path, "DB_PORT": "invalid", "SPECTRO_ARGV_FILE": argsFile.path,
                       "SPECTRO_PRODUCT_ARGV_FILE": productArgs.path, "SPECTRO_PRODUCT_CWD_FILE": cwdFile.path,
                       "SPECTRO_STUB_OUTPUT": product + " runtime plan", "SPECTRO_STUB_EXIT": "0"]
            let result = try await run(["migrate", "plan", "--direction", "down", "--migration", "1700000001_example"], at: nested, env: env)
            #expect(result.code == 0, "\(result.output)")
            #expect(result.output == product + " runtime plan\n", "SwiftPM output must stay hidden on success")
            let builds = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
            #expect(builds == ["build", "--package-path", resolvedRoot, "--product", product, "--"])
            let args = try String(contentsOf: productArgs, encoding: .utf8).split(separator: "\n").map(String.init)
            #expect(args == ["plan", "--direction", "down", "--migration", "1700000001_example"])
            let cwd = try String(contentsOf: cwdFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == resolvedRoot)
            let format = try String(contentsOf: URL(fileURLWithPath: cwdFile.path + ".format"), encoding: .utf8)
            #expect(format == "unset\n", "Without a terminal the launcher must not ask for JSON")
            let failed = try await run(["migrate", "up"], at: nested,
                env: env.merging(["SPECTRO_STUB_EXIT": "23"]) { _, new in new })
            #expect(failed.code == 23)
            #expect(failed.output == product + " runtime plan\n")
        }
        try "// nested package".write(to: nested.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let bounded = try await run(["migrate", "plan"], at: nested)
        #expect(bounded.code != 0)
        #expect(!bounded.output.contains("BetaMigrations runtime plan"))
    }

    @Test("A failed build shows SwiftPM's output and does not run the project")
    func failedBuild() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = try tools(root, products: ["AppMigrations"])
        try descriptor(root)
        let productArgs = root.appendingPathComponent("product-argv")
        let env = ["PATH": bin.path, "SPECTRO_ARGV_FILE": root.appendingPathComponent("argv").path,
                   "SPECTRO_PRODUCT_ARGV_FILE": productArgs.path,
                   "SPECTRO_PRODUCT_CWD_FILE": root.appendingPathComponent("product-cwd").path,
                   "SPECTRO_STUB_OUTPUT": "project ran", "SPECTRO_BUILD_EXIT": "1"]
        let result = try await run(["migrate", "up"], at: root, env: env)
        #expect(result.code == 1)
        #expect(result.output.contains("Sources/App/Broken.swift:1:14: error: stub compile failure"), "\(result.output)")
        #expect(result.output.contains("Building for debugging..."))
        #expect(!result.output.contains("project ran"))
        #expect(!FileManager.default.fileExists(atPath: productArgs.path))
    }

    @Test("A slow build says that the project is being built")
    func slowBuild() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = try tools(root, products: ["AppMigrations"])
        try descriptor(root)
        let env = ["PATH": bin.path, "SPECTRO_ARGV_FILE": root.appendingPathComponent("argv").path,
                   "SPECTRO_PRODUCT_ARGV_FILE": root.appendingPathComponent("product-argv").path,
                   "SPECTRO_PRODUCT_CWD_FILE": root.appendingPathComponent("product-cwd").path,
                   "SPECTRO_STUB_OUTPUT": "project ran", "SPECTRO_BUILD_SLEEP": "3"]
        let result = try await run(["migrate", "up"], at: root, env: env)
        #expect(result.code == 0, "\(result.output)")
        #expect(result.output.contains("Building AppMigrations"), "\(result.output)")
        #expect(result.output.hasSuffix("project ran\n"), "\(result.output)")
        #expect(!result.output.contains("Build complete!"))
    }

    #if RichTerminal
    /// Opens a pseudo-terminal and returns its master descriptor and the slave's path.
    private func openTerminal() throws -> (Int32, String) {
        #if canImport(Darwin)
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(master >= 0)
        try #require(grantpt(master) == 0 && unlockpt(master) == 0)
        return (master, try #require(ptsname(master).map { String(cString: $0) }))
        #else
        // Glibc exposes posix_openpt and friends only under _XOPEN_SOURCE; use the
        // Linux ioctls directly. TIOCSPTLCK and TIOCGPTN are function-like macros.
        let master = open("/dev/ptmx", O_RDWR | O_NOCTTY)
        try #require(master >= 0)
        var unlock: Int32 = 0
        try #require(ioctl(master, UInt(0x4004_5431), &unlock) == 0)
        var number: UInt32 = 0
        try #require(ioctl(master, UInt(0x8004_5430), &number) == 0)
        return (master, "/dev/pts/\(number)")
        #endif
    }

    /// Runs the CLI with standard output on a pseudo-terminal, standard input empty and
    /// standard error in a file; returns the terminal's text without carriage returns.
    private func runInTerminal(_ arguments: [String], at root: URL, env: [String: String])
        async throws -> (code: Int32, output: String, errors: String) {
        let (master, path) = try openTerminal()
        defer { close(master) }
        let slave = open(path, O_RDWR | O_NOCTTY)
        try #require(slave >= 0)
        // A fresh pseudo-terminal has no size; give it a wide one, as a terminal window has.
        var size = winsize(ws_row: 50, ws_col: 160, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, UInt(TIOCSWINSZ), &size)
        let errorsFile = root.appendingPathComponent("stderr-\(UUID()).txt")
        FileManager.default.createFile(atPath: errorsFile.path, contents: nil)
        let errors = try FileHandle(forWritingTo: errorsFile)
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardError = errors
        process.environment = ProcessInfo.processInfo.environment.merging(env.merging(["NO_COLOR": "1"]) { a, _ in a }) { _, new in new }
        try process.run()
        close(slave)
        try errors.close()
        // Drain the terminal while the CLI runs, so a full buffer never blocks it.
        var output = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            let count = read(master, &buffer, buffer.count)
            if count > 0 { output += buffer[0..<count]; continue }
            if !process.isRunning { break }
            if ContinuousClock.now > deadline { kill(process.processIdentifier, SIGKILL); Issue.record("CLI timed out"); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        while case let count = read(master, &buffer, buffer.count), count > 0 { output += buffer[0..<count] }
        let text = String(decoding: output, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
        return (process.terminationStatus, text, try String(contentsOf: errorsFile, encoding: .utf8))
    }

    private func terminalEnv(_ root: URL, bin: URL, _ extra: [String: String]) -> [String: String] {
        ["PATH": bin.path, "SPECTRO_ARGV_FILE": root.appendingPathComponent("argv").path,
         "SPECTRO_PRODUCT_ARGV_FILE": root.appendingPathComponent("product-argv").path,
         "SPECTRO_PRODUCT_CWD_FILE": root.appendingPathComponent("product-cwd").path].merging(extra) { _, new in new }
    }

    @Test("On a terminal, the stream is drawn; standard error and the exit status pass through")
    func drawnStream() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = try tools(root, products: ["AppMigrations"])
        try descriptor(root)
        let up = [#"{"type":"begin","protocol":1,"command":"up"}"#,
                  #"{"type":"started","id":"1700000000_create_users","direction":"up"}"#,
                  #"{"type":"finished","id":"1700000000_create_users","direction":"up","durationMs":12}"#,
                  #"{"type":"summary","command":"up","count":1,"durationMs":20}"#].joined(separator: "\n")
        let result = try await runInTerminal(["migrate", "up"], at: root, env: terminalEnv(root, bin: bin, [
            "SPECTRO_STUB_JSON": up, "SPECTRO_STUB_OUTPUT": "text mode", "SPECTRO_STUB_STDERR": "a warning", "SPECTRO_STUB_EXIT": "3"]))
        #expect(result.code == 3)
        #expect(result.output.contains("Applying 1700000000_create_users"), "\(result.output)")
        #expect(result.output.contains("Applied 1700000000_create_users"), "\(result.output)")
        #expect(result.output.contains("Applied 1 migration in 20 ms"), "\(result.output)")
        #expect(!result.output.contains("{"), "\(result.output)")
        #expect(!result.output.contains("text mode"))
        #expect(result.errors == "a warning\n")
        let format = try String(contentsOf: root.appendingPathComponent("product-cwd.format"), encoding: .utf8)
        #expect(format == "json\n")

        let status = [#"{"type":"begin","protocol":1,"command":"status"}"#,
                      #"{"type":"migration","id":"1700000000_create_users","status":"completed","registered":true,"appliedAt":"2026-12-09T10:00:00.000Z"}"#,
                      #"{"type":"migration","id":"1700000001_add_email","status":"pending","registered":true}"#,
                      #"{"type":"migration","id":"1690000000_old","status":"completed","registered":false}"#,
                      #"{"type":"summary","command":"status","count":3,"durationMs":9}"#].joined(separator: "\n")
        let table = try await runInTerminal(["migrate", "status"], at: root, env: terminalEnv(root, bin: bin, ["SPECTRO_STUB_JSON": status]))
        #expect(table.code == 0)
        for text in ["Version", "1700000000_create_users", "create_users", "Completed", "Pending",
                     "missing from this artifact", "3 total: 2 applied, 1 pending, 0 failed"] {
            #expect(table.output.contains(text), "\(text) in \(table.output)")
        }

        // A status that failed, as when the database cannot be reached, ends without a summary.
        let failed = try await runInTerminal(["migrate", "status"], at: root, env: terminalEnv(root, bin: bin, [
            "SPECTRO_STUB_JSON": #"{"type":"begin","protocol":1,"command":"status"}"#,
            "SPECTRO_STUB_STDERR": "Error: Database connection failed", "SPECTRO_STUB_EXIT": "1"]))
        #expect(failed.code == 1)
        #expect(!failed.output.contains("No migrations") && !failed.output.contains("Version"), "\(failed.output)")
        #expect(failed.errors == "Error: Database connection failed\n")
    }

    @Test("On a terminal, text from an older executable, text before begin, and bad lines pass through", arguments: [
        "Migrations applied.",
        "Booting the app\n" + #"{"type":"begin","protocol":1,"command":"up"}"#,
        #"{"type":"begin","protocol":1,"command":"up"}"# + "\nnot json\n" + #"{"type":"summary","command":"up","count":0,"durationMs":1}"#,
    ])
    func drawnFallback(stream: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = try tools(root, products: ["AppMigrations"])
        try descriptor(root)
        let result = try await runInTerminal(["migrate", "up"], at: root, env: terminalEnv(root, bin: bin, ["SPECTRO_STUB_JSON": stream]))
        #expect(result.code == 0)
        if stream.hasPrefix("{") {
            #expect(result.output.contains("not json\n"), "\(result.output)")
            #expect(result.output.contains("No pending migrations."), "\(result.output)")
        } else {
            #expect(result.output == stream + "\n", "\(result.output)")
        }
        let plan = try await runInTerminal(["migrate", "plan"], at: root, env: terminalEnv(root, bin: bin, [
            "SPECTRO_STUB_JSON": stream, "SPECTRO_STUB_OUTPUT": "-- plan text"]))
        #expect(plan.output == "-- plan text\n")
    }
    #endif

    @Test("SIGINT and SIGTERM reach and reap the launched process", arguments: [SIGINT, SIGTERM], ["build", "run"])
    func signals(number: Int32, phase: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try descriptor(root)
        let tools = try tools(root, products: ["AppMigrations"])
        let pidFile = root.appendingPathComponent("pid")
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["migrate", "up"]
        process.currentDirectoryURL = root
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["PATH": tools.path, "SPECTRO_PID_FILE": pidFile.path, "SPECTRO_PID_PHASE": phase,
             "SPECTRO_ARGV_FILE": root.appendingPathComponent("argv").path]) { _, new in new }
        try process.run()
        let startedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: pidFile.path), ContinuousClock.now < startedDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let child = try #require(Int32(pidText))
        #expect(getpgid(child) == child)
        kill(process.processIdentifier, number)
        let endedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while process.isRunning, ContinuousClock.now < endedDeadline { try await Task.sleep(for: .milliseconds(20)) }
        if process.isRunning {
            kill(child, SIGKILL)
            kill(process.processIdentifier, SIGKILL)
            Issue.record("Signal did not terminate the child")
            while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        }
        // Foundation exposes a raw signal number for signal termination;
        // compare the exit status that a shell observes in either case.
        let exitStatus = process.terminationReason == .uncaughtSignal
            ? 128 + process.terminationStatus : process.terminationStatus
        #expect(exitStatus == 128 + number,
                "termination reason: \(process.terminationReason), raw status: \(process.terminationStatus)")
        #expect(kill(child, 0) == -1)
    }

}
