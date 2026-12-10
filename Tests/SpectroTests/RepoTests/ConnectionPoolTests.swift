import Foundation
import Testing
@testable import Spectro

extension DatabaseIntegrationTests {
@Suite("Connection pool")
struct ConnectionPoolTests {
    /// A pool of `maxConnectionsPerEventLoop × numberOfThreads` connections.
    private func makeConnection(
        connections: Int, acquireTimeout: Duration? = .seconds(10)
    ) throws -> DatabaseConnection {
        try DatabaseConnection(configuration: DatabaseConfiguration(
            hostname: TestDatabase.hostname, port: TestDatabase.port, username: TestDatabase.username,
            password: TestDatabase.password, database: TestDatabase.database,
            maxConnectionsPerEventLoop: connections, numberOfThreads: 1,
            connectionAcquireTimeout: acquireTimeout
        ))
    }

    private func isPoolExhausted(_ error: any Error) -> Bool {
        switch error {
        case SpectroError.connectionPoolExhausted: return true
        case SpectroError.transactionFailed(let underlying): return isPoolExhausted(underlying)
        default: return false
        }
    }

    /// Start a transaction that holds the pool's connection until `release` yields, and
    /// return once it holds it.
    private func holdConnection(
        _ db: DatabaseConnection, until release: AsyncStream<Void>
    ) async -> Task<Int, any Error> {
        let (held, signal) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            try await db.transaction { _ in
                signal.yield()
                for await _ in release { break }
                return 42
            }
        }
        for await _ in held { break }
        return task
    }

    @Test("The pool size is maxConnectionsPerEventLoop × numberOfThreads, at least one")
    func poolSize() {
        func size(_ perLoop: Int, _ threads: Int) -> Int {
            DatabaseConfiguration(username: "u", password: "p", database: "d",
                                  maxConnectionsPerEventLoop: perLoop, numberOfThreads: threads).maximumConnections
        }
        #expect(size(4, 3) == 12)
        #expect(size(1, 1) == 1)
        #expect(size(0, 8) == 1)
        #expect(size(.max, 2) == .max)
    }

