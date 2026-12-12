import Foundation
import Testing
import SpectroCommon
@testable import Spectro

@Schema("aggregate_ledger")
private struct LedgerEntry {
    @ID var id: UUID
    @Column var quantity: Int = 0
    @Column var big: Int = 0
    @Column var amount: Decimal = 0
    @Column var ratio: Double = 0
    @Column var weight: Float = 0
    @Column var bonus: Int?
    @Column var fee: Decimal?
    @Column var label: String = ""
    @Column var bookedAt: Date = Date()
    @Column var day: Date?
}

private func entry(_ configure: (inout LedgerEntry) -> Void) -> LedgerEntry {
    var entry = LedgerEntry()
    configure(&entry)
    return entry
}

extension DatabaseIntegrationTests {
@Suite("Aggregate Queries")
struct AggregateQueryTests {

    private func withSeededTable(_ body: (GenericDatabaseRepo) async throws -> Void) async throws {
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
        try await repo.executeRawSQL("TRUNCATE \"test_users\"")
        let _ = try await repo.insert(TestUser(name: "Alice", email: "alice@test.com", age: 30, isActive: true))
        let _ = try await repo.insert(TestUser(name: "Bob", email: "bob@test.com", age: 25, isActive: true))
        let _ = try await repo.insert(TestUser(name: "Charlie", email: "charlie@test.com", age: 35, isActive: false))
        try await body(repo)
    }

    private func withEmptyTable(_ body: (GenericDatabaseRepo) async throws -> Void) async throws {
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
        try await repo.executeRawSQL("TRUNCATE \"test_users\"")
        try await body(repo)
    }

