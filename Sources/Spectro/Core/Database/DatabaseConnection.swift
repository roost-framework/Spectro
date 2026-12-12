import NIOConcurrencyHelpers
import NIOCore
import PostgresNIO
import Foundation
import Logging
import NIOSSL

public actor DatabaseConnection {
    private nonisolated let client: PostgresClient
    /// Runs `client.run()`, which must be running while the client leases connections.
    /// Cancelling it closes every connection and fails waiting and later requests.
    private nonisolated let clientRun: Task<Void, Never>
    /// The client's settings for one connection outside the pool: see `connectionFailure()`.
    private nonisolated let directConfiguration: PostgresConnection.Configuration
    /// Whether the pool has handed out a connection yet.
    private nonisolated let hasLeased = NIOLockedValueBox(false)
    /// How long the pool's first lease may take before the server is asked directly.
    private static let firstLeaseGrace: Duration = .seconds(1)
    private let configuration: DatabaseConfiguration
    private nonisolated let instrumentation: QueryInstrumentation
    private var isShutdown = false

    /// Tracks the number of in-flight query operations. shutdown() waits for
    /// this to reach zero before closing the pool, so it returns with them finished.
    private var activeOperations = 0
    private var shutdownContinuation: CheckedContinuation<Void, Never>?
    private var boundSavepoints = 0
    /// Open sandboxes and transactions bound to tasks, each with the tasks waiting for its
    /// connection. A key is present while one of its tasks holds the connection.
    private var openBindings: Set<UUID> = []
    private var bindingWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// The token of the task scope holding each bound connection.
    private var bindingHolds: [UUID: UUID] = [:]

    public init(configuration: DatabaseConfiguration) throws {
        self.configuration = configuration
        self.instrumentation = QueryInstrumentation(logger: configuration.logger, observer: configuration.onQuery)
        var tls = PostgresClient.Configuration.TLS.disable
        var directTLS = PostgresConnection.Configuration.TLS.disable
        if let tlsConfiguration = configuration.tlsConfiguration {
            // The client builds its context when it first connects; build one now so an
            // invalid configuration fails here, as it always has.
            directTLS = .require(try NIOSSLContext(configuration: tlsConfiguration))
            tls = .require(tlsConfiguration)
        }
        var directConfiguration = PostgresConnection.Configuration(
            host: configuration.hostname, port: configuration.port, username: configuration.username,
            password: configuration.password, database: configuration.database, tls: directTLS
        )
        // A host that drops packets must not add PostgresNIO's 10 seconds to a wait that already failed.
        directConfiguration.options.connectTimeout = .seconds(3)
        self.directConfiguration = directConfiguration
        var clientConfiguration = PostgresClient.Configuration(
            host: configuration.hostname,
            port: configuration.port,
            username: configuration.username,
            password: configuration.password,
            database: configuration.database,
            tls: tls
        )
        clientConfiguration.options.maximumConnections = configuration.maximumConnections
        let client = PostgresClient(configuration: clientConfiguration)
        self.client = client
        // Detached, so the client's background work inherits no task-local values,
        // such as a sandbox of the task that created this connection.
        self.clientRun = Task.detached { await client.run() }
    }

    deinit {
        clientRun.cancel()
    }

    /// Lease a pooled connection for `body`. Waiting for one honours cancellation, which
    /// throws `CancellationError`, and `connectionAcquireTimeout`, which throws
    /// `SpectroError.connectionPoolExhausted`. The limit never applies to `body`.
    ///
    /// The client retries a connection it cannot open without saying why, so a wait that
    /// runs out asks the server directly: if it cannot be reached with this configuration,
    /// the wait throws `SpectroError.connectionFailed` with the reason. Until the pool has
    /// handed out its first connection, that question is asked after `firstLeaseGrace`,
    /// so a wrong host, database or password fails in about a second.
    ///
    /// `body` runs in a child task, so the timer can stop the wait without cancelling the
    /// caller. Child tasks inherit the caller's cancellation and task-local values.
    private nonisolated func withConnection<T: Sendable>(
        _ body: @escaping @Sendable (PostgresConnection) async throws -> T
    ) async throws -> T {
        let client = self.client
        let timeout = configuration.connectionAcquireTimeout
        // Exactly one of the lease and the timer wins: the other sees the state already set.
        let state = NIOLockedValueBox(AcquireState.waiting)
        do {
            return try await withThrowingTaskGroup(of: T?.self) { group in
                group.addTask {
                    try await client.withConnection { connection in
                        let won = state.withLockedValue { state in
                            guard state == .waiting else { return false }
                            state = .leased
                            return true
                        }
                        guard won else { throw AcquireTimedOut() }
                        self.hasLeased.withLockedValue { $0 = true }
                        return try await body(connection)
                    }
                }
                if let timeout {
                    group.addTask {
                        // The sleeps are cancelled when the work finishes, or with the caller: no timeout then.
                        let deadline = ContinuousClock.now + timeout
                        var asked = false
                        var cause: (any Error)?
                        if timeout > Self.firstLeaseGrace, !self.hasLeased.withLockedValue({ $0 }) {
                            guard (try? await Task.sleep(for: Self.firstLeaseGrace)) != nil else { return nil }
                            cause = await self.connectionFailure()
                            asked = true
                        }
                        // A server that answered leaves the pool the rest of the wait.
                        if cause == nil {
                            guard (try? await Task.sleep(until: deadline)) != nil else { return nil }
                        }
                        let won = state.withLockedValue { state in
                            guard state == .waiting else { return false }
                            state = .timedOut
                            return true
                        }
                        guard won else { return nil }
                        if !asked { cause = await self.connectionFailure() }
                        throw AcquireTimedOut(cause: cause)
                    }
                }
                while let next = try await group.next() {
                    if let result = next {
                        group.cancelAll()
                        return result
                    }
                }
                preconditionFailure("The lease task returns or throws")
            }
        } catch let timedOut as AcquireTimedOut {
            if let cause = timedOut.cause { throw SpectroError.connectionFailed(underlying: cause) }
            throw SpectroError.connectionPoolExhausted
        } catch where Task.isCancelled && state.withLockedValue({ $0 != .leased }) {
            throw CancellationError()
        }
    }

    /// Opens one connection outside the pool and closes it. Returns why it could not be
    /// opened: the server's refusal, or the network error. `nil` means the server accepts
    /// this configuration, so a wait that ran out was for a busy pool.
    private nonisolated func connectionFailure() async -> (any Error)? {
        do {
            let connection = try await PostgresConnection.connect(
                configuration: directConfiguration, id: 0,
                logger: Logger(label: "spectro.connection-check") { _ in SwiftLogNoOpLogHandler() }
            )
            try? await connection.close()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Operation Tracking

    private func beginOperation() throws {
        guard !isShutdown else {
            throw SpectroError.connectionFailed(underlying: DatabaseConnectionError.connectionClosed)
        }
        activeOperations += 1
    }

    private func endOperation() {
        activeOperations -= 1
        if activeOperations == 0, let continuation = shutdownContinuation {
            shutdownContinuation = nil
            continuation.resume()
        }
    }

    // MARK: - Query Execution

    public func executeQuery<T: Sendable>(
        sql: String,
        parameters: [PostgresData] = [],
        resultMapper: @Sendable @escaping (PostgresRow) throws -> T
    ) async throws -> [T] {
        if let binding = try binding() {
            return try await withBoundConnection(binding) { inTransaction in
                // Outside a transaction, a failed statement must not abort the sandbox.
                guard inTransaction || !binding.isSandbox else {
                    return try await Self.isolatedStatement(binding.context) {
                        try await binding.context.query(sql, parameters, mapper: resultMapper)
                    }
                }
                return try await binding.context.query(sql, parameters, mapper: resultMapper)
            }
        }
        try beginOperation()
        defer { endOperation() }

        let instrumentation = self.instrumentation
        let requested = ContinuousClock.now
        let rows: [PostgresRow]
        do {
            rows = try await withConnection { connection in
                let started = ContinuousClock.now
                return try await instrumentation.observe(
                    connection.query(sql, parameters).map(\.rows),
                    sql: sql, parameters: parameters, queued: requested.duration(to: started),
                    started: started, inTransaction: false, rowCount: \.count
                ).get()
            }
        } catch let error as CancellationError {
            throw error
        } catch SpectroError.connectionPoolExhausted {
            throw SpectroError.connectionPoolExhausted
        } catch SpectroError.connectionFailed(let underlying) {
            throw SpectroError.connectionFailed(underlying: underlying)
        } catch {
            throw SpectroError.queryExecutionFailed(sql: sql, error: error)
        }
        do { return try rows.map(resultMapper) }
        catch { throw SpectroError.queryExecutionFailed(sql: sql, error: error) }
    }

    public func executeUpdate(sql: String, parameters: [PostgresData] = []) async throws {
        _ = try await executeQuery(sql: sql, parameters: parameters) { _ in () }
    }

    public func execute(sql: String, parameters: [PostgresData] = []) async throws -> Int {
        try await executeUpdate(sql: sql, parameters: parameters)
        return 1
    }

    // MARK: - Transactions

    /// Reserve one physical session for a migration command. Session locks must
    /// span multiple transactions. Always retire this connection before releasing
    /// the pool slot, so locks and failed transactions cannot leak to another caller.
    internal func withMigrationSession<T: Sendable>(
        _ work: @Sendable (TransactionContext) async throws -> T
    ) async throws -> T {
        try beginOperation()
        defer { endOperation() }
        try Task.checkCancellation()
        let instrumentation = self.instrumentation
        // withConnection awaits its child tasks before returning, so `work` does not escape.
        return try await withoutActuallyEscaping(work) { work in try await withConnection { connection in
            do {
                let result = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    let result = try await work(TransactionContext(connection: connection, instrumentation: instrumentation))
                    try Task.checkCancellation()
                    return result
                } onCancel: {
                    // Closing an owned session interrupts SQL and releases server locks.
                    // The handler is removed before this connection is returned to the pool.
                    let _: EventLoopFuture<Void> = connection.close()
                }
                try await connection.close()
                return result
            } catch {
                // The pool drops a connection that closed while leased.
                try? await connection.close()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } }
    }

    /// Run `work` in a transaction on one pooled connection: committed when `work` returns,
    /// rolled back when it throws.
    ///
    /// Statements this pool runs from `work` and from tasks that inherit its task-local values,
    /// such as child tasks and `Task { }`, join the transaction, like `Repo` calls inside Ecto's
    /// `Repo.transaction`, and take turns on its connection. Statements from such a task after
    /// the transaction has ended throw `SpectroError.noActiveTransaction`. `Task.detached`
    /// inherits nothing and uses the pool, outside the transaction.
    ///
    /// Inside a transaction or a sandbox of this pool, `transaction` is a savepoint of it, whose
    /// isolation level applies: it commits with it, or rolls back alone and throws
    /// `SpectroError.transactionFailed`. It holds the connection until it ends, so other tasks'
    /// statements wait for it.
    public func transaction<T: Sendable>(
        isolation: TransactionIsolation = .readCommitted,
        _ work: @escaping @Sendable (TransactionContext) async throws -> T
    ) async throws -> T {
        if let binding = try binding() {
            boundSavepoints += 1
            let name = "spectro_nested_\(boundSavepoints)"
            return try await withBoundConnection(binding) { _ in try await binding.context.savepoint(named: name, work) }
        }
        try beginOperation()
        defer { endOperation() }
        return try await withConnection { connection in
            try await self.runTransaction(on: connection, isolation: isolation, work)
        }
    }

    private func runTransaction<T: Sendable>(
        on connection: PostgresConnection,
        isolation: TransactionIsolation,
        _ work: @escaping @Sendable (TransactionContext) async throws -> T
    ) async throws -> T {
        let binding = Binding(
            id: UUID(), isSandbox: false,
            context: TransactionContext(connection: connection, instrumentation: instrumentation)
        )
        let context = binding.context
        _ = try await context.run("BEGIN ISOLATION LEVEL \(isolation.sql)").get()
        openBindings.insert(binding.id)
        // `work` runs in the caller's task, so cancelling the caller cancels it. A cancelled
        // caller never commits, even if `work` finished: its statements are rolled back.
        let result: T
        do {
            result = try await bound(binding) { try await work(context) }
            try Task.checkCancellation()
            // Statements already sent precede the commit; later ones throw.
            openBindings.remove(binding.id)
            let commit = try await context.end("COMMIT").get()
            guard commit.metadata.command == "COMMIT" else {
                throw SpectroError.databaseError(reason: "PostgreSQL ended the transaction with \(commit.metadata.command)")
            }
        } catch {
            openBindings.remove(binding.id)
            do {
                _ = try await context.end("ROLLBACK").get()
            } catch let rollbackError {
                // The session's transaction state is unknown: never return it to the pool,
                // which drops a connection that closed while leased.
                try? await connection.close()
                throw SpectroError.transactionAndRollbackFailed(original: error, rollback: rollbackError)
            }
            throw SpectroError.transactionFailed(underlying: error)
        }
        return result
    }

    // MARK: - Task bindings

    /// The sandbox or transaction that each pool runs the current task's statements in.
    @TaskLocal private static var bindings: [ObjectIdentifier: Binding] = [:]
    /// The tokens of the holds on bound connections that the current task runs in.
    @TaskLocal private static var holds: Set<UUID> = []

    private struct Binding: Sendable {
        let id: UUID
        /// A sandbox runs each statement outside a transaction in a savepoint, and always rolls back.
        let isSandbox: Bool
        let context: TransactionContext
    }

    /// The current task's sandbox or transaction on this pool. Throws once it has ended, for a
    /// task such as `Task { }` that inherited it: its statements must not reach the pool.
    private func binding() throws -> Binding? {
        guard let binding = Self.bindings[ObjectIdentifier(self)] else { return nil }
        try checkOpen(binding)
        return binding
    }

    private func checkOpen(_ binding: Binding) throws {
        guard openBindings.contains(binding.id) else {
            guard binding.isSandbox else { throw SpectroError.noActiveTransaction }
            throw SpectroError.invalidQuery("A statement ran after the sandbox it inherited ended. Await tasks started in a sandbox before it returns.")
        }
    }

    /// Run `body` with `binding` as this pool's, keeping those of other pools.
    private func bound<T: Sendable>(_ binding: Binding, _ body: () async throws -> T) async throws -> T {
        var bindings = Self.bindings
        bindings[ObjectIdentifier(self)] = binding
        return try await Self.$bindings.withValue(bindings) { try await body() }
    }

    /// Run `work` once no other task holds the bound connection. `work` learns whether it
    /// runs inside a hold of the current task, such as a nested transaction.
    private func withBoundConnection<T: Sendable>(
        _ binding: Binding,
        _ work: @Sendable (_ inTransaction: Bool) async throws -> T
    ) async throws -> T {
        if let hold = bindingHolds[binding.id], Self.holds.contains(hold) { return try await work(true) }
        if bindingWaiters[binding.id] != nil {
            await withCheckedContinuation { bindingWaiters[binding.id, default: []].append($0) }
        } else {
            bindingWaiters[binding.id] = []
        }
        // A fresh token: a task that inherits it and outlives the hold waits like the others.
        let hold = UUID()
        bindingHolds[binding.id] = hold
        defer {
            bindingHolds[binding.id] = nil
            if let next = bindingWaiters[binding.id]?.first {
                bindingWaiters[binding.id]?.removeFirst()
                next.resume()
            } else {
                bindingWaiters[binding.id] = nil
            }
        }
        try checkOpen(binding)
        return try await Self.$holds.withValue(Self.holds.union([hold])) { try await work(false) }
    }

    // MARK: - Sandbox

    /// Run `body` in a transaction that is always rolled back, like Ecto's SQL sandbox.
    ///
    /// Statements this pool runs from `body` and from tasks that inherit its task-local
    /// values, such as child tasks and `Task { }`, use that transaction, so data written there
    /// is visible to them and is discarded afterwards. Each statement outside a transaction
    /// runs in its own savepoint, so a failed one leaves the sandbox usable. `transaction`
    /// becomes a savepoint, and holds the connection until it ends, so other tasks' statements
    /// wait for it. `Task.detached` uses the pool as usual. Statements after the sandbox ends throw.
    /// A sandbox started inside a transaction of this pool takes its own connection, as before.
    public func sandbox<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if let binding = try binding(), binding.isSandbox { return try await body() }
        try beginOperation()
        defer { endOperation() }
        // withConnection awaits its child tasks before returning, so `body` does not escape.
        return try await withoutActuallyEscaping(body) { body in
            try await withConnection { connection in try await self.runSandbox(on: connection, body) }
        }
    }

    private func runSandbox<T: Sendable>(
        on connection: PostgresConnection,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        let binding = Binding(
            id: UUID(), isSandbox: true,
            context: TransactionContext(connection: connection, instrumentation: instrumentation)
        )
        openBindings.insert(binding.id)
        let result: Result<T, any Error>
        do {
            try await binding.context.execute("BEGIN")
            result = .success(try await bound(binding) { try await body() })
        } catch {
            result = .failure(error)
        }
        // Statements already sent precede the rollback on the connection; later ones throw,
        // including those of transaction contexts that tasks outliving the body still hold.
        openBindings.remove(binding.id)
        do {
            _ = try await binding.context.end("ROLLBACK").get()
        } catch {
            // Never return a connection with an open transaction to the pool.
            try? await connection.close()
            if case .success = result { throw SpectroError.queryExecutionFailed(sql: "ROLLBACK", error: error) }
        }
        return try result.get()
    }

    /// Run one statement in a savepoint, so its failure does not abort the sandbox transaction.
    private static func isolatedStatement<T: Sendable>(
        _ context: TransactionContext,
        _ statement: () async throws -> T
    ) async throws -> T {
        let name = "spectro_sandbox_statement".quoted
        try await context.execute("SAVEPOINT \(name)")
        do {
            let result = try await statement()
            try await context.execute("RELEASE SAVEPOINT \(name)")
            return result
        } catch {
            try? await context.execute("ROLLBACK TO SAVEPOINT \(name)")
            try? await context.execute("RELEASE SAVEPOINT \(name)")
            throw error
        }
    }

    // MARK: - Lifecycle

    public nonisolated var config: DatabaseConfiguration { configuration }

    /// Gracefully shuts down the database connection pool.
    ///
    /// Refuses new operations, waits for in-flight ones to complete, then closes
    /// every pooled connection and returns once they are closed.
    public func shutdown() async {
        guard !isShutdown else { return }
        isShutdown = true

        if activeOperations > 0 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.shutdownContinuation = continuation
            }
        }

        clientRun.cancel()
        await clientRun.value
    }

    /// Teardown for synchronous callers that cannot await `shutdown()`. It closes the pool
    /// and returns without waiting: in-flight operations fail, and connections finish
    /// closing in the background. Safe to call more than once, and after `shutdown()`.
    nonisolated public func syncShutdown() {
        clientRun.cancel()
    }

    // MARK: - Health Check

    public func testConnection() async throws -> String {
        let result = try await executeQuery(
            sql: "SELECT version() as version",
            resultMapper: { row in
                let randomAccess = row.makeRandomAccess()
                guard let version = randomAccess[data: "version"].string else {
                    throw SpectroError.resultDecodingFailed(column: "version", expectedType: "String")
                }
                return version
            }
        )
        guard let version = result.first else {
            throw SpectroError.unexpectedResultCount(expected: 1, actual: 0)
        }
        return version
    }
}