    @Test("More concurrent queries than connections all complete")
    func moreQueriesThanConnections() async throws {
        let db = try makeConnection(connections: 2)
        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<40 {
                group.addTask {
                    try await db.executeQuery(sql: "SELECT $1::int AS n, pg_sleep(0.01)", parameters: [.init(int: i)]) {
                        $0.makeRandomAccess()[data: "n"].int ?? -1
                    }.first ?? -1
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results.sorted() == Array(0..<40))
        await db.shutdown()
    }

    @Test("The default wait for a connection is 10 seconds")
    func defaultAcquireTimeout() {
        #expect(DatabaseConfiguration(username: "u", password: "p", database: "d").connectionAcquireTimeout == .seconds(10))
    }

    @Test("Waiting longer than the acquire timeout throws connectionPoolExhausted")
    func acquireTimeoutExpires() async throws {
        let db = try makeConnection(connections: 1, acquireTimeout: .milliseconds(300))
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        let holder = await holdConnection(db, until: release)

        let started = ContinuousClock.now
        do {
            _ = try await db.executeQuery(sql: "SELECT 1 AS one") { _ in 1 }
            Issue.record("Expected connectionPoolExhausted")
        } catch {
            #expect(isPoolExhausted(error), "\(error)")
        }
        let waited = started.duration(to: .now)
        #expect(waited >= .milliseconds(250) && waited < .seconds(5), "Waited \(waited)")

        releaseSignal.yield()
        #expect(try await holder.value == 42)
        #expect(try await db.executeQuery(sql: "SELECT 1 AS one") { _ in 1 } == [1])
        await db.shutdown()
    }

    /// The error of a statement on a pool that cannot connect, with how long it took.
    private func connectionError(
        port: Int = TestDatabase.port, database: String, acquireTimeout: Duration
    ) async throws -> (error: SpectroError?, waited: Duration) {
        let db = try DatabaseConnection(configuration: DatabaseConfiguration(
            hostname: TestDatabase.hostname, port: port, username: TestDatabase.username,
            password: TestDatabase.password, database: database, connectionAcquireTimeout: acquireTimeout
        ))
        let started = ContinuousClock.now
        var failure: SpectroError?
        do {
            _ = try await db.testConnection()
        } catch {
            failure = error as? SpectroError
        }
        let waited = started.duration(to: .now)
        await db.shutdown()
        return (failure, waited)
    }

    @Test("A database the server refuses fails with the server's reason, without waiting out a long timeout",
          arguments: [Duration.milliseconds(300), .seconds(30)])
    func refusedConnectionSaysWhy(acquireTimeout: Duration) async throws {
        let (error, waited) = try await connectionError(database: "spectro_no_such_database", acquireTimeout: acquireTimeout)
        guard case .connectionFailed = error else {
            Issue.record("Expected connectionFailed, got \(String(describing: error))")
            return
        }
        #expect(error?.serverError?.sqlState == "3D000")
        #expect(error?.localizedDescription.contains("spectro_no_such_database") == true, "\(error?.localizedDescription ?? "")")
        #expect(waited < .seconds(10), "Waited \(waited)")
    }

    @Test("A server that does not answer fails with connectionFailed and the network error")
    func unreachableServerSaysWhy() async throws {
        // Nothing listens on port 1.
        let (error, waited) = try await connectionError(port: 1, database: TestDatabase.database, acquireTimeout: .seconds(30))
        guard case .connectionFailed = error else {
            Issue.record("Expected connectionFailed, got \(String(describing: error))")
            return
        }
        #expect(error?.serverError == nil)
        // The network error itself, which depends on the host: refused, or timed out behind a firewall.
        let description = error?.localizedDescription ?? ""
        #expect(description.hasPrefix("Database connection failed: ") && !description.contains("PSQLError"), "\(description)")
        #expect(waited < .seconds(10), "Waited \(waited)")
    }

    @Test("The outer repository inside a transaction on a pool of one joins the transaction")
    func outerRepoInsideTransaction() async throws {
        let spectro = try Spectro(configuration: DatabaseConfiguration(
            hostname: TestDatabase.hostname, port: TestDatabase.port, username: TestDatabase.username,
            password: TestDatabase.password, database: TestDatabase.database,
            maxConnectionsPerEventLoop: 1, numberOfThreads: 1, connectionAcquireTimeout: .milliseconds(300)
        ))
        let outer = spectro.repository()
        try await outer.transaction { _ in try await outer.executeRawSQL("SELECT 1") }
        // Task.detached runs outside the transaction, so it waits for the one connection.
        do {
            try await outer.transaction { _ in try await Task.detached { try await outer.executeRawSQL("SELECT 1") }.value }
            Issue.record("Expected connectionPoolExhausted")
        } catch {
            #expect(isPoolExhausted(error), "\(error)")
        }
        try await outer.executeRawSQL("SELECT 1")
        await spectro.shutdown()
    }

    @Test("The acquire timeout never cuts short work on a leased connection")
    func longWorkOutlivesTimeout() async throws {
        let db = try makeConnection(connections: 1, acquireTimeout: .milliseconds(200))
        _ = try await db.executeQuery(sql: "SELECT pg_sleep(0.6)") { _ in () }
        let value = try await db.transaction { tx in
            try await tx.execute("SELECT pg_sleep(0.3)")
            try await Task.sleep(for: .milliseconds(300))
            return 7
        }
        #expect(value == 7)
        await db.shutdown()
    }

    @Test("Cancelling a task waiting for a connection releases it at once with CancellationError",
          arguments: [nil, Duration.seconds(10)])
    func cancelledWaiterIsReleased(acquireTimeout: Duration?) async throws {
        let db = try makeConnection(connections: 1, acquireTimeout: acquireTimeout)
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        let holder = await holdConnection(db, until: release)

        let started = ContinuousClock.now
        let waiter = Task { try await db.executeQuery(sql: "SELECT 1 AS one") { _ in 1 } }
        // Without a limit, the waiter is still waiting well past a short one.
        try await Task.sleep(for: .milliseconds(500))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(started.duration(to: .now) < .seconds(5), "The waiter must not wait for the held connection")

        // The pool still serves the holder and later callers.
        releaseSignal.yield()
        #expect(try await holder.value == 42)
        #expect(try await db.executeQuery(sql: "SELECT 1 AS one") { _ in 1 } == [1])
        await db.shutdown()
    }

    @Test("Shutdown waits for operations in flight, then refuses new ones")
    func shutdownFinishesQueries() async throws {
        let db = try makeConnection(connections: 1)
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        let holder = await holdConnection(db, until: release)
        // Queued behind the held connection.
        let queued = (0..<5).map { i in
            Task { try await db.executeQuery(sql: "SELECT $1::int AS n", parameters: [.init(int: i)]) { _ in i } }
        }

        let shutdown = Task { await db.shutdown() }
        try await Task.sleep(for: .milliseconds(100))
        releaseSignal.yield()
        await shutdown.value

        #expect(try await holder.value == 42, "The transaction in flight completes")
        for (i, task) in queued.enumerated() {
            // A query either entered before shutdown and completed, or was refused whole.
            do {
                #expect(try await task.value == [i])
            } catch let error as SpectroError {
                guard case .connectionFailed = error else { throw error }
            }
        }
        await #expect(throws: SpectroError.self) {
            try await db.executeQuery(sql: "SELECT 1") { _ in () }
        }
    }

    @Test("Shutdown of an idle pool returns, and repeating it is harmless")
    func shutdownIdle() async throws {
        let db = try makeConnection(connections: 1)
        _ = try await db.testConnection()
        await db.shutdown()
        await db.shutdown()
        db.syncShutdown()
    }
}
}