    private func withLedger(_ entries: [LedgerEntry], _ body: (GenericDatabaseRepo) async throws -> Void) async throws {
        let repo = try await TestDatabase.sharedRepo()
        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "aggregate_ledger" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                "quantity" INTEGER NOT NULL,
                "big" BIGINT NOT NULL,
                "amount" NUMERIC NOT NULL,
                "ratio" DOUBLE PRECISION NOT NULL,
                "weight" REAL NOT NULL,
                "bonus" INTEGER,
                "fee" NUMERIC(12, 2),
                "label" TEXT NOT NULL,
                "booked_at" TIMESTAMPTZ NOT NULL,
                "day" DATE
            )
        """)
        try await repo.executeRawSQL("TRUNCATE \"aggregate_ledger\"")
        for entry in entries { _ = try await repo.insert(entry) }
        try await body(repo)
    }

    // MARK: - Precision

    @Test("sum of a bigint column keeps every digit")
    func testSumOfBigintIsExact() async throws {
        try await withLedger([entry { $0.big = 1 << 53 }, entry { $0.big = 1 }]) { repo in
            let total = try await repo.query(LedgerEntry.self).sum { $0.big }
            let groups = try await repo.query(LedgerEntry.self).groupBy { $0.label }.groupedSum(as: Int.self) { $0.big }
            #expect(groups.map(\.value) == [(1 << 53) + 1])
            #expect(total == (1 << 53) + 1)
        }
    }

    @Test("sum of a numeric column keeps every decimal digit")
    func testSumOfDecimalIsExact() async throws {
        let entries = [entry { $0.amount = Decimal(string: "12345678901234567.89")! }, entry { $0.amount = Decimal(string: "0.01")! }]
        try await withLedger(entries) { repo in
            let total = try await repo.query(LedgerEntry.self).sum { $0.amount }
            let groups = try await repo.query(LedgerEntry.self).groupBy { $0.label }.groupedSum(as: Decimal.self) { $0.amount }
            #expect(groups.map(\.value) == [Decimal(string: "12345678901234567.90")])
            #expect(total == Decimal(string: "12345678901234567.90"))
        }
    }

    @Test("sum that does not fit the column's integer type throws instead of wrapping")
    func testSumOverflowThrows() async throws {
        try await withLedger([entry { $0.big = .max }, entry { $0.big = 1 }]) { repo in
            await #expect(throws: (any Error).self) {
                try await repo.query(LedgerEntry.self).sum { $0.big }
            }
        }
    }

    // MARK: - Result types

    private static let ledger: [LedgerEntry] = [
        entry {
            $0.quantity = 1; $0.amount = Decimal(string: "0.10")!; $0.ratio = 0.5; $0.weight = 1.5
            $0.bonus = 4; $0.fee = Decimal(string: "1.25")!; $0.label = "pear"
            $0.bookedAt = Date(timeIntervalSince1970: 1_000); $0.day = Date(timeIntervalSince1970: 86_400 * 3)
        },
        entry {
            $0.quantity = 2; $0.amount = Decimal(string: "0.20")!; $0.ratio = 1.5; $0.weight = 2.5
            $0.label = "apple"; $0.bookedAt = Date(timeIntervalSince1970: 3_000)
        },
        entry {
            $0.quantity = 4; $0.amount = Decimal(string: "0.40")!; $0.ratio = 2.5; $0.weight = 3.5
            $0.bonus = 6; $0.fee = Decimal(string: "2.50")!; $0.label = "quince"
            $0.bookedAt = Date(timeIntervalSince1970: 2_000); $0.day = Date(timeIntervalSince1970: 86_400)
        },
    ]

    @Test("integer column: sum, min and max are Int, avg is Double")
    func testIntegerColumn() async throws {
        try await withLedger(Self.ledger) { repo in
            let query = repo.query(LedgerEntry.self)
            let sum: Int? = try await query.sum { $0.quantity }
            let avg: Double? = try await query.avg { $0.quantity }
            let min: Int? = try await query.min { $0.quantity }
            let max: Int? = try await query.max { $0.quantity }
            #expect(sum == 7)
            #expect(avg.map { abs($0 - 7.0 / 3) < 1e-12 } == true)
            #expect(min == 1)
            #expect(max == 4)
        }
    }

    @Test("Decimal column: every aggregate is Decimal")
    func testDecimalColumn() async throws {
        try await withLedger(Self.ledger) { repo in
            let query = repo.query(LedgerEntry.self)
            let sum: Decimal? = try await query.sum { $0.amount }
            let avg: Decimal? = try await query.avg { $0.amount }
            let min: Decimal? = try await query.min { $0.amount }
            let max: Decimal? = try await query.max { $0.amount }
            #expect(sum == Decimal(string: "0.70"))
            #expect(avg.map { ($0 * 3 - Decimal(string: "0.70")!).magnitude < Decimal(string: "1e-15")! } == true)
            #expect(min == Decimal(string: "0.10"))
            #expect(max == Decimal(string: "0.40"))
        }
    }

    @Test("floating-point columns: aggregates keep the column's type, avg is Double")
    func testFloatingPointColumns() async throws {
        try await withLedger(Self.ledger) { repo in
            let query = repo.query(LedgerEntry.self)
            let sum: Double? = try await query.sum { $0.ratio }
            let avg: Double? = try await query.avg { $0.ratio }
            let min: Double? = try await query.min { $0.ratio }
            let max: Double? = try await query.max { $0.ratio }
            #expect(sum == 4.5)
            #expect(avg == 1.5)
            #expect(min == 0.5)
            #expect(max == 2.5)

            let floatSum: Float? = try await query.sum { $0.weight }
            let floatAvg: Double? = try await query.avg { $0.weight }
            let floatMax: Float? = try await query.max { $0.weight }
            #expect(floatSum == 7.5)
            #expect(floatAvg == 2.5)
            #expect(floatMax == 3.5)
        }
    }

    @Test("optional columns aggregate their non-NULL values")
    func testOptionalColumns() async throws {
        try await withLedger(Self.ledger) { repo in
            let query = repo.query(LedgerEntry.self)
            let sum: Int? = try await query.sum { $0.bonus }
            let avg: Double? = try await query.avg { $0.bonus }
            let min: Int? = try await query.min { $0.bonus }
            let max: Int? = try await query.max { $0.bonus }
            #expect(sum == 10)
            #expect(avg == 5)
            #expect(min == 4)
            #expect(max == 6)

            let feeSum: Decimal? = try await query.sum { $0.fee }
            let feeAvg: Decimal? = try await query.avg { $0.fee }
            #expect(feeSum == Decimal(string: "3.75"))
            #expect(feeAvg == Decimal(string: "1.875"))
        }
    }

    @Test("min and max of date and string columns")
    func testDateAndStringColumns() async throws {
        try await withLedger(Self.ledger) { repo in
            let query = repo.query(LedgerEntry.self)
            let first: Date? = try await query.min { $0.bookedAt }
            let last: Date? = try await query.max { $0.bookedAt }
            #expect(first == Date(timeIntervalSince1970: 1_000))
            #expect(last == Date(timeIntervalSince1970: 3_000))

            let firstDay: Date? = try await query.min { $0.day }
            let lastDay: Date? = try await query.max { $0.day }
            #expect(firstDay == Date(timeIntervalSince1970: 86_400))
            #expect(lastDay == Date(timeIntervalSince1970: 86_400 * 3))

            let lowest: String? = try await query.min { $0.label }
            let highest: String? = try await query.max { $0.label }
            #expect(lowest == "apple")
            #expect(highest == "quince")
        }
    }

    @Test("every aggregate of an empty set is nil")
    func testEmptyLedger() async throws {
        try await withLedger([]) { repo in
            let query = repo.query(LedgerEntry.self)
            let sums: [Any?] = [
                try await query.sum { $0.quantity }, try await query.sum { $0.amount },
                try await query.sum { $0.ratio }, try await query.sum { $0.bonus },
            ]
            let averages: [Any?] = [
                try await query.avg { $0.quantity }, try await query.avg { $0.amount },
                try await query.avg { $0.weight }, try await query.avg { $0.fee },
            ]
            let extremes: [Any?] = [
                try await query.min { $0.bookedAt }, try await query.max { $0.label }, try await query.max { $0.day },
            ]
            #expect((sums + averages + extremes).allSatisfy { $0 == nil })
        }
    }

    // MARK: - Sum

    @Test("sum returns total of numeric field")
    func testSumReturnsTotal() async throws {
        try await withSeededTable { repo in
            let total = try await repo.query(TestUser.self).sum { $0.age }
            #expect(total != nil)
            #expect(total == 90) // 30 + 25 + 35
        }
    }

    // MARK: - Avg

    @Test("avg returns average of numeric field")
    func testAvgReturnsAverage() async throws {
        try await withSeededTable { repo in
            let average = try await repo.query(TestUser.self).avg { $0.age }
            #expect(average != nil)
            #expect(average == 30.0) // (30 + 25 + 35) / 3
        }
    }

    // MARK: - Min

    @Test("min returns minimum value of numeric field")
    func testMinReturnsMinimum() async throws {
        try await withSeededTable { repo in
            let minimum = try await repo.query(TestUser.self).min { $0.age }
            #expect(minimum != nil)
            #expect(minimum == 25) // Bob's age
        }
    }

    // MARK: - Max

    @Test("max returns maximum value of numeric field")
    func testMaxReturnsMaximum() async throws {
        try await withSeededTable { repo in
            let maximum = try await repo.query(TestUser.self).max { $0.age }
            #expect(maximum != nil)
            #expect(maximum == 35) // Charlie's age
        }
    }

    // MARK: - Empty table

    @Test("aggregates return nil on empty table")
    func testAggregateOnEmptyTableReturnsNil() async throws {
        try await withEmptyTable { repo in
            let sumResult = try await repo.query(TestUser.self).sum { $0.age }
            let avgResult = try await repo.query(TestUser.self).avg { $0.age }
            let minResult = try await repo.query(TestUser.self).min { $0.age }
            let maxResult = try await repo.query(TestUser.self).max { $0.age }
            #expect(sumResult == nil)
            #expect(avgResult == nil)
            #expect(minResult == nil)
            #expect(maxResult == nil)
        }
    }

    // MARK: - With WHERE clause

    @Test("aggregate with where clause only considers filtered rows")
    func testAggregateWithWhereClause() async throws {
        try await withSeededTable { repo in
            // Only active users: Alice (30) and Bob (25)
            let total = try await repo.query(TestUser.self)
                .where { $0.isActive == true }
                .sum { $0.age }
            #expect(total == 55) // 30 + 25

            let average = try await repo.query(TestUser.self)
                .where { $0.isActive == true }
                .avg { $0.age }
            #expect(average == 27.5) // (30 + 25) / 2

            let minimum = try await repo.query(TestUser.self)
                .where { $0.isActive == true }
                .min { $0.age }
            #expect(minimum == 25) // Bob

            let maximum = try await repo.query(TestUser.self)
                .where { $0.isActive == true }
                .max { $0.age }
            #expect(maximum == 30) // Alice
        }
    }

    // MARK: - Grouped Aggregates

    @Test("groupedSum returns sum per group")
    func testGroupedSum() async throws {
        try await withSeededTable { repo in
            let results = try await repo.query(TestUser.self)
                .groupBy { $0.isActive }
                .groupedSum { $0.age }

            #expect(results.count == 2)

            let active = results.first { $0.group["is_active"] == "true" }
            let inactive = results.first { $0.group["is_active"] == "false" }

            #expect(active?.value == 55.0)   // Alice(30) + Bob(25)
            #expect(inactive?.value == 35.0)  // Charlie(35)
        }
    }

    @Test("all() and count() of a grouped query keep its groups")
    func testGroupedAllAndCount() async throws {
        try await withSeededTable { repo in
            let users = try await repo.query(TestUser.self)
                .groupBy { $0.id }
                .having { $0.age > 26 }
                .all()
            #expect(Set(users.map(\.name)) == ["Alice", "Charlie"])
            let groups = try await repo.query(TestUser.self).groupBy { $0.isActive }.count()
            #expect(groups == 2)
        }
    }

    @Test("groupedCount returns count per group")
    func testGroupedCount() async throws {
        try await withSeededTable { repo in
            let results = try await repo.query(TestUser.self)
                .groupBy { $0.isActive }
                .groupedCount()

            #expect(results.count == 2)

            let active = results.first { $0.group["is_active"] == "true" }
            let inactive = results.first { $0.group["is_active"] == "false" }

            #expect(active?.value == 2.0)
            #expect(inactive?.value == 1.0)
        }
    }

    @Test("groupedAvg with where filter")
    func testGroupedAvgWithFilter() async throws {
        try await withSeededTable { repo in
            // Only active users, grouped by is_active — should be one group
            let results = try await repo.query(TestUser.self)
                .where { $0.isActive == true }
                .groupBy { $0.isActive }
                .groupedAvg { $0.age }

            #expect(results.count == 1)
            #expect(results.first?.value == 27.5) // (30 + 25) / 2
        }
    }

    @Test("groupedMin and groupedMax per group")
    func testGroupedMinMax() async throws {
        try await withSeededTable { repo in
            let minResults = try await repo.query(TestUser.self)
                .groupBy { $0.isActive }
                .groupedMin { $0.age }

            let maxResults = try await repo.query(TestUser.self)
                .groupBy { $0.isActive }
                .groupedMax { $0.age }

            let activeMin = minResults.first { $0.group["is_active"] == "true" }
            let activeMax = maxResults.first { $0.group["is_active"] == "true" }

            #expect(activeMin?.value == 25.0) // Bob
            #expect(activeMax?.value == 30.0) // Alice
        }
    }

    @Test("groupedSum without groupBy throws error")
    func testGroupedSumWithoutGroupByThrows() async throws {
        try await withSeededTable { repo in
            do {
                let _ = try await repo.query(TestUser.self)
                    .groupedSum { $0.age }
                Issue.record("Expected SpectroError.invalidQuery to be thrown")
            } catch is SpectroError {
                // Expected
            }
        }
    }

    @Test("multi-field groupBy works")
    func testMultiFieldGroupBy() async throws {
        try await withSeededTable { repo in
            let results = try await repo.query(TestUser.self)
                .groupBy({ $0.isActive }, { $0.name })
                .groupedCount()

            // Each user has a unique name, so each row is its own group
            #expect(results.count == 3)
            for result in results {
                #expect(result.value == 1.0)
            }
        }
    }
}
}