// MARK: - DatabaseConfiguration

/// Connection credentials, pool sizing, and optional TLS settings for PostgreSQL.
///
/// Pass a value to ``Spectro/Spectro/init(configuration:)`` or a database connection.
/// See <doc:TransactionsAndConfiguration> for environment loading and lifecycle.
public struct DatabaseConfiguration: Sendable {
    public let hostname: String
    public let port: Int
    public let username: String
    public let password: String
    public let database: String
    /// With `numberOfThreads`, sizes the pool: it opens at most
    /// `maxConnectionsPerEventLoop × numberOfThreads` connections, the total the pool of
    /// Spectro 3.0 kept. For a pool of `n` connections, pass `n` here and `1` for `numberOfThreads`.
    public let maxConnectionsPerEventLoop: Int
    /// A factor of the pool's size; see `maxConnectionsPerEventLoop`. Connections run on
    /// PostgresNIO's shared event loops, so it no longer sets a number of threads.
    public let numberOfThreads: Int
    public let tlsConfiguration: TLSConfiguration?
    /// How long a statement, transaction, sandbox, or migration session waits for a pooled
    /// connection before throwing `SpectroError.connectionPoolExhausted`. It bounds only the
    /// wait, never the work done with the connection. `nil` waits until the task is cancelled.
    public let connectionAcquireTimeout: Duration?
    /// Receives a debug message for each statement, with its SQL and timings but not its
    /// bound values. `nil`, the default, logs nothing.
    public let logger: Logger?
    /// Receives a `QueryEvent` for each statement, for metrics or tracing.
    public let onQuery: QueryObserver?

