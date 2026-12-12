import Foundation
import Testing
@testable import Spectro

@Schema("txbind_owners")
struct TxBindOwner {
    @ID var id: UUID
    @Column var name: String
    @HasMany var pets: [TxBindPet]
}

@Schema("txbind_pets")
struct TxBindPet {
    @ID var id: UUID
    @Column var name: String
    @ForeignKey var txBindOwnerId: UUID
}

private struct Rejected: Error {}

/// Collects values reported from event loop threads.
private final class Events: @unchecked Sendable {
    // `@unchecked Sendable`: `lock` guards `storage`, its only mutable state.
    private let lock = NSLock()
    private var storage: [QueryEvent] = []
    func append(_ value: QueryEvent) { lock.withLock { storage.append(value) } }
    var values: [QueryEvent] { lock.withLock { storage } }
}

extension DatabaseIntegrationTests {
@Suite("Statements through the outer repository join its transaction", .serialized)
struct TransactionBindingTests {
    private static func configuration(
        connections: Int = 2, acquireTimeout: Duration? = .seconds(10), onQuery: QueryObserver? = nil
    ) -> DatabaseConfiguration {
        DatabaseConfiguration(
            hostname: TestDatabase.hostname, port: TestDatabase.port, username: TestDatabase.username,
            password: TestDatabase.password, database: TestDatabase.database,
            maxConnectionsPerEventLoop: connections, numberOfThreads: 1,
            connectionAcquireTimeout: acquireTimeout, onQuery: onQuery
        )
    }

    private func withSpectro(
        _ configuration: DatabaseConfiguration = configuration(),
        _ body: (Spectro) async throws -> Void
    ) async throws {
        let setup = try await TestDatabase.sharedRepo()
        try await setup.executeRawSQL(#"DROP TABLE IF EXISTS "txbind_pets", "txbind_owners""#)
        try await setup.executeRawSQL(#"CREATE TABLE "txbind_owners" ("id" UUID PRIMARY KEY DEFAULT gen_random_uuid(), "name" TEXT NOT NULL UNIQUE)"#)
        try await setup.executeRawSQL(#"CREATE TABLE "txbind_pets" ("id" UUID PRIMARY KEY DEFAULT gen_random_uuid(), "name" TEXT NOT NULL, "tx_bind_owner_id" UUID NOT NULL)"#)
        let spectro = try Spectro(configuration: configuration)
        do {
            try await body(spectro)
        } catch {
            await spectro.shutdown()
            throw error
        }
        await spectro.shutdown()
    }

    /// Committed owners, read on another pool.
    private func committed() async throws -> [String] {
        try await TestDatabase.sharedRepo().all(TxBindOwner.self).map(\.name).sorted()
    }

    private func isEnded(_ error: any Error) -> Bool {
        if case SpectroError.noActiveTransaction = error { return true }
        return false
    }

    private func names(_ repo: any Repo) async throws -> [String] {
        try await repo.all(TxBindOwner.self).map(\.name).sorted()
    }

    @Test("The outer repository sees the transaction's writes and is rolled back with it")
    func outerRepoJoins() async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            await #expect(throws: SpectroError.self) {
                try await outer.transaction { tx in
                    _ = try await tx.insert(TxBindOwner(name: "from tx"))
                    #expect(try await names(outer) == ["from tx"])
                    _ = try await outer.insert(TxBindOwner(name: "from outer"))
                    #expect(try await names(tx) == ["from outer", "from tx"])
                    #expect(try await committed().isEmpty)
                    throw Rejected()
                }
            }
            let left = try await committed()
            #expect(left.isEmpty)
        }
    }

