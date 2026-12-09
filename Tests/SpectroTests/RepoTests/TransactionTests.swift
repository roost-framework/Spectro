import Foundation
import Testing
@testable import Spectro

extension DatabaseIntegrationTests {
    @Suite("Transactions")
    struct TransactionTests {

        private func withCleanTable(_ body: (GenericDatabaseRepo) async throws -> Void) async throws {
            let repo = try await TestDatabase.sharedRepo()
            try await repo.executeRawSQL("""
                CREATE TABLE IF NOT EXISTS "test_users" (
                    "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                    "name" TEXT NOT NULL DEFAULT '',
                    "email" TEXT NOT NULL DEFAULT '',
                    "age" INT NOT NULL DEFAULT 0,
                    "is_active" BOOLEAN NOT NULL DEFAULT true,
                    "created_at" TIMESTAMPTZ NOT NULL DEFAULT NOW()
                )
            """)
            try await repo.executeRawSQL(#"TRUNCATE "test_users""#)
            try await body(repo)
        }

        @Test("Committed transaction persists data")
        func committedTransactionPersists() async throws {
            try await withCleanTable { repo in
                try await repo.transaction { tx in
                    let _ = try await tx.insert(TestUser(name: "Alice", email: "a@test.com", age: 30))
                    return ()
                }
                let all = try await repo.all(TestUser.self)
                #expect(all.count == 1)
                #expect(all.first?.name == "Alice")
            }
        }

        @Test("Failed transaction rolls back all changes")
        func failedTransactionRollsBack() async throws {
            try await withCleanTable { repo in
                do {
                    try await repo.transaction { tx in
                        let _ = try await tx.insert(TestUser(name: "Bob", email: "b@test.com", age: 25))
                        throw SpectroError.invalidSchema(reason: "deliberate failure")
                    }
                    Issue.record("Transaction should have thrown")
                } catch {
                    // Expected — transaction failed
                }
                let all = try await repo.all(TestUser.self)
                #expect(all.isEmpty, "Rolled-back insert should not persist")
            }
        }

        @Test("Transaction supports multiple operations atomically")
        func multipleOperationsAtomic() async throws {
            try await withCleanTable { repo in
                try await repo.transaction { tx in
                    let _ = try await tx.insert(TestUser(name: "Alice", email: "a@test.com", age: 30))
                    let _ = try await tx.insert(TestUser(name: "Bob", email: "b@test.com", age: 25))
                    let _ = try await tx.insert(TestUser(name: "Charlie", email: "c@test.com", age: 35))
                    return ()
                }
                let all = try await repo.all(TestUser.self)
                #expect(all.count == 3)
            }
        }

        @Test("Partial failure rolls back all operations in transaction")
        func partialFailureRollsBackAll() async throws {
            try await withCleanTable { repo in
                do {
                    try await repo.transaction { tx in
                        let _ = try await tx.insert(TestUser(name: "Alice", email: "a@test.com", age: 30))
                        let _ = try await tx.insert(TestUser(name: "Bob", email: "b@test.com", age: 25))
                        // Third insert fails
                        throw SpectroError.invalidSchema(reason: "deliberate failure after two inserts")
                    }
                    Issue.record("Transaction should have thrown")
                } catch {
                    // Expected
                }
                let all = try await repo.all(TestUser.self)
                #expect(all.isEmpty, "All inserts should be rolled back")
            }
        }

        @Test("Query builder works inside transaction")
        func queryBuilderInTransaction() async throws {
            try await withCleanTable { repo in
                // Seed data outside transaction
                let _ = try await repo.insert(TestUser(name: "Alice", email: "a@test.com", age: 30))
                let _ = try await repo.insert(TestUser(name: "Bob", email: "b@test.com", age: 25))
                let _ = try await repo.insert(TestUser(name: "Charlie", email: "c@test.com", age: 35))

                let result: [TestUser] = try await repo.transaction { tx in
                    try await tx.query(TestUser.self)
                        .where { $0.age > 26 }
                        .orderBy(\.name)
                        .all()
                }
                #expect(result.count == 2)
                #expect(result[0].name == "Alice")
                #expect(result[1].name == "Charlie")
            }
        }

        @Test("Transaction can read its own writes")
        func readOwnWrites() async throws {
            try await withCleanTable { repo in
                let found: TestUser? = try await repo.transaction { tx in
                    let _ = try await tx.insert(TestUser(name: "Alice", email: "a@test.com", age: 30))
                    return try await tx.query(TestUser.self)
                        .where { $0.name == "Alice" }
                        .first()
                }
                #expect(found != nil)
                #expect(found?.name == "Alice")
            }
        }

        @Test("A nested transaction is a savepoint: it commits with the outer one or rolls back alone")
        func nestedTransactionJoins() async throws {
            try await withCleanTable { repo in
                try await repo.transaction { tx in
                    try await tx.transaction { _ = try await $0.insert(TestUser(name: "Kept", email: "k@test.com", age: 1)) }
                    do {
                        try await tx.transaction { inner in
                            _ = try await inner.insert(TestUser(name: "Dropped", email: "d@test.com", age: 2))
                            throw SpectroError.invalidSchema(reason: "deliberate failure")
                        }
                        Issue.record("The nested transaction should have thrown")
                    } catch SpectroError.transactionFailed(let underlying) {
                        guard case SpectroError.invalidSchema = underlying else {
                            Issue.record("Unexpected error \(underlying)")
                            return
                        }
                    }
                }
                #expect(try await repo.all(TestUser.self).map(\.name) == ["Kept"])
            }
        }

        /// Cancel the task running a transaction once `work` has inserted a row, then check the
        /// insert was rolled back and that the single pooled connection still serves queries.
        private func expectCancellationRollsBack(
            _ work: @escaping @Sendable (any Repo) async throws -> Void
        ) async throws {
            try await withCleanTable { _ in
                let spectro = try Spectro(configuration: DatabaseConfiguration(
                    hostname: TestDatabase.hostname, port: TestDatabase.port, username: TestDatabase.username,
                    password: TestDatabase.password, database: TestDatabase.database,
                    maxConnectionsPerEventLoop: 1, numberOfThreads: 1
                ))
                let repo = spectro.repository()
                let (inserted, signal) = AsyncStream.makeStream(of: Void.self)
                let task = Task {
                    try await repo.transaction { tx in
                        _ = try await tx.insert(TestUser(name: "Cancelled", email: "c@test.com", age: 1))
                        signal.yield()
                        try await work(tx)
                    }
                }
                for await _ in inserted { break }
                task.cancel()
                await #expect(throws: (any Error).self) { try await task.value }
                let all = try await repo.all(TestUser.self)
                #expect(all.isEmpty, "A cancelled transaction must roll back")
                await spectro.shutdown()
            }
        }

        @Test("Cancelling the caller interrupts work and rolls back")
        func cancellationInterruptsWork() async throws {
            try await expectCancellationRollsBack { _ in
                try await Task.sleep(for: .seconds(3))
            }
        }

        @Test("Cancelling the caller during a statement rolls back instead of committing")
        func cancellationDuringStatement() async throws {
            try await expectCancellationRollsBack { tx in
                try await tx.executeRawSQL("SELECT pg_sleep(0.5)")
            }
        }

        @Test("Transaction return value is propagated")
        func returnValuePropagated() async throws {
            try await withCleanTable { repo in
                let user: TestUser = try await repo.transaction { tx in
                    try await tx.insert(TestUser(name: "Alice", email: "a@test.com", age: 30))
                }
                #expect(user.name == "Alice")
            }
        }
    }
}
