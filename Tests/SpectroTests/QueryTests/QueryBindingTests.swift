import Testing
import Foundation
import PostgresKit
@testable import Spectro

@Schema("renamed_items")
private struct RenamedItem {
    @ID var id: UUID
    @Column("display_name") var name: String = ""
    @Column("LegacyCode") var code: String = ""
    @ForeignKey("org_ref") var orgId: UUID
    @Column var viewCount: Int = 0
}

@Suite("Query binding order")
struct QueryBindingTests {
    private actor Recorder: QueryExecutor {
        var bindings: [[String]] = []
        var statements: [String] = []

        func executeQuery<T: Sendable>(
            sql: String, parameters: [PostgresData],
            resultMapper: @Sendable @escaping (PostgresRow) throws -> T
        ) async throws -> [T] {
            bindings.append(parameters.map { $0.string ?? "?" })
            statements.append(sql)
            return []
        }
    }

    private struct SoftPost: Schema {
        @ID var id: UUID
        @Column var views: Int = 0
        static let tableName = "soft_posts"
        static var softDeleteColumn: String? { "deleted_at" }
        init() {}
    }

    private struct KeylessPost: Schema {
        static let tableName = "keyless_posts"
        @Column var title: String = ""
        init() {}
    }

    @Test("Unsupported typed join shapes fail before executing SQL")
    func unsupportedJoinShapes() async throws {
        let recorder = Recorder()
        let base = Query(schema: TestUser.self, executor: recorder)
        #expect(throws: SpectroError.self) {
            try base.join(TestUser.self, on: { _ in QueryCondition(sql: "TRUE") })
                .executeJoin(with: TestUser.self)
        }
        #expect(throws: SpectroError.self) {
            try base.join(TestPost.self, on: { _ in QueryCondition(sql: "TRUE") })
                .join(TestPost.self, on: { _ in QueryCondition(sql: "TRUE") })
                .executeJoin(with: TestPost.self)
        }
        #expect(throws: SpectroError.self) {
            try base.leftJoin(KeylessPost.self, on: { _ in QueryCondition(sql: "TRUE") })
                .executeJoin(with: KeylessPost.self)
        }
        #expect(await recorder.statements.isEmpty)
    }

    @Test("Typed joins qualify the implicit soft-delete filter")
    func softDeleteJoin() async throws {
        let recorder = Recorder()
        let query = Query(schema: SoftUser.self, executor: recorder)
            .join(SoftPost.self, on: { _ in QueryCondition(sql: "TRUE") })
        _ = try await query.executeJoin(with: SoftPost.self).all()
        #expect(await recorder.statements.first?.contains("WHERE \"\(SoftUser.tableName)\".\"deleted_at\" IS NULL") == true)
    }

    @Test("Joined tables exclude their soft-deleted rows unless withDeleted")
    func softDeleteJoinedTable() async throws {
        let recorder = Recorder()
        let base = Query(schema: TestUser.self, executor: recorder)
        let on: (JoinBuilder<TestUser, SoftPost>) -> QueryCondition = { _ in QueryCondition(sql: "TRUE") }
        _ = try await base.join(SoftPost.self, on: on).count()
        _ = try await base.leftJoin(SoftPost.self, on: on).count()
        _ = try await base.rightJoin(SoftPost.self, on: on).count()
        _ = try await base.join(SoftPost.self, on: on).withDeleted().count()
        let statements = await recorder.statements
        let source = #"(SELECT * FROM "soft_posts" WHERE "deleted_at" IS NULL) AS "soft_posts" ON"#
        #expect(statements.count == 4)
        #expect(statements.prefix(3).allSatisfy { $0.contains(source) })
        #expect(statements.last?.contains(#"INNER JOIN "soft_posts" ON"#) == true)
    }

    @Test("Builders use the database names given to @Column and @ForeignKey")
    func columnNameOverrides() async throws {
        let recorder = Recorder()
        let base = Query(schema: RenamedItem.self, executor: recorder)
        _ = try await base.where { $0.name == "a" && $0.code.isNotNull() }.orderBy { $0.orgId }.all()
        _ = try await base.select { $0.name }.all()
        _ = try await base.groupBy { $0.code }.groupedSum { $0.viewCount }
        _ = try await base.join(TestUser.self, on: { $0.left.orgId == $0.right.id })
            .executeJoin(with: TestUser.self).where { $0.main.name == "a" }.all()
        let statements = await recorder.statements
        let sql = statements.joined(separator: "\n")
        for fragment in [
            #"("renamed_items"."display_name" = $1) AND ("renamed_items"."LegacyCode" IS NOT NULL)"#, #"ORDER BY "renamed_items"."org_ref""#,
            #"SELECT "renamed_items"."display_name" FROM"#, #"SUM("renamed_items"."view_count")"#, #"GROUP BY "renamed_items"."LegacyCode""#,
            #"ON "renamed_items"."org_ref" = "test_users"."id""#, #"("renamed_items"."display_name" = $1)"#,
        ] {
            #expect(sql.contains(fragment), "missing \(fragment)")
        }
        // The joined test_users table has its own "name" column, so check its statement qualified only.
        let unjoined = statements.dropLast().joined(separator: "\n")
        for property in ["name", "code", "legacy_code", "org_id"] {
            #expect(!unjoined.contains("\"\(property)\""), "property name \(property) used as a column")
            #expect(!sql.contains("\"renamed_items\".\"\(property)\""), "property name \(property) used as a column")
        }
    }

    @Test("A where clause chained after an OR still constrains every row")
    func chainedWhereAfterOr() async throws {
        let recorder = Recorder()
        let query = Query(schema: TestUser.self, executor: recorder)
            .where { $0.name == "Alice" || $0.name == "Bob" }
            .where { $0.isActive == true }
        let expected = #"WHERE (("test_users"."name" = $1) OR ("test_users"."name" = $2)) AND ("test_users"."is_active" = $3)"#
        #expect(query.buildSQL().contains(expected))
        _ = try await query.count()
        #expect(await recorder.statements.first?.contains(expected) == true)
    }

    @Test("The soft-delete filter applies to both sides of an OR")
    func softDeleteAroundOr() {
        let query = Query(schema: SoftUser.self, executor: Recorder())
            .where { $0.name == "Alice" || $0.name == "Bob" }
        #expect(query.buildSQL().contains(#"WHERE "deleted_at" IS NULL AND (("soft_users"."name" = $1) OR ("soft_users"."name" = $2))"#))
    }

    @Test("A having clause chained after an OR still constrains every group")
    func chainedHavingAfterOr() async throws {
        let recorder = Recorder()
        _ = try await Query(schema: TestUser.self, executor: recorder)
            .groupBy { $0.name }
            .having { $0.name == "Alice" || $0.name == "Bob" }
            .having { $0.name != "Excluded" }
            .groupedCount()
        #expect(await recorder.statements.first?.contains(
            #"HAVING (("test_users"."name" = $1) OR ("test_users"."name" = $2)) AND ("test_users"."name" != $3)"#
        ) == true)
    }

    @Test("Comparing an optional field with nil tests IS NULL without a binding")
    func nilComparison() throws {
        let base = Query(schema: TestUserWithBio.self, executor: Recorder())
        let isNil = try base.where { $0.bio == nil }.statement()
        #expect(isNil.sql.contains(#"("test_users_bio"."bio" IS NULL)"#))
        #expect(isNil.parameters.isEmpty)
        let notNil = try base.where { $0.bio != nil }.statement()
        #expect(notNil.sql.contains(#"("test_users_bio"."bio" IS NOT NULL)"#))
        #expect(notNil.parameters.isEmpty)
        let value = try base.where { $0.bio == "x" }.statement()
        #expect(value.sql.contains(#"("test_users_bio"."bio" = $1)"#))
        #expect(value.parameters.map(\.string) == ["x"])

        let joined = try Query(schema: TestUser.self, executor: Recorder())
            .join(TestUserWithBio.self, on: { $0.left.id == $0.right.id && $0.right.bio == nil })
            .statement()
        #expect(joined.sql.contains(#""test_users_bio"."bio" IS NULL"#))
        #expect(joined.parameters.isEmpty)
    }

    @Test("all() keeps groupBy and having, binding having after where")
    func groupedAll() throws {
        let statement = try Query(schema: TestUser.self, executor: Recorder())
            .where { $0.name != "a" }
            .groupBy { $0.id }
            .having { $0.name != "b" }
            .statement()
        #expect(statement.sql.contains(#"WHERE ("test_users"."name" != $1) GROUP BY "test_users"."id" HAVING ("test_users"."name" != $2)"#))
        #expect(statement.parameters.map(\.string) == ["a", "b"])
    }

    @Test("count() of a grouped query counts its groups; scalar aggregates refuse it")
    func groupedCountAndAggregates() async throws {
        let recorder = Recorder()
        let grouped = Query(schema: TestUser.self, executor: recorder)
            .where { $0.name != "a" }
            .groupBy { $0.isActive }
            .having { $0.name != "b" }
            .limit(5)
        _ = try await grouped.count()
        #expect(await recorder.statements.first == #"SELECT COUNT(*) AS count FROM (SELECT 1 FROM "test_users" WHERE ("test_users"."name" != $1) GROUP BY "test_users"."is_active" HAVING ("test_users"."name" != $2)) AS "spectro_rows""#)
        #expect(await recorder.bindings.first == ["a", "b"])
        await #expect(throws: SpectroError.self) { try await grouped.sum { $0.age } }
        await #expect(throws: SpectroError.self) { try await grouped.avg { $0.age } }
        await #expect(throws: SpectroError.self) { try await grouped.min { $0.age } }
        await #expect(throws: SpectroError.self) { try await grouped.max { $0.age } }
        #expect(await recorder.statements.count == 1)
    }

    @Test("Preloading through an executor that cannot load relations throws")
    func preloadUnsupportedExecutor() async throws {
        let recorder = Recorder()
        await #expect(throws: SpectroError.self) {
            try await Query(schema: RelUser.self, executor: recorder).preload(\.$posts).all()
        }
        #expect(await recorder.statements.isEmpty)
    }

    @Test("Aggregates and selected fields exclude soft-deleted rows unless withDeleted")
    func softDeleteAggregatesAndSelect() async throws {
        let recorder = Recorder()
        let base = Query(schema: SoftPost.self, executor: recorder)
        for query in [base, base.withDeleted()] {
            _ = try await query.sum { $0.views }
            _ = try await query.groupBy { $0.views }.groupedCount()
            _ = try await query.select { $0.views }.all()
        }
        let statements = await recorder.statements
        #expect(statements.count == 6)
        #expect(statements.prefix(3).allSatisfy { $0.contains(#"WHERE "deleted_at" IS NULL"#) })
        #expect(statements.suffix(3).allSatisfy { !$0.contains("deleted_at") })
    }

    @Test("Join parameters precede filters regardless of builder call order")
    func bindingsFollowSQL() async throws {
        let recorder = Recorder()
        let base = Query(schema: TestUser.self, executor: recorder).where { $0.name == "Alice" }
        let query = base.join(TestPost.self, on: { $0.right.title == "Article" })
        #expect(query.buildSQL().contains("\"test_posts\".\"title\" = $1"))
        #expect(query.buildSQL().contains("\"name\" = $2"))
        _ = try await query.all()
        _ = try await query.count()
        _ = try await query.sum { $0.age }
        _ = try await query.select { $0.name }.all()
        _ = try await query.groupBy { $0.name }.having { $0.name != "Excluded" }.groupedCount()
        _ = try await query.executeJoin(with: TestPost.self).where { $0.joined.title == "Second" }.all()
        #expect(await recorder.bindings == [
            ["Article", "Alice"], ["Article", "Alice"], ["Article", "Alice"],
            ["Article", "Alice"], ["Article", "Alice", "Excluded"], ["Article", "Alice", "Second"]
        ])
        #expect(await recorder.statements.allSatisfy { !$0.contains("?") })
        #expect(base.parameters.map(\.string) == ["Alice"])
    }
}

extension DatabaseIntegrationTests {
@Suite("Nil comparisons")
struct NilComparisonTests {
    @Test("== nil and != nil match NULL and non-NULL rows")
    func nilRoundTrip() async throws {
        let repo = try await TestDatabase.sharedRepo()
        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "test_users_bio" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(), "name" TEXT NOT NULL, "email" TEXT NOT NULL, "bio" TEXT
            )
        """)
        try await repo.executeRawSQL(#"TRUNCATE "test_users_bio""#)
        _ = try await repo.insert(TestUserWithBio(name: "NoBio", email: "a@test.com"))
        _ = try await repo.insert(TestUserWithBio(name: "Bio", email: "b@test.com", bio: "hello"))

        let none = try await repo.query(TestUserWithBio.self).where { $0.bio == nil }.all()
        #expect(none.map(\.name) == ["NoBio"])
        let some = try await repo.query(TestUserWithBio.self).where { $0.bio != nil }.all()
        #expect(some.map(\.name) == ["Bio"])
        let match = try await repo.query(TestUserWithBio.self).where { $0.bio == "hello" }.all()
        #expect(match.map(\.name) == ["Bio"])
    }
}
}