    public init(
        hostname: String = "localhost",
        port: Int = 5432,
        username: String,
        password: String,
        database: String,
        maxConnectionsPerEventLoop: Int = 4,
        numberOfThreads: Int = System.coreCount,
        tlsConfiguration: TLSConfiguration? = nil,
        connectionAcquireTimeout: Duration? = .seconds(10),
        logger: Logger? = nil,
        onQuery: QueryObserver? = nil
    ) {
        self.connectionAcquireTimeout = connectionAcquireTimeout
        self.hostname = hostname
        self.port = port
        self.username = username
        self.password = password
        self.database = database
        self.maxConnectionsPerEventLoop = maxConnectionsPerEventLoop
        self.numberOfThreads = numberOfThreads
        self.tlsConfiguration = tlsConfiguration
        self.logger = logger
        self.onQuery = onQuery
    }

    /// The most connections the pool opens, at least one.
    var maximumConnections: Int {
        let (product, overflow) = maxConnectionsPerEventLoop.multipliedReportingOverflow(by: numberOfThreads)
        return overflow ? .max : max(1, product)
    }

    public static func fromEnvironment() throws -> DatabaseConfiguration {
        guard let username = ProcessInfo.processInfo.environment["DB_USER"] else {
            throw SpectroError.missingEnvironmentVariable("DB_USER")
        }
        guard let password = ProcessInfo.processInfo.environment["DB_PASSWORD"] else {
            throw SpectroError.missingEnvironmentVariable("DB_PASSWORD")
        }
        guard let database = ProcessInfo.processInfo.environment["DB_NAME"] else {
            throw SpectroError.missingEnvironmentVariable("DB_NAME")
        }
        let hostname = ProcessInfo.processInfo.environment["DB_HOST"] ?? "localhost"
        let port = Int(ProcessInfo.processInfo.environment["DB_PORT"] ?? "5432") ?? 5432
        return DatabaseConfiguration(
            hostname: hostname,
            port: port,
            username: username,
            password: password,
            database: database
        )
    }
}

