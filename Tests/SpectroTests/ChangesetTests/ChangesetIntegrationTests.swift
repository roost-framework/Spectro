import Foundation
import Testing
@testable import Spectro

extension DatabaseIntegrationTests {
    @Suite("Changeset Integration")
    struct ChangesetIntegrationTests {

        @Test("Changesets persist custom column names through pooled and transaction repos")
        func customColumnNames() async throws {
            let repo = try await TestDatabase.sharedRepo()
            try await repo.executeRawSQL("""
                CREATE TABLE IF NOT EXISTS "test_column_overrides" (
                    "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                    "display_name" TEXT NOT NULL, "email" TEXT NOT NULL
                )
                """)
            try await repo.executeRawSQL(#"TRUNCATE "test_column_overrides""#)
            let input = Changeset<TestColumnOverride>.cast(nil,
                params: ["name": "Alice", "email": "alice@test.com"], permitted: ["name", "email"])
            let inserted = try await repo.insert(input)
            #expect(inserted.name == "Alice")
            let updated = try await repo.update(Changeset.cast(inserted, params: ["name": "Bob"], permitted: ["name"]))
            #expect(updated.name == "Bob")
            let transactionUser = try await repo.transaction { tx in
                let inserted = try await tx.insert(input)
                return try await tx.update(Changeset.cast(inserted, params: ["name": "Carol"], permitted: ["name"]))
            }
            #expect(transactionUser.name == "Carol")
            let fetched = try await repo.get(TestColumnOverride.self, id: transactionUser.id)
            #expect(fetched?.name == "Carol")
        }

        @Test("validateUniqueness checks a renamed field's own column")
        func validateUniquenessCustomColumn() async throws {
            let repo = try await TestDatabase.sharedRepo()
            try await repo.executeRawSQL("""
                CREATE TABLE IF NOT EXISTS "test_column_overrides" (
                    "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                    "display_name" TEXT NOT NULL, "email" TEXT NOT NULL
                )
                """)
            try await repo.executeRawSQL(#"TRUNCATE "test_column_overrides""#)
            _ = try await repo.insert(Changeset<TestColumnOverride>.cast(nil,
                params: ["name": "Alice", "email": "a@test.com"], permitted: ["name", "email"]))
            let taken = try await Changeset<TestColumnOverride>.cast(nil, params: ["name": "Alice"], permitted: ["name"])
                .validateUniqueness("name", repo: repo)
            #expect(taken.errors["name"] == ["has already been taken"])
        }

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

        @Test("Insert valid changeset persists record with correct values")
        func insertValidChangeset() async throws {
            try await withCleanTable { repo in
                let cs = Changeset<TestUser>.cast(nil, params: ["name": "Alice", "email": "alice@test.com", "age": 30], permitted: ["name", "email", "age"])
                    .validateRequired(["name", "email"])

                let user = try await repo.insert(cs)

                #expect(user.name == "Alice")
                #expect(user.email == "alice@test.com")
                #expect(user.age == 30)

                let fetched = try await repo.get(TestUser.self, id: user.id)
                #expect(fetched?.name == "Alice")
                #expect(fetched?.email == "alice@test.com")
            }
        }

        @Test("Insert invalid changeset throws before touching database")
        func insertInvalidChangesetThrows() async throws {
            try await withCleanTable { repo in
                let cs = Changeset<TestUser>.cast(nil, params: ["name": "", "email": "alice@test.com"], permitted: ["name", "email"])
                    .validateRequired(["name", "email"])
                    .addError("email", message: "is reserved")
                    .addError("email", message: "requires approval")

                do {
                    let _ = try await repo.insert(cs)
                    Issue.record("Expected an invalid changeset write to throw")
                } catch let error as SpectroError {
                    #expect(error.fieldErrors?.errors == ["name": ["can't be blank"], "email": ["is reserved", "requires approval"]])
                    guard case .changesetFailed(_, let underlying) = error,
                          case .validationError = underlying as? SpectroError else {
                        Issue.record("Expected the underlying validation error")
                        return
                    }
                }

                let all = try await repo.all(TestUser.self)
                #expect(all.isEmpty)
            }
        }

        @Test("Insert changeset with nothing to write, no changes, defaults or timestamps, throws invalidSchema")
        func insertEmptyChangesetThrows() async throws {
            try await withCleanTable { repo in
                let cs = Changeset<IntPKItem>.cast(nil, params: [:], permitted: ["name"])

                do {
                    let _ = try await repo.insert(cs)
                    Issue.record("Expected SpectroError to be thrown")
                } catch SpectroError.invalidSchema {
                    // Expected
                }
            }
        }

        @Test("Update valid changeset only persists changed fields")
        func updateValidChangeset() async throws {
            try await withCleanTable { repo in
                let original = try await repo.insert(TestUser(name: "Bob", email: "bob@test.com", age: 25))

                let cs = Changeset.cast(original, params: ["name": "Robert"], permitted: ["name"])
                    .validateRequired(["name"])
                    .validateLength("name", min: 2)

                let updated = try await repo.update(cs)

                #expect(updated.name == "Robert")
                #expect(updated.email == "bob@test.com")
                #expect(updated.age == 25)

                let fetched = try await repo.get(TestUser.self, id: original.id)
                #expect(fetched?.name == "Robert")
                #expect(fetched?.email == "bob@test.com")
            }
        }

        @Test("Update invalid changeset throws before touching database")
        func updateInvalidChangesetThrows() async throws {
            try await withCleanTable { repo in
                let original = try await repo.insert(TestUser(name: "Carol", email: "carol@test.com", age: 40))

                let cs = Changeset.cast(original, params: ["name": ""], permitted: ["name"])
                    .validateRequired(["name"])

                do {
                    let _ = try await repo.update(cs)
                    Issue.record("Expected an invalid changeset write to throw")
                } catch let error as SpectroError {
                    #expect(error.fieldErrors?.errors == cs.errors)
                }

                let fetched = try await repo.get(TestUser.self, id: original.id)
                #expect(fetched?.name == "Carol")
            }
        }

        @Test("Update changeset with no data throws invalidSchema")
        func updateChangesetWithNoDataThrows() async throws {
            try await withCleanTable { repo in
                let cs = Changeset<TestUser>.cast(nil, params: ["name": "Dan"], permitted: ["name"])

                do {
                    let _ = try await repo.update(cs)
                    Issue.record("Expected SpectroError to be thrown")
                } catch is SpectroError {
                    // Expected — update requires data != nil
                }
            }
        }

        @Test("Changeset insert inside transaction commits on success")
        func changesetInsideTransactionCommits() async throws {
            try await withCleanTable { repo in
                try await repo.transaction { tx in
                    let cs = Changeset<TestUser>.cast(nil, params: ["name": "Eve", "email": "eve@test.com", "age": 28], permitted: ["name", "email", "age"])
                        .validateRequired(["name", "email"])
                    let _ = try await tx.insert(cs)
                    return ()
                }

                let all = try await repo.all(TestUser.self)
                #expect(all.count == 1)
                #expect(all.first?.name == "Eve")
            }
        }

        @Test("Changeset insert inside transaction rolls back on error")
        func changesetInsideTransactionRollsBack() async throws {
            try await withCleanTable { repo in
                do {
                    try await repo.transaction { tx in
                        let cs = Changeset<TestUser>.cast(nil, params: ["name": "Frank", "email": "frank@test.com", "age": 35], permitted: ["name", "email", "age"])
                            .validateRequired(["name", "email"])
                        let _ = try await tx.insert(cs)
                        throw SpectroError.databaseError(reason: "Simulated failure")
                    }
                } catch is SpectroError {
                    // Expected rollback
                }

                let all = try await repo.all(TestUser.self)
                #expect(all.isEmpty)
            }
        }

        // MARK: - validateUniqueness

    @Test("validateUniqueness blocks duplicate email on insert")
    func validateUniquenessInsert() async throws {
        try await withCleanTable { repo in
            let _ = try await repo.insert(TestUser(name: "Alice", email: "alice@test.com", age: 30))

            let cs = try await Changeset<TestUser>
                .cast(nil, params: ["name": "Alice2", "email": "alice@test.com", "age": 25], permitted: ["name", "email", "age"])
                .validateUniqueness("email", repo: repo)

            #expect(!cs.isValid)
            #expect(cs.errors["email"]?.contains("has already been taken") == true)
        }
    }

    @Test("validateUniqueness passes for unique email on insert")
    func validateUniquenessInsertPasses() async throws {
        try await withCleanTable { repo in
            let _ = try await repo.insert(TestUser(name: "Alice", email: "alice@test.com", age: 30))

            let cs = try await Changeset<TestUser>
                .cast(nil, params: ["name": "Bob", "email": "bob@test.com", "age": 25], permitted: ["name", "email", "age"])
                .validateUniqueness("email", repo: repo)

            #expect(cs.isValid)
        }
    }

    @Test("validateUniqueness excludes current record on update")
    func validateUniquenessUpdateSelf() async throws {
        try await withCleanTable { repo in
            let user = try await repo.insert(TestUser(name: "Carol", email: "carol@test.com", age: 40))

            let cs = try await Changeset
                .cast(user, params: ["email": "carol@test.com"], permitted: ["email"])
                .validateUniqueness("email", repo: repo)

            #expect(cs.isValid)
        }
    }

    @Test("validateUniqueness blocks update to another record's email")
    func validateUniquenessUpdateBlocked() async throws {
        try await withCleanTable { repo in
            let _ = try await repo.insert(TestUser(name: "Dan", email: "dan@test.com", age: 35))
            let eve = try await repo.insert(TestUser(name: "Eve", email: "eve@test.com", age: 28))

            let cs = try await Changeset
                .cast(eve, params: ["email": "dan@test.com"], permitted: ["email"])
                .validateUniqueness("email", repo: repo)

            #expect(!cs.isValid)
            #expect(cs.errors["email"]?.contains("has already been taken") == true)
        }
    }
    }
}