    @Test("A lazy relationship load inside a transaction sees an uncommitted row")
    func lazyLoad() async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            try await outer.transaction { tx in
                let owner = try await tx.insert(TxBindOwner(name: "o"))
                _ = try await tx.insert(TxBindPet(name: "p", txBindOwnerId: owner.id))
                let fetched = try #require(try await tx.get(TxBindOwner.self, id: owner.id))
                var pets = fetched.$pets
                #expect(try await pets.load(using: outer).map(\.name) == ["p"])
            }
        }
    }

    @Test("On a pool of one connection, the outer repository inside a transaction works")
    func poolOfOne() async throws {
        try await withSpectro(Self.configuration(connections: 1, acquireTimeout: .milliseconds(300))) { spectro in
            let outer = spectro.repository()
            try await outer.transaction { _ in
                _ = try await outer.insert(TxBindOwner(name: "a"))
                try await outer.executeRawSQL("SELECT 1")
            }
            #expect(try await names(outer) == ["a"])
        }
    }

    @Test("A nested transaction joins the outer one, through the outer or the transaction's repository",
          arguments: [false, true])
    func nestedSucceeds(throughTx: Bool) async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            try await outer.transaction { tx in
                let nested: any Repo = throughTx ? tx : outer
                let inner = try await nested.transaction { inner in
                    try await inner.insert(TxBindOwner(name: "inner")).name
                }
                #expect(inner == "inner")
                _ = try await tx.insert(TxBindOwner(name: "outer"))
                #expect(try await committed().isEmpty)
            }
            #expect(try await committed() == ["inner", "outer"])

            // Rolling back the outer transaction undoes the nested one.
            await #expect(throws: SpectroError.self) {
                try await outer.transaction { tx in
                    let nested: any Repo = throughTx ? tx : outer
                    try await nested.transaction { _ = try await $0.insert(TxBindOwner(name: "undone")) }
                    throw Rejected()
                }
            }
            #expect(try await committed() == ["inner", "outer"])
        }
    }

    @Test("A nested transaction that throws rolls back alone, wrapped in transactionFailed",
          arguments: [false, true])
    func nestedThrows(throughTx: Bool) async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            try await outer.transaction { tx in
                _ = try await tx.insert(TxBindOwner(name: "kept"))
                let nested: any Repo = throughTx ? tx : outer
                do {
                    try await nested.transaction { inner in
                        _ = try await inner.insert(TxBindOwner(name: "dropped"))
                        // A server error aborts only the nested transaction.
                        _ = try await inner.insert(TxBindOwner(name: "kept"))
                    }
                    Issue.record("A duplicate name was inserted")
                } catch SpectroError.transactionFailed(let underlying) {
                    #expect((underlying as? SpectroError)?.serverError?.sqlState == "23505")
                }
                do {
                    try await nested.transaction { _ in throw Rejected() }
                    Issue.record("Expected the nested transaction to fail")
                } catch SpectroError.transactionFailed(let underlying) {
                    #expect(underlying is Rejected)
                }
                _ = try await outer.insert(TxBindOwner(name: "after"))
            }
            #expect(try await committed() == ["after", "kept"])
        }
    }

    @Test("A swallowed statement failure cannot turn PostgreSQL's rollback into a successful commit")
    func abortedCommit() async throws {
        try await withSpectro { spectro in
            await #expect(throws: SpectroError.self) {
                try await spectro.transaction { tx in
                    _ = try await tx.insert(TxBindOwner(name: "duplicate"))
                    do {
                        _ = try await tx.insert(TxBindOwner(name: "duplicate"))
                    } catch let error as SpectroError {
                        #expect(error.serverError?.sqlState == "23505")
                    }
                    return "OK"
                }
            }
            let rows = try await committed()
            #expect(rows.isEmpty)
        }
    }

    @Test("Concurrent child tasks in a transaction take turns on its connection", arguments: [false, true])
    func concurrentChildren(throughTx: Bool) async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            try await outer.transaction { tx in
                let shared: any Repo = throughTx ? tx : outer
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for i in 0..<20 {
                        group.addTask {
                            if i.isMultiple(of: 2) {
                                _ = try await shared.insert(TxBindOwner(name: "plain \(i)"))
                                return
                            }
                            // Odd ones nest a transaction; every fourth fails and rolls back alone.
                            _ = try? await shared.transaction { inner in
                                _ = try await inner.insert(TxBindOwner(name: "nested \(i)"))
                                try await Task.sleep(for: .milliseconds(5))
                                _ = try await outer.query(TxBindOwner.self).count()
                                if i % 4 == 1 { throw Rejected() }
                            }
                        }
                    }
                    try await group.waitForAll()
                }
            }
            let expected = (0..<20).compactMap { i -> String? in
                if i.isMultiple(of: 2) { return "plain \(i)" }
                return i % 4 == 1 ? nil : "nested \(i)"
            }
            #expect(try await committed() == expected.sorted())
        }
    }

    @Test("A task that outlives the transaction fails instead of reaching the pool")
    func outlivingTask() async throws {
        try await withSpectro(Self.configuration(connections: 1)) { spectro in
            let outer = spectro.repository()
            let stray = try await outer.transaction { _ in
                Task {
                    try await Task.sleep(for: .milliseconds(100))
                    _ = try await outer.insert(TxBindOwner(name: "stray"))
                }
            }
            await #expect { try await stray.value } throws: { isEnded($0) }
            let nested = try await outer.transaction { _ in
                Task {
                    try await Task.sleep(for: .milliseconds(100))
                    try await outer.transaction { _ = try await $0.insert(TxBindOwner(name: "stray")) }
                }
            }
            await #expect { try await nested.value } throws: { isEnded($0) }
            #expect(try await committed().isEmpty)
            // The pool's connection was not handed a stray statement.
            #expect(try await names(outer).isEmpty)
        }
    }

    @Test("Task.detached in a transaction uses the pool, outside the transaction")
    func detached() async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            try await outer.transaction { tx in
                _ = try await tx.insert(TxBindOwner(name: "uncommitted"))
                let seen = try await Task.detached { try await outer.query(TxBindOwner.self).count() }.value
                #expect(seen == 0)
            }
        }
    }

    @Test("Each pool keeps its own transaction")
    func twoPools() async throws {
        try await withSpectro { a in
            let b = try Spectro(configuration: Self.configuration())
            do {
                try await a.transaction { tx in
                    _ = try await tx.insert(TxBindOwner(name: "a"))
                    // Pool b is not captured by a's transaction.
                    #expect(try await b.repository().query(TxBindOwner.self).count() == 0)
                    try await b.transaction { bTx in
                        #expect(try await bTx.query(TxBindOwner.self).count() == 0)
                        // a's statements still join a's transaction inside b's.
                        #expect(try await a.repository().query(TxBindOwner.self).count() == 1)
                        try await a.transaction { _ = try await $0.insert(TxBindOwner(name: "a2")) }
                    }
                }
                #expect(try await b.repository().query(TxBindOwner.self).count() == 2)
            } catch {
                await b.shutdown()
                throw error
            }
            await b.shutdown()
        }
    }

    @Test("A sandbox's transaction joins the sandbox, and the outer repository joins both")
    func inSandbox() async throws {
        try await withSpectro { spectro in
            let outer = spectro.repository()
            try await spectro.sandbox { repo in
                try await outer.transaction { tx in
                    _ = try await tx.insert(TxBindOwner(name: "a"))
                    try await outer.transaction { _ = try await $0.insert(TxBindOwner(name: "b")) }
                    #expect(try await names(repo) == ["a", "b"])
                }
                #expect(try await names(outer) == ["a", "b"])
            }
            #expect(try await committed().isEmpty)
        }
    }

    @Test("A statement that joins a transaction is reported as in a transaction")
    func instrumentation() async throws {
        let events = Events()
        try await withSpectro(Self.configuration(onQuery: { events.append($0) })) { spectro in
            let outer = spectro.repository()
            try await outer.transaction { _ in try await outer.executeRawSQL("SELECT 42") }
            let event = try #require(events.values.first { $0.sql == "SELECT 42" })
            #expect(event.inTransaction)
            #expect(event.queueTime == nil)
        }
    }
}
}