/// Printing, interpolating, or dumping a configuration redacts its password.
extension DatabaseConfiguration: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "DatabaseConfiguration(hostname: \(hostname), port: \(port), username: \(username), password: <redacted>, "
            + "database: \(database), maxConnectionsPerEventLoop: \(maxConnectionsPerEventLoop), "
            + "numberOfThreads: \(numberOfThreads), tls: \(tlsConfiguration == nil ? "disabled" : "enabled"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "hostname": hostname, "port": port, "username": username, "password": "<redacted>",
            "database": database, "maxConnectionsPerEventLoop": maxConnectionsPerEventLoop,
            "numberOfThreads": numberOfThreads, "tlsConfiguration": tlsConfiguration as Any,
        ], displayStyle: .struct)
    }
}

// MARK: - TransactionContext

/// Statements on one leased connection: a transaction, a savepoint, a sandbox, or a migration
/// session. It stops sending statements once it ends, before its connection returns to the pool.
public struct TransactionContext: Sendable {
    let connection: PostgresConnection
    let instrumentation: QueryInstrumentation
    private let lifetime: TransactionLifetime

    init(connection: PostgresConnection, instrumentation: QueryInstrumentation) {
        self.init(connection: connection, instrumentation: instrumentation, lifetime: TransactionLifetime(parent: nil))
    }

    private init(connection: PostgresConnection, instrumentation: QueryInstrumentation, lifetime: TransactionLifetime) {
        self.connection = connection
        self.instrumentation = instrumentation
        self.lifetime = lifetime
    }

    /// A context for part of this transaction, such as a savepoint, that can end on its own.
    /// It also stops working when this context ends.
    func scope() -> TransactionContext {
        TransactionContext(connection: connection, instrumentation: instrumentation, lifetime: TransactionLifetime(parent: lifetime))
    }

    /// Send one statement on the pinned connection and report it. Once the transaction has
    /// ended, the statement fails with `SpectroError.noActiveTransaction` instead of reaching
    /// a connection that may be serving someone else.
    func run(_ sql: String, _ parameters: [PostgresData] = []) -> EventLoopFuture<[PostgresRow]> {
        lifetime.whileOpen { send(sql, parameters).map(\.rows) }
            ?? connection.eventLoop.makeFailedFuture(SpectroError.noActiveTransaction)
    }

    /// Send the statement that ends this context, such as `COMMIT`; later statements fail.
    func end(_ sql: String) -> EventLoopFuture<PostgresQueryResult> {
        lifetime.close { send(sql, []) }
    }

    /// End this context without a statement.
    func invalidate() {
        lifetime.close {}
    }

    /// A nested transaction: a savepoint, with the errors `transaction` throws. The context
    /// `work` receives stops working when the savepoint ends.
    func savepoint<T: Sendable>(
        named name: String,
        _ work: (TransactionContext) async throws -> T
    ) async throws -> T {
        let name = name.quoted
        let scope = scope()
        try await scope.execute("SAVEPOINT \(name)")
        do {
            let result = try await work(scope)
            _ = try await scope.end("RELEASE SAVEPOINT \(name)").get()
            return result
        } catch {
            scope.invalidate()
            do {
                try await execute("ROLLBACK TO SAVEPOINT \(name)")
            } catch let rollbackError {
                throw SpectroError.transactionAndRollbackFailed(original: error, rollback: rollbackError)
            }
            throw SpectroError.transactionFailed(underlying: error)
        }
    }

    private func send(_ sql: String, _ parameters: [PostgresData]) -> EventLoopFuture<PostgresQueryResult> {
        instrumentation.observe(
            connection.query(sql, parameters),
            sql: sql, parameters: parameters, queued: nil, started: .now, inTransaction: true, rowCount: \.count
        )
    }

    public func query<T: Sendable>(
        _ sql: String,
        _ parameters: [PostgresData] = [],
        mapper: @Sendable @escaping (PostgresRow) throws -> T
    ) async throws -> [T] {
        do {
            return try await run(sql, parameters).get().map(mapper)
        } catch let error as SpectroError where error.isNoActiveTransaction {
            throw error
        } catch {
            throw SpectroError.queryExecutionFailed(sql: sql, error: error)
        }
    }

    public func execute(_ sql: String, _ parameters: [PostgresData] = []) async throws {
        _ = try await query(sql, parameters) { _ in () }
    }
}

/// Whether a transaction context may still send statements. Sending holds the locks of the
/// context and its parents, so a statement is either sent before the one that ends them or fails.
/// `@unchecked Sendable`: `lock` guards `open`, its only mutable state. (`Mutex` needs macOS 15.)
private final class TransactionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private let parent: TransactionLifetime?

    init(parent: TransactionLifetime?) {
        self.parent = parent
    }

    func whileOpen<T>(_ body: () -> T) -> T? {
        guard let parent else { return lock.withLock { open ? body() : nil } }
        return parent.whileOpen { lock.withLock { open ? body() : nil } } ?? nil
    }

    func close<T>(_ body: () -> T) -> T {
        lock.withLock {
            open = false
            return body()
        }
    }
}

private extension SpectroError {
    var isNoActiveTransaction: Bool {
        if case .noActiveTransaction = self { return true }
        return false
    }
}

// MARK: - Internal

private enum DatabaseConnectionError: Error {
    case connectionClosed
    case invalidConfiguration
}

/// Who took a connection request: the lease, or the acquire timeout.
private enum AcquireState: Sendable {
    case waiting, leased, timedOut
}

/// The wait for a connection ran out. `cause` is why the server cannot be reached, if it cannot.
private struct AcquireTimedOut: Error {
    var cause: (any Error)?
}
