import Foundation
import PostgresNIO
import SpectroCommon

/// Closure-based query builder for beautiful, type-safe database operations
///
/// Usage:
/// ```swift
/// let users = try await repo.query(User.self)
///     .where { $0.name == "John" && $0.age > 18 }
///     .orderBy({ $0.createdAt }, .desc)
///     .limit(10)
///     .all()
/// ```
public struct Query<T: Schema>: Sendable {
    private let schema: T.Type
    internal let executor: any QueryExecutor
    // Read through buildWhereClause(), which adds the soft-delete filter.
    private var whereClause: String = ""
    private var whereParameters: [PostgresData] = []
    // Bindings follow SQL clause order, independently of builder call order.
    /// The bindings of `selectSQL`: joins, where, having, then order.
    internal var parameters: [PostgresData] {
        filterParameters + havingParameters + orderFields.flatMap(\.parameters)
    }
    /// The bindings of the source, joins, and where alone, for statements without ORDER BY.
    internal var filterParameters: [PostgresData] {
        (source?.parameters ?? []) + joins.flatMap(\.parameters) + whereParameters
    }
    internal var orderFields: [OrderByClause] = []
    internal var limitValue: Int?
    internal var offsetValue: Int?
    internal var selectedFields: Set<String>?
    internal var joins: [JoinClause] = []
    internal var referencedTables: Set<JoinTableReference> = []
    internal var groupByFields: [String] = []
    internal var havingClause: String = ""
    internal var havingParameters: [PostgresData] = []
    internal var includeSoftDeleted: Bool = false
    internal var lockClause: String?
    /// Rows that replace the table in FROM, under its name, such as a union's.
    internal var source: QuerySource?
    /// `nil` without DISTINCT, empty for DISTINCT, or the qualified columns of DISTINCT ON.
    internal var distinctColumns: [String]?

    internal init(schema: T.Type, executor: any QueryExecutor) {
        self.schema = schema
        self.executor = executor
    }

    /// Bypass the automatic soft-delete filter on the queried and joined tables, returning all records including soft-deleted ones.
    public func withDeleted() -> Query<T> {
        var copy = self
        copy.includeSoftDeleted = true
        return copy
    }

    // MARK: - Row Locks

    /// Lock the queried table's selected rows until the transaction ends, like Ecto's `lock`.
    ///
    /// ```swift
    /// try await repo.transaction { tx in
    ///     let job = try await tx.query(Job.self)
    ///         .where { $0.state == "queued" }
    ///         .orderBy { $0.insertedAt }
    ///         .limit(1)
    ///         .lock(.update, .skipLocked)
    ///         .first()
    /// }
    /// ```
    ///
    /// Only the queried table is locked, so outer joins are allowed. Outside a transaction the
    /// lock is released as soon as the statement ends. Counts and aggregates ignore the lock,
    /// as PostgreSQL does not lock aggregated rows.
    public func lock(_ strength: RowLockStrength = .update, _ wait: RowLockWait = .wait) -> Query<T> {
        var copy = self
        copy.lockClause = " FOR \(strength.sql) OF \(T.tableName.quoted)\(wait.sql)"
        return copy
    }

    // MARK: - Where Clauses

    public func `where`(_ condition: (QueryBuilder<T>) -> QueryCondition) -> Query<T> {
        var copy = self
        let builder = QueryBuilder<T>()
        let queryCondition = condition(builder)

        if !copy.whereClause.isEmpty {
            copy.whereClause += " AND "
        }
        // Parenthesize each clause so an OR inside it cannot absorb the clauses
        // and soft-delete filter that are ANDed around it.
        copy.whereClause += "(\(queryCondition.sql))"
        copy.whereParameters.append(contentsOf: queryCondition.parameters)
        copy.referencedTables.formUnion(queryCondition.referencedTables)

        return copy
    }

    // MARK: - Joins

    public func join<U: Schema>(
        _ joinSchema: U.Type,
        on condition: (JoinBuilder<T, U>) -> QueryCondition
    ) -> Query<T> {
        join(joinSchema, as: nil, on: condition)
    }

    public func join<U: Schema>(
        _ joinSchema: U.Type,
        as alias: String?,
        on condition: (JoinBuilder<T, U>) -> QueryCondition
    ) -> Query<T> {
        var copy = self
        let builder = JoinBuilder<T, U>(rightTableName: alias ?? U.tableName)
        let joinCondition = condition(builder)
        copy.joins.append(JoinClause(
            type: .inner,
            table: joinSchema.tableName,
            alias: alias,
            softDeleteColumn: U.softDeleteColumn,
            condition: joinCondition.sql,
            parameters: joinCondition.parameters,
            referencedTables: joinCondition.referencedTables
        ))
        return copy
    }

    public func leftJoin<U: Schema>(
        _ joinSchema: U.Type,
        on condition: (JoinBuilder<T, U>) -> QueryCondition
    ) -> Query<T> {
        leftJoin(joinSchema, as: nil, on: condition)
    }

    public func leftJoin<U: Schema>(
        _ joinSchema: U.Type,
        as alias: String?,
        on condition: (JoinBuilder<T, U>) -> QueryCondition
    ) -> Query<T> {
        var copy = self
        let builder = JoinBuilder<T, U>(rightTableName: alias ?? U.tableName)
        let joinCondition = condition(builder)
        copy.joins.append(JoinClause(
            type: .left,
            table: joinSchema.tableName,
            alias: alias,
            softDeleteColumn: U.softDeleteColumn,
            condition: joinCondition.sql,
            parameters: joinCondition.parameters,
            referencedTables: joinCondition.referencedTables
        ))
        return copy
    }

    public func rightJoin<U: Schema>(
        _ joinSchema: U.Type,
        on condition: (JoinBuilder<T, U>) -> QueryCondition
    ) -> Query<T> {
        rightJoin(joinSchema, as: nil, on: condition)
    }

    public func rightJoin<U: Schema>(
        _ joinSchema: U.Type,
        as alias: String?,
        on condition: (JoinBuilder<T, U>) -> QueryCondition
    ) -> Query<T> {
        var copy = self
        let builder = JoinBuilder<T, U>(rightTableName: alias ?? U.tableName)
        let joinCondition = condition(builder)
        copy.joins.append(JoinClause(
            type: .right,
            table: joinSchema.tableName,
            alias: alias,
            softDeleteColumn: U.softDeleteColumn,
            condition: joinCondition.sql,
            parameters: joinCondition.parameters,
            referencedTables: joinCondition.referencedTables
        ))
        return copy
    }

    public func joinThrough<U: Schema, Junction: Schema>(
        _ targetSchema: U.Type,
        through junctionSchema: Junction.Type,
        on condition: (ThroughJoinBuilder<T, U, Junction>) -> (QueryCondition, QueryCondition)
    ) -> Query<T> {
        var copy = self
        let builder = ThroughJoinBuilder<T, U, Junction>()
        let (firstJoin, secondJoin) = condition(builder)

        copy.joins.append(JoinClause(
            type: .inner,
            table: junctionSchema.tableName,
            softDeleteColumn: Junction.softDeleteColumn,
            condition: firstJoin.sql,
            parameters: firstJoin.parameters,
            referencedTables: firstJoin.referencedTables
        ))

        copy.joins.append(JoinClause(
            type: .inner,
            table: targetSchema.tableName,
            softDeleteColumn: U.softDeleteColumn,
            condition: secondJoin.sql,
            parameters: secondJoin.parameters,
            referencedTables: secondJoin.referencedTables
        ))

        return copy
    }

    // MARK: - Ordering
    //
    // Field names are quoted at storage time so buildOrderClause() can use
    // them verbatim without risk of double-quoting qualified join fields.

    public func orderBy<V>(_ field: (QueryBuilder<T>) -> QueryField<V>) -> Query<T> {
        var copy = self
        let queryField = field(QueryBuilder<T>())
        copy.orderFields.append(OrderByClause(
            field: queryField.qualifiedName,
            direction: .asc
        ))
        return copy
    }

    public func orderBy<V>(_ field: (QueryBuilder<T>) -> QueryField<V>, _ direction: OrderDirection) -> Query<T> {
        var copy = self
        let queryField = field(QueryBuilder<T>())
        copy.orderFields.append(OrderByClause(
            field: queryField.qualifiedName,
            direction: direction
        ))
        return copy
    }

    public func orderBy<V1, V2>(
        _ field1: (QueryBuilder<T>) -> QueryField<V1>,
        _ direction1: OrderDirection = .asc,
        then field2: (QueryBuilder<T>) -> QueryField<V2>,
        _ direction2: OrderDirection = .asc
    ) -> Query<T> {
        var copy = self
        let builder = QueryBuilder<T>()
        copy.orderFields.append(OrderByClause(field: field1(builder).qualifiedName, direction: direction1))
        copy.orderFields.append(OrderByClause(field: field2(builder).qualifiedName, direction: direction2))
        return copy
    }

    /// Sort by a SQL expression, such as `"\($0.score) * \(weight)"` or `"random()"`. See `SQLFragment`.
    ///
    /// Expression and field keys sort in call order, and the expression's values are bound
    /// parameters. `count()` and aggregates drop the ordering with its parameters.
    public func orderBy(sql expression: (QueryBuilder<T>) -> SQLFragment, _ direction: OrderDirection = .asc) -> Query<T> {
        var copy = self
        let fragment = expression(QueryBuilder<T>())
        copy.orderFields.append(OrderByClause(field: fragment.sql, direction: direction, parameters: fragment.parameters))
        copy.referencedTables.formUnion(fragment.referencedTables)
        return copy
    }

    // MARK: - Field Selection

    /// Return one column or expression instead of models.
    public func select<S: Selection>(_ selector: (QueryBuilder<T>) -> S) -> TupleQuery<T, S.Value> {
        TupleQuery(baseQuery: self, items: [selector(QueryBuilder<T>()).selectionItem])
    }

    /// Return two columns or expressions instead of models. With `groupBy`, the projection is grouped.
    public func select<S1: Selection, S2: Selection>(
        _ selector: (QueryBuilder<T>) -> (S1, S2)
    ) -> TupleQuery<T, Tuple2<S1.Value, S2.Value>> {
        let (s1, s2) = selector(QueryBuilder<T>())
        return TupleQuery(baseQuery: self, items: [s1.selectionItem, s2.selectionItem])
    }

    public func select<S1: Selection, S2: Selection, S3: Selection>(
        _ selector: (QueryBuilder<T>) -> (S1, S2, S3)
    ) -> TupleQuery<T, Tuple3<S1.Value, S2.Value, S3.Value>> {
        let (s1, s2, s3) = selector(QueryBuilder<T>())
        return TupleQuery(baseQuery: self, items: [s1.selectionItem, s2.selectionItem, s3.selectionItem])
    }

    public func select<S1: Selection, S2: Selection, S3: Selection, S4: Selection>(
        _ selector: (QueryBuilder<T>) -> (S1, S2, S3, S4)
    ) -> TupleQuery<T, Tuple4<S1.Value, S2.Value, S3.Value, S4.Value>> {
        let (s1, s2, s3, s4) = selector(QueryBuilder<T>())
        return TupleQuery(baseQuery: self, items: [s1.selectionItem, s2.selectionItem, s3.selectionItem, s4.selectionItem])
    }

    /// Return any number of columns or expressions as a Swift tuple, such as five or more.
    ///
    /// ```swift
    /// let rows = try await repo.query(User.self)
    ///     .select { ($0.id, $0.name, $0.email, $0.age, $0.isActive) }
    ///     .all()   // [(UUID, String, String, Int, Bool)]
    /// ```
    public func select<each S: Selection>(
        _ selector: (QueryBuilder<T>) -> (repeat each S)
    ) -> TupleQuery<T, (repeat (each S).Value)> {
        let selections = selector(QueryBuilder<T>())
        var items: [SelectionItem] = []
        for selection in repeat each selections { items.append(selection.selectionItem) }
        return TupleQuery(baseQuery: self, items: items) { row, fields in
            let columns = row.makeRandomAccess()
            var index = 0
            func next<V>(_: V.Type) throws -> V {
                defer { index += 1 }
                do {
                    return try extractValue(from: columns[data: fields[index]])
                } catch {
                    throw SpectroError.resultDecodingFailed(column: fields[index], expectedType: String(describing: V.self))
                }
            }
            return (repeat try next((each S).Value.self))
        }
    }

    public func selectFields<V>(_ field: (QueryBuilder<T>) -> QueryField<V>) -> Query<T> {
        var copy = self
        let queryField = field(QueryBuilder<T>())
        if copy.selectedFields == nil { copy.selectedFields = [] }
        copy.selectedFields?.insert(queryField.name)
        return copy
    }

    // MARK: - Pagination

    public func limit(_ count: Int) -> Query<T> {
        var copy = self
        copy.limitValue = count
        return copy
    }

    public func offset(_ count: Int) -> Query<T> {
        var copy = self
        copy.offsetValue = count
        return copy
    }

    // MARK: - GROUP BY / HAVING

    public func groupBy<V>(_ field: (QueryBuilder<T>) -> QueryField<V>) -> Query<T> {
        var copy = self
        let queryField = field(QueryBuilder<T>())
        copy.groupByFields.append(queryField.name)
        return copy
    }

    public func groupBy<V1, V2>(
        _ f1: (QueryBuilder<T>) -> QueryField<V1>,
        _ f2: (QueryBuilder<T>) -> QueryField<V2>
    ) -> Query<T> {
        var copy = self
        let builder = QueryBuilder<T>()
        copy.groupByFields.append(f1(builder).name)
        copy.groupByFields.append(f2(builder).name)
        return copy
    }

    public func having(_ condition: (QueryBuilder<T>) -> QueryCondition) -> Query<T> {
        var copy = self
        let builder = QueryBuilder<T>()
        let cond = condition(builder)
        if !copy.havingClause.isEmpty {
            copy.havingClause += " AND "
        }
        copy.havingClause += "(\(cond.sql))"
        copy.havingParameters.append(contentsOf: cond.parameters)
        copy.referencedTables.formUnion(cond.referencedTables)
        return copy
    }

    // MARK: - Relationship Preloading
    //
    // Keys paths must be WritableKeyPath so PreloadQuery can inject loaded data
    // back into the struct via entity[keyPath: \.$posts] = loadedRelation.
    // The foreignKey parameter names the column on the *related* table that
    // holds the parent ID (HasMany / HasOne), or the column on *this* table
    // that holds the related ID (BelongsTo). When omitted, the foreign key declared
    // on the relationship's wrapper is used, then the convention "<ParentTypeName>Id"
    // (e.g. User → "userId").

    /// Load a has-many or many-to-many relationship in one query for all results.
    /// `customize` adjusts the query that loads the related records; see `PreloadQuery`.
    public func preload<Related: Schema>(
        _ keyPath: WritableKeyPath<T, SpectroLazyRelation<[Related]>>,
        foreignKey: String? = nil,
        _ customize: PreloadCustomization<Related>? = nil
    ) -> PreloadQuery<T> {
        PreloadQuery(baseQuery: self, preloaders: []).preload(keyPath, foreignKey: foreignKey, customize)
    }

    /// Load a has-one or belongs-to relationship in one query for all results.
    /// `customize` adjusts the query that loads the related records; see `PreloadQuery`.
    public func preload<Related: Schema>(
        _ keyPath: WritableKeyPath<T, SpectroLazyRelation<Related?>>,
        foreignKey: String? = nil,
        _ customize: PreloadCustomization<Related>? = nil
    ) -> PreloadQuery<T> {
        PreloadQuery(baseQuery: self, preloaders: []).preload(keyPath, foreignKey: foreignKey, customize)
    }

    // MARK: - Execution

    public func all() async throws -> [T] {
        try validateJoins()
        guard !joins.contains(where: { $0.type == .right }) else {
            throw SpectroError.invalidSchema(reason: "A right join can have an absent main row and cannot return nonoptional models. Reverse the query and use a left join.")
        }
        let sql = buildSQL()
        let rows = try await executor.executeQuery(
            sql: sql,
            parameters: parameters,
            resultMapper: { $0 }
        )
        var results: [T] = []
        for row in rows {
            results.append(try await T.from(row: row, allowingMissingColumns: selectedFields != nil))
        }
        return results
    }

    var firstLimit: Int { limitValue == 0 ? 0 : 1 }

    public func first() async throws -> T? {
        try await limit(firstLimit).all().first
    }

    public func firstOrFail() async throws -> T {
        guard let result = try await first() else {
            throw SpectroError.notFound(schema: T.tableName, id: "(query)")
        }
        return result
    }

    /// The number of rows, ignoring limit and offset; of a grouped query, the number of groups.
    public func count() async throws -> Int {
        try validateJoins()
        if distinctColumns != nil { return try await distinctRows().count() }
        var sql = buildCountSQL()
        var parameters = filterParameters
        if !groupByFields.isEmpty {
            // The number of groups, as counting a grouped subquery does in Ecto.
            var groups = self
            groups.orderFields = []
            groups.limitValue = nil
            groups.offsetValue = nil
            groups.lockClause = nil
            sql = renumberPlaceholders(in: "SELECT COUNT(*) AS count FROM (\(groups.selectSQL(selectClause: "1"))) AS \"spectro_rows\"")
            parameters = groups.parameters
        }
        let results = try await executor.executeQuery(
            sql: sql,
            parameters: parameters,
            resultMapper: { row in
                let randomAccess = row.makeRandomAccess()
                guard let count = randomAccess[data: "count"].int else {
                    throw SpectroError.resultDecodingFailed(column: "count", expectedType: "Int")
                }
                return count
            }
        )
        return results.first ?? 0
    }

    /// Fetch a single page of results, issuing a COUNT query and a paginated SELECT.
    ///
    /// ```swift
    /// let page = try await repo.query(User.self)
    ///     .where { $0.isActive == true }
    ///     .orderBy({ $0.createdAt }, .desc)
    ///     .page(size: 20, page: 1)
    /// // page.items, page.totalCount, page.hasNextPage …
    /// ```
    public func page(size: Int, page: Int = 1) async throws -> Page<T> {
        let total = try await self.count()
        let items = try await self.limit(size).offset((page - 1) * size).all()
        return Page(items: items, totalCount: total, pageSize: size, pageNumber: page)
    }

    // MARK: - Aggregates
    //
    // Each result has the column's type, and is nil for an empty set. Each function has an
    // overload for an optional column, whose NULLs it ignores as SQL does.

    /// The sum of a numeric column, in the column's type. An integer or floating-point sum is
    /// cast back to the column's SQL type, so one that does not fit throws instead of wrapping.
    public func sum<V: DatabaseValue & Numeric>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> V? {
        try await aggregateExecute(function: "SUM", column: field(QueryBuilder<T>()).name, cast: V.postgresType.aggregateCastName)
    }

    public func sum<V: DatabaseValue & Numeric>(_ field: (QueryBuilder<T>) -> QueryField<V?>) async throws -> V? {
        try await aggregateExecute(function: "SUM", column: field(QueryBuilder<T>()).name, cast: V.postgresType.aggregateCastName)
    }

    /// The mean of an integer column, as a `Double`.
    public func avg<V: DatabaseValue & BinaryInteger>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> Double? {
        try await aggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name, cast: "DOUBLE PRECISION")
    }

    public func avg<V: DatabaseValue & BinaryInteger>(_ field: (QueryBuilder<T>) -> QueryField<V?>) async throws -> Double? {
        try await aggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name, cast: "DOUBLE PRECISION")
    }

    /// The mean of a floating-point column, as a `Double`.
    public func avg<V: DatabaseValue & BinaryFloatingPoint>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> Double? {
        try await aggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name, cast: "DOUBLE PRECISION")
    }

    public func avg<V: DatabaseValue & BinaryFloatingPoint>(_ field: (QueryBuilder<T>) -> QueryField<V?>) async throws -> Double? {
        try await aggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name, cast: "DOUBLE PRECISION")
    }

    /// The mean of a `Decimal` column, as a `Decimal`.
    public func avg(_ field: (QueryBuilder<T>) -> QueryField<Decimal>) async throws -> Decimal? {
        try await aggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name, cast: nil)
    }

    public func avg(_ field: (QueryBuilder<T>) -> QueryField<Decimal?>) async throws -> Decimal? {
        try await aggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name, cast: nil)
    }

    /// The least value of a column, such as a number, a date, or a string, in the column's type.
    public func min<V: DatabaseValue & Comparable>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> V? {
        try await aggregateExecute(function: "MIN", column: field(QueryBuilder<T>()).name, cast: nil)
    }

    public func min<V: DatabaseValue & Comparable>(_ field: (QueryBuilder<T>) -> QueryField<V?>) async throws -> V? {
        try await aggregateExecute(function: "MIN", column: field(QueryBuilder<T>()).name, cast: nil)
    }

    /// The greatest value of a column, such as a number, a date, or a string, in the column's type.
    public func max<V: DatabaseValue & Comparable>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> V? {
        try await aggregateExecute(function: "MAX", column: field(QueryBuilder<T>()).name, cast: nil)
    }

    public func max<V: DatabaseValue & Comparable>(_ field: (QueryBuilder<T>) -> QueryField<V?>) async throws -> V? {
        try await aggregateExecute(function: "MAX", column: field(QueryBuilder<T>()).name, cast: nil)
    }

    private func aggregateExecute<R: DatabaseValue>(function: String, column: String, cast: String?) async throws -> R? {
        try validateJoins()
        guard groupByFields.isEmpty else {
            let name = function.lowercased()
            throw SpectroError.invalidQuery("\(name)() of a grouped query has one value per group; use grouped\(name.capitalized)() instead")
        }
        if distinctColumns != nil { return try await distinctRows().aggregateExecute(function: function, column: column, cast: cast) }
        var expression = "\(function)(\(qualifiedColumn(column)))"
        if let cast { expression = "CAST(\(expression) AS \(cast))" }
        let results = try await executor.executeQuery(
            sql: buildAggregateSQL(expression: expression),
            parameters: filterParameters,
            resultMapper: { row -> R? in
                let data = row.makeRandomAccess()[data: "agg_result"]
                guard data.value != nil else { return nil }
                // A value that does not fit the Swift type, such as a numeric of more than 38 digits.
                guard let value = R.fromPostgresData(data) else {
                    throw SpectroError.resultDecodingFailed(column: column, expectedType: "\(R.self)")
                }
                return value
            }
        )
        return results.first ?? nil
    }

    // MARK: - Grouped Aggregates

    /// The sum per group as a floating-point `Double`. Large integer and decimal sums can lose precision.
    /// Use ``groupedSum(as:_:)-5ly2c`` to keep the column's Swift numeric type.
    ///
    /// ```swift
    /// let totals = try await repo.query(Order.self).groupBy { $0.status }
    ///     .groupedSum(as: Decimal.self) { $0.amount }
    /// ```
    public func groupedSum<V: Numeric>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> [GroupedResult] {
        try await groupedAggregateExecute(function: "SUM", column: field(QueryBuilder<T>()).name)
    }

    /// The sum per group in the column's Swift type, with the same precision and overflow rules as `sum`.
    public func groupedSum<V: DatabaseValue & Numeric>(
        as type: V.Type, _ field: (QueryBuilder<T>) -> QueryField<V>
    ) async throws -> [GroupedValue<V>] {
        try await groupedAggregateExecute(function: "SUM", column: field(QueryBuilder<T>()).name, cast: V.postgresType.aggregateCastName)
    }

    public func groupedSum<V: DatabaseValue & Numeric>(
        as type: V.Type, _ field: (QueryBuilder<T>) -> QueryField<V?>
    ) async throws -> [GroupedValue<V>] {
        try await groupedAggregateExecute(function: "SUM", column: field(QueryBuilder<T>()).name, cast: V.postgresType.aggregateCastName)
    }

    public func groupedAvg<V: Numeric>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> [GroupedResult] {
        try await groupedAggregateExecute(function: "AVG", column: field(QueryBuilder<T>()).name)
    }

    public func groupedMin<V: Numeric>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> [GroupedResult] {
        try await groupedAggregateExecute(function: "MIN", column: field(QueryBuilder<T>()).name)
    }

    public func groupedMax<V: Numeric>(_ field: (QueryBuilder<T>) -> QueryField<V>) async throws -> [GroupedResult] {
        try await groupedAggregateExecute(function: "MAX", column: field(QueryBuilder<T>()).name)
    }

    public func groupedCount() async throws -> [GroupedResult] {
        try await groupedAggregateExecute(function: "COUNT", column: "*")
    }

    private func groupedAggregateExecute<R: DatabaseValue>(function: String, column: String, cast: String? = "DOUBLE PRECISION") async throws -> [GroupedValue<R>] {
        try validateJoins()
        if distinctColumns != nil { return try await distinctRows(grouped: true).groupedAggregateExecute(function: function, column: column, cast: cast) }
        guard !groupByFields.isEmpty else {
            throw SpectroError.invalidQuery("grouped\(function.lowercased().capitalized)() requires at least one groupBy() clause")
        }

        let sql = buildGroupedAggregateSQL(function: function, column: column, cast: cast)
        let allParameters = filterParameters + havingParameters + orderFields.flatMap(\.parameters)

        return try await executor.executeQuery(
            sql: sql,
            parameters: allParameters,
            resultMapper: { row in
                let randomAccess = row.makeRandomAccess()
                var group: [String: String] = [:]
                for col in self.groupByFields {
                    if let str = randomAccess[data: col].string {
                        group[col] = str
                    } else if let b = randomAccess[data: col].bool {
                        group[col] = b ? "true" : "false"
                    } else if let i = randomAccess[data: col].int {
                        group[col] = String(i)
                    } else if let d = randomAccess[data: col].double {
                        group[col] = String(d)
                    }
                }
                let data = randomAccess[data: "agg_result"]
                guard data.value != nil else { return GroupedValue(group: group, value: nil) }
                guard let value = R.fromPostgresData(data) else {
                    throw SpectroError.resultDecodingFailed(column: column, expectedType: "\(R.self)")
                }
                return GroupedValue(group: group, value: value)
            }
        )
    }

    // MARK: - SQL Building

    internal func buildSQL(selectClause: String? = nil) -> String {
        renumberPlaceholders(in: selectSQL(selectClause: selectClause))
    }

    /// The SELECT with unnumbered `?` placeholders, for embedding in another statement.
    /// Its bindings are `parameters`, the HAVING clause's after the where's.
    internal func selectSQL(selectClause: String? = nil) -> String {
        let selection = selectClause ?? buildSelectClause()
        let joinClause = buildJoinClause()
        let orderClause = buildOrderClause()
        let limitClause = buildLimitClause()
        let effectiveWhere = buildWhereClause()

        var sql = "SELECT \(distinctClause)\(selection) FROM \(fromClause)"

        if !joinClause.isEmpty { sql += " \(joinClause)" }
        if !effectiveWhere.isEmpty { sql += " WHERE \(effectiveWhere)" }
        if !groupByFields.isEmpty {
            sql += " GROUP BY \(groupByFields.map { qualifiedColumn($0) }.joined(separator: ", "))"
        }
        if !havingClause.isEmpty { sql += " HAVING \(havingClause)" }
        if !orderClause.isEmpty { sql += " ORDER BY \(orderClause)" }
        if !limitClause.isEmpty { sql += limitClause }
        if let lockClause { sql += lockClause }

        return sql
    }

    internal func buildCountSQL() -> String {
        let joinClause = buildJoinClause()
        let effectiveWhere = buildWhereClause()

        var sql = "SELECT COUNT(*) as count FROM \(fromClause)"

        if !joinClause.isEmpty { sql += " \(joinClause)" }
        if !effectiveWhere.isEmpty { sql += " WHERE \(effectiveWhere)" }

        return renumberPlaceholders(in: sql)
    }

    internal func buildWhereClause() -> String {
        // A source's rows were filtered where they were selected.
        if includeSoftDeleted || source != nil { return whereClause }
        guard let sdf = T.softDeleteColumn else { return whereClause }
        let column = joins.isEmpty ? sdf.quoted : "\(T.tableName.quoted).\(sdf.quoted)"
        let sdFilter = "\(column) IS NULL"
        return whereClause.isEmpty ? sdFilter : "\(sdFilter) AND \(whereClause)"
    }

    private func buildAggregateSQL(expression: String) -> String {
        let joinClause = buildJoinClause()
        let effectiveWhere = buildWhereClause()

        var sql = "SELECT \(expression) as agg_result FROM \(fromClause)"

        if !joinClause.isEmpty { sql += " \(joinClause)" }
        if !effectiveWhere.isEmpty { sql += " WHERE \(effectiveWhere)" }

        return renumberPlaceholders(in: sql)
    }

    private func buildGroupedAggregateSQL(function: String, column: String, cast: String?) -> String {
        let groupColumns = groupByFields.map { qualifiedColumn($0) }.joined(separator: ", ")
        let joinClause = buildJoinClause()
        let effectiveWhere = buildWhereClause()

        let colExpr = column == "*" ? "*" : qualifiedColumn(column)
        var expression = "\(function)(\(colExpr))"
        if let cast { expression = "CAST(\(expression) AS \(cast))" }
        var sql = "SELECT \(groupColumns), \(expression) as agg_result FROM \(fromClause)"

        if !joinClause.isEmpty { sql += " \(joinClause)" }
        if !effectiveWhere.isEmpty { sql += " WHERE \(effectiveWhere)" }
        sql += " GROUP BY \(groupColumns)"
        if !havingClause.isEmpty { sql += " HAVING \(havingClause)" }

        let orderClause = buildOrderClause()
        if !orderClause.isEmpty { sql += " ORDER BY \(orderClause)" }
        let limitClause = buildLimitClause()
        if !limitClause.isEmpty { sql += limitClause }

        return renumberPlaceholders(in: sql)
    }

    /// The table, or the source rows under the table's name, so qualified columns still resolve.
    private var fromClause: String {
        source.map { "(\($0.sql)) AS \(T.tableName.quoted)" } ?? T.tableName.quoted
    }

    private var distinctClause: String {
        guard let distinctColumns else { return "" }
        return distinctColumns.isEmpty ? "DISTINCT " : "DISTINCT ON (\(distinctColumns.joined(separator: ", "))) "
    }

    private func buildSelectClause() -> String {
        guard let fields = selectedFields, !fields.isEmpty else {
            return joins.isEmpty ? "*" : "\(T.tableName.quoted).*"
        }
        // Keep result column names unqualified for decoding.
        return fields.sorted().map { qualifiedColumn($0) }.joined(separator: ", ")
    }

    internal func qualifiedColumn(_ column: String) -> String {
        "\(T.tableName.quoted).\(column.quoted)"
    }

    internal func buildJoinClause() -> String {
        guard !joins.isEmpty else { return "" }
        return joins.map { join in
            let table = join.table.quoted
            let identifier = join.identifier.quoted
            if let source = join.source {
                return "\(join.type.sql) LATERAL (\(source.sql)) AS \(identifier) ON \(join.condition)"
            }
            // Joining the filtered rows under the table's own name hides soft-deleted rows
            // for every join type; a filter in ON is wrong for a right join, in WHERE for a left.
            guard let sdf = join.softDeleteColumn, !includeSoftDeleted else {
                let source = join.alias.map { "\(table) AS \($0.quoted)" } ?? table
                return "\(join.type.sql) \(source) ON \(join.condition)"
            }
            return "\(join.type.sql) (SELECT * FROM \(table) WHERE \(sdf.quoted) IS NULL) AS \(identifier) ON \(join.condition)"
        }.joined(separator: " ")
    }

    /// Validate identifiers before sending SQL to the server. PostgreSQL silently truncates
    /// identifiers longer than 63 bytes, which can turn distinct aliases into duplicates.
    internal func validateJoins() throws {
        if let error = source?.error { throw error }
        var tablesByIdentifier = [T.tableName: T.tableName]
        func validate(_ references: Set<JoinTableReference>, available: [String: String]) throws {
            for reference in references.sorted(by: { $0.identifier < $1.identifier }) {
                guard let actualTable = available[reference.identifier] else {
                    throw SpectroError.invalidSchema(reason: "Query refers to missing alias '\(reference.identifier)'.")
                }
                guard actualTable == reference.table else {
                    throw SpectroError.invalidSchema(reason: "Alias '\(reference.identifier)' refers to table '\(actualTable)', not '\(reference.table)'.")
                }
            }
        }
        for join in joins {
            if let error = join.source?.error { throw error }
            if let alias = join.alias {
                let bytes = Array(alias.utf8)
                let valid = !bytes.isEmpty && bytes.count <= 63 &&
                    (bytes[0] == 95 || (65...90).contains(bytes[0]) || (97...122).contains(bytes[0])) &&
                    bytes.dropFirst().allSatisfy { $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
                guard valid else {
                    throw SpectroError.invalidSchema(reason: "Invalid join alias '\(alias)'. Use an identifier of 1...63 ASCII letters, digits, or underscores, starting with a letter or underscore.")
                }
            }
            guard tablesByIdentifier[join.identifier] == nil else {
                throw SpectroError.invalidSchema(reason: "Duplicate join identifier '\(join.identifier)'. Give repeated tables distinct aliases.")
            }
            var available = tablesByIdentifier
            available[join.identifier] = join.table
            try validate(join.referencedTables, available: available)
            tablesByIdentifier = available
        }
        try validate(referencedTables, available: tablesByIdentifier)
    }

    internal func buildOrderClause() -> String {
        // DISTINCT ON needs its columns first in ORDER BY; prepend those the ordering lacks there, like Ecto.
        let columns = distinctColumns ?? []
        let leading = orderFields.prefix { columns.contains($0.field) }.map(\.field)
        let ordering = columns.filter { !leading.contains($0) }.map { OrderByClause(field: $0, direction: .asc) } + orderFields
        // Fields are pre-quoted at storage time (see orderBy methods above)
        return ordering.map { "\($0.field) \($0.direction.sql)" }
            .joined(separator: ", ")
    }

    internal func buildLimitClause() -> String {
        var clause = ""
        if let limit = limitValue {
            guard limit >= 0 else { return "" }
            clause += " LIMIT \(limit)"
        }
        if let offset = offsetValue {
            guard offset >= 0 else { return clause }
            clause += " OFFSET \(offset)"
        }
        return clause
    }

    // MARK: - Helpers

    internal func mapRowToSchema(_ row: PostgresRow) async throws -> T {
        try await T.from(row: row)
    }

    private func extractRelationshipName<Related>(from keyPath: KeyPath<T, SpectroLazyRelation<Related>>) -> String {
        if let name = T._keyPathToColumn[keyPath] { return name }
        if let propertyName = keyPath.propertyName { return propertyName }
        let keyPathString = String(describing: keyPath)
        if let match = keyPathString.range(of: #"\.\$?([a-zA-Z_][a-zA-Z0-9_]*)>*$"#, options: .regularExpression) {
            return String(keyPathString[match])
                .replacingOccurrences(of: ".", with: "")
                .replacingOccurrences(of: "$", with: "")
                .replacingOccurrences(of: ">", with: "")
        }
        return "unknown_relationship"
    }
}

// MARK: - TupleQuery

public struct TupleQuery<T: Schema, Result: Sendable>: Sendable {
    private let baseQuery: Query<T>
    private let items: [SelectionItem]
    /// The result column of each item: a table column's name, or an expression's alias.
    private let selectedFields: [String]
    /// Decodes a row from the result columns, unless `Result` is a single value or `TupleBuildable`.
    private let decode: (@Sendable (PostgresRow, [String]) throws -> Result)?

    internal init(baseQuery: Query<T>, items: [SelectionItem], decode: (@Sendable (PostgresRow, [String]) throws -> Result)? = nil) {
        self.baseQuery = baseQuery
        self.items = items
        self.decode = decode
        self.selectedFields = items.enumerated().map { index, item in item.column ?? "spectro_select_\(index)" }
    }

    private func with(_ query: Query<T>) -> TupleQuery<T, Result> {
        TupleQuery(baseQuery: query, items: items, decode: decode)
    }

    public func `where`(_ condition: (QueryBuilder<T>) -> QueryCondition) -> TupleQuery<T, Result> {
        with(baseQuery.where(condition))
    }

    public func orderBy<V>(_ field: (QueryBuilder<T>) -> QueryField<V>) -> TupleQuery<T, Result> {
        with(baseQuery.orderBy(field))
    }

    public func orderBy<V>(_ field: (QueryBuilder<T>) -> QueryField<V>, _ direction: OrderDirection) -> TupleQuery<T, Result> {
        with(baseQuery.orderBy(field, direction))
    }

    /// Sort by a SQL expression, such as an aggregate of a grouped projection. See `Query.orderBy(sql:_:)`.
    public func orderBy(sql expression: (QueryBuilder<T>) -> SQLFragment, _ direction: OrderDirection = .asc) -> TupleQuery<T, Result> {
        with(baseQuery.orderBy(sql: expression, direction))
    }

    public func limit(_ count: Int) -> TupleQuery<T, Result> {
        with(baseQuery.limit(count))
    }

    public func offset(_ count: Int) -> TupleQuery<T, Result> {
        with(baseQuery.offset(count))
    }

    /// Remove duplicate results: `SELECT DISTINCT`. `count()` then counts distinct results.
    public func distinct() -> TupleQuery<T, Result> {
        with(baseQuery.distinct())
    }

    public func all() async throws -> [Result] {
        let context = try inspectionContext()
        return try await context.executor.executeQuery(
            sql: context.sql,
            parameters: context.parameters,
            resultMapper: { row in try mapRowToTuple(row) }
        )
    }

    internal func inspectionContext() throws -> (sql: String, parameters: [PostgresData], executor: any QueryExecutor) {
        try baseQuery.validateJoins()
        let projection = subquery
        return (renumberPlaceholders(in: projection.sql), projection.parameters, baseQuery.executor)
    }

    public func first() async throws -> Result? {
        try await limit(baseQuery.firstLimit).all().first
    }

    public func firstOrFail() async throws -> Result {
        guard let result = try await first() else {
            throw SpectroError.notFound(schema: T.tableName, id: "(query)")
        }
        return result
    }

    /// The number of results: of rows, or of distinct results or groups.
    public func count() async throws -> Int {
        guard baseQuery.distinctColumns != nil || !baseQuery.groupByFields.isEmpty else { return try await baseQuery.count() }
        try baseQuery.validateJoins()
        var rows = baseQuery
        rows.limitValue = nil
        rows.offsetValue = nil
        rows.lockClause = nil
        let projection = with(rows).subquery
        let counts = try await baseQuery.executor.executeQuery(
            sql: renumberPlaceholders(in: "SELECT COUNT(*) AS count FROM (\(projection.sql)) AS \"spectro_rows\""),
            parameters: projection.parameters
        ) { row in
            row.makeRandomAccess()[data: "count"].int ?? 0
        }
        return counts.first ?? 0
    }

    /// The projected SELECT with `?` placeholders and its bindings in clause order, with the
    /// base query's grouping, to run or to embed in another statement.
    internal var subquery: QuerySource {
        let selection = zip(items, selectedFields).map { item, name in
            item.column == nil ? "(\(item.sql)) AS \(name.quoted)" : item.sql
        }.joined(separator: ", ")
        return QuerySource(
            sql: baseQuery.selectSQL(selectClause: selection),
            parameters: items.flatMap(\.parameters) + baseQuery.parameters
        )
    }

    private func mapRowToTuple(_ row: PostgresRow) throws -> Result {
        if let decode { return try decode(row, selectedFields) }
        if let tupleBuildableType = Result.self as? any TupleBuildable.Type {
            let mapped = try TupleMapper.mapRow(row, selectedFields: selectedFields, to: tupleBuildableType)
            guard let result = mapped as? Result else {
                throw SpectroError.resultDecodingFailed(
                    column: selectedFields.joined(separator: ", "),
                    expectedType: String(describing: Result.self)
                )
            }
            return result
        }
        if selectedFields.count == 1 {
            do {
                return try extractValue(from: row.makeRandomAccess()[data: selectedFields[0]])
            } catch {
                throw SpectroError.resultDecodingFailed(
                    column: selectedFields[0],
                    expectedType: String(describing: Result.self)
                )
            }
        }
        throw SpectroError.notImplemented("Result type \(Result.self) must conform to TupleBuildable for multi-field selection")
    }
}

// MARK: - Selections

/// A column or SQL expression that `select` returns: a `QueryField` or an `SQLExpression`.
public protocol Selection<Value>: Sendable {
    associatedtype Value: Sendable
    /// The selection's SQL, built by Spectro.
    var selectionItem: SelectionItem { get }
}

/// The SQL of a `Selection`.
public struct SelectionItem: Sendable {
    let sql: String
    let parameters: [PostgresData]
    /// The result column of a table column. An expression has none and gets an alias.
    let column: String?
}

extension QueryField: Selection where V: DatabaseValue {
    public typealias Value = V

    public var selectionItem: SelectionItem {
        SelectionItem(sql: "\(tableName.quoted).\(name.quoted)", parameters: [], column: name)
    }
}

/// A SQL expression that a projection selects and decodes as `Value`, such as an aggregate
/// or a window function. Make one with `QueryBuilder.expression(_:as:)`.
public struct SQLExpression<Value: DatabaseValue>: Selection {
    let fragment: SQLFragment

    public var selectionItem: SelectionItem {
        SelectionItem(sql: fragment.sql, parameters: fragment.parameters, column: nil)
    }
}

extension QueryBuilder {
    /// Select a SQL expression decoded as `type`. See `SQLFragment`.
    ///
    /// ```swift
    /// let totals = try await repo.query(Post.self)
    ///     .groupBy { $0.authorId }
    ///     .select { ($0.authorId, $0.expression("count(*)", as: Int.self)) }
    ///     .orderBy(sql: { _ in "count(*)" }, .desc)
    ///     .all()
    ///
    /// let ranked = try await repo.query(Post.self)
    ///     .select { ($0.title, $0.expression("rank() OVER (PARTITION BY \($0.authorId) ORDER BY \($0.views) DESC)", as: Int.self)) }
    ///     .all()
    /// ```
    ///
    /// Decode an expression that can be NULL, such as `sum` over no rows, as an `Optional`.
    public func expression<V: DatabaseValue>(_ fragment: SQLFragment, as type: V.Type) -> SQLExpression<V> {
        SQLExpression(fragment: fragment)
    }
}

// MARK: - QueryBuilder

@dynamicMemberLookup
public struct QueryBuilder<T: Schema>: Sendable {
    public init() {}

    public subscript<V>(dynamicMember keyPath: KeyPath<T, V>) -> QueryField<V> {
        QueryField<V>(name: T.column(for: keyPath), tableName: T.tableName)
    }

    /// Refer to a joined table's columns, by its alias or, without one, its table name.
    ///
    /// ```swift
    /// repo.query(Post.self)
    ///     .join(User.self) { $0.left.userId == $0.right.id }
    ///     .where { $0.table(User.self).name == "Ana" }
    /// ```
    public func table<Model: Schema>(_ type: Model.Type, as alias: String? = nil) -> JoinQueryField<Model> {
        JoinQueryField<Model>(tableName: alias ?? Model.tableName)
    }
}

// MARK: - QueryField

public struct QueryField<V>: Sendable {
    // Preserve the database name for decoding; SQL also needs the owning table.
    let name: String
    let tableName: String
    private var binaryCollation = false

    init(name: String, tableName: String) {
        self.name = name
        self.tableName = tableName
    }

    // Qualify immediately so filters and ordering also work when a join is added later.
    var qualifiedName: String {
        let column = "\(tableName.quoted).\(name.quoted)"
        return binaryCollation ? "(\(column) COLLATE \"C\")" : column
    }

    fileprivate func withBinaryCollation() -> Self {
        var field = self
        field.binaryCollation = true
        return field
    }
}

extension QueryField where V == String {
    /// Compare exact bytes using PostgreSQL's C collation, independently of the column's locale.
    /// With a UTF-8 database, ordering is lexicographic UTF-8 order. No Unicode normalization occurs.
    public func binaryCollated() -> Self { withBinaryCollation() }
}

extension QueryField where V == String? {
    /// The nullable form of `QueryField<String>.binaryCollated()`. NULL semantics are unchanged.
    public func binaryCollated() -> Self { withBinaryCollation() }
}

// MARK: - QueryCondition
//
// SQL uses `?` as a positional sentinel — never $N.
// Column names are quoted at the point of operator use below.
// Placeholders are numbered once at query assembly time.

public struct QueryCondition: Sendable {
    let sql: String
    let parameters: [PostgresData]
    let referencedTables: Set<JoinTableReference>

    init(sql: String, parameters: [PostgresData] = [], referencedTables: Set<JoinTableReference> = []) {
        self.sql = sql
        self.parameters = parameters
        self.referencedTables = referencedTables
    }
}

// MARK: - QueryField Operators

/// `column = NULL` matches no row, so a nil value compares with `IS [NOT] NULL` instead.
fileprivate func equality(_ column: String, _ value: Any, negated: Bool, referencedTables: Set<JoinTableReference> = []) -> QueryCondition {
    let data = convertToPostgresData(value)
    guard data.value != nil else {
        return QueryCondition(sql: "\(column) IS \(negated ? "NOT " : "")NULL", referencedTables: referencedTables)
    }
    return QueryCondition(sql: "\(column) \(negated ? "!=" : "=") ?", parameters: [data], referencedTables: referencedTables)
}

extension QueryField where V: Equatable {
    public static func == (lhs: QueryField<V>, rhs: V) -> QueryCondition {
        equality(lhs.qualifiedName, rhs, negated: false)
    }

    public static func != (lhs: QueryField<V>, rhs: V) -> QueryCondition {
        equality(lhs.qualifiedName, rhs, negated: true)
    }
}

extension QueryField where V: Comparable {
    public static func > (lhs: QueryField<V>, rhs: V) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) > ?", parameters: [convertToPostgresData(rhs)])
    }

    public static func >= (lhs: QueryField<V>, rhs: V) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) >= ?", parameters: [convertToPostgresData(rhs)])
    }

    public static func < (lhs: QueryField<V>, rhs: V) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) < ?", parameters: [convertToPostgresData(rhs)])
    }

    public static func <= (lhs: QueryField<V>, rhs: V) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) <= ?", parameters: [convertToPostgresData(rhs)])
    }
}

extension QueryField where V == String {
    public func like(_ pattern: String) -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) LIKE ?", parameters: [PostgresData(string: pattern)])
    }

    public func ilike(_ pattern: String) -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) ILIKE ?", parameters: [PostgresData(string: pattern)])
    }

    public func notLike(_ pattern: String) -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) NOT LIKE ?", parameters: [PostgresData(string: pattern)])
    }

    public func notIlike(_ pattern: String) -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) NOT ILIKE ?", parameters: [PostgresData(string: pattern)])
    }

    private func literalPattern(_ text: String) -> String {
        text.replacingOccurrences(of: #"\"#, with: #"\\"#)
            .replacingOccurrences(of: "%", with: #"\%"#)
            .replacingOccurrences(of: "_", with: #"\_"#)
    }

    public func startsWith(_ prefix: String) -> QueryCondition {
        like("\(literalPattern(prefix))%")
    }

    public func endsWith(_ suffix: String) -> QueryCondition {
        like("%\(literalPattern(suffix))")
    }

    public func contains(_ substring: String) -> QueryCondition {
        like("%\(literalPattern(substring))%")
    }

    public func iStartsWith(_ prefix: String) -> QueryCondition {
        ilike("\(literalPattern(prefix))%")
    }

    public func iEndsWith(_ suffix: String) -> QueryCondition {
        ilike("%\(literalPattern(suffix))")
    }

    public func iContains(_ substring: String) -> QueryCondition {
        ilike("%\(literalPattern(substring))%")
    }
}

extension QueryField where V: Equatable {
    public func `in`<S: Sequence>(_ values: S) -> QueryCondition where S.Element == V {
        let valueArray = Array(values)
        guard !valueArray.isEmpty else {
            return QueryCondition(sql: "FALSE", parameters: [])
        }
        let placeholders = Array(repeating: "?", count: valueArray.count).joined(separator: ", ")
        return QueryCondition(
            sql: "\(qualifiedName) IN (\(placeholders))",
            parameters: valueArray.map { convertToPostgresData($0) }
        )
    }

    public func notIn<S: Sequence>(_ values: S) -> QueryCondition where S.Element == V {
        let valueArray = Array(values)
        guard !valueArray.isEmpty else {
            return QueryCondition(sql: "TRUE", parameters: [])
        }
        let placeholders = Array(repeating: "?", count: valueArray.count).joined(separator: ", ")
        return QueryCondition(
            sql: "\(qualifiedName) NOT IN (\(placeholders))",
            parameters: valueArray.map { convertToPostgresData($0) }
        )
    }
}

extension QueryField where V: Comparable {
    public func between(_ lower: V, and upper: V) -> QueryCondition {
        QueryCondition(
            sql: "\(qualifiedName) BETWEEN ? AND ?",
            parameters: [convertToPostgresData(lower), convertToPostgresData(upper)]
        )
    }
}

extension QueryField where V == Date {
    public func before(_ date: Date) -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) < ?", parameters: [PostgresData(date: date)])
    }

    public func after(_ date: Date) -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) > ?", parameters: [PostgresData(date: date)])
    }

    public func isToday() -> QueryCondition {
        QueryCondition(sql: "DATE(\(qualifiedName)) = CURRENT_DATE")
    }

    public func isThisWeek() -> QueryCondition {
        QueryCondition(sql: "DATE_TRUNC('week', \(qualifiedName)) = DATE_TRUNC('week', CURRENT_DATE)")
    }

    public func isThisMonth() -> QueryCondition {
        QueryCondition(sql: "DATE_TRUNC('month', \(qualifiedName)) = DATE_TRUNC('month', CURRENT_DATE)")
    }

    public func isThisYear() -> QueryCondition {
        QueryCondition(sql: "DATE_TRUNC('year', \(qualifiedName)) = DATE_TRUNC('year', CURRENT_DATE)")
    }
}

// MARK: - Array Operators

extension QueryField {
    /// `element = ANY(column)`: the array column contains `element`.
    public func contains<E: DatabaseValue>(_ element: E) -> QueryCondition where V == [E] {
        QueryCondition(sql: "? = ANY(\(qualifiedName))", parameters: [convertToPostgresData(element)])
    }

    /// `column @> elements`: the array column contains every one of `elements`.
    public func containsAll<E: DatabaseValue>(_ elements: [E]) -> QueryCondition where V == [E] {
        QueryCondition(sql: "\(arrayColumn(of: E.self)) @> ?", parameters: [convertToPostgresData(elements)])
    }

    /// `column && elements`: the array column shares at least one element with `elements`.
    public func overlaps<E: DatabaseValue>(_ elements: [E]) -> QueryCondition where V == [E] {
        QueryCondition(sql: "\(arrayColumn(of: E.self)) && ?", parameters: [convertToPostgresData(elements)])
    }

    /// The nullable form of `contains(_:)`. A NULL array contains nothing.
    public func contains<E: DatabaseValue>(_ element: E) -> QueryCondition where V == [E]? {
        QueryCondition(sql: "? = ANY(\(qualifiedName))", parameters: [convertToPostgresData(element)])
    }

    /// The nullable form of `containsAll(_:)`.
    public func containsAll<E: DatabaseValue>(_ elements: [E]) -> QueryCondition where V == [E]? {
        QueryCondition(sql: "\(arrayColumn(of: E.self)) @> ?", parameters: [convertToPostgresData(elements)])
    }

    /// The nullable form of `overlaps(_:)`.
    public func overlaps<E: DatabaseValue>(_ elements: [E]) -> QueryCondition where V == [E]? {
        QueryCondition(sql: "\(arrayColumn(of: E.self)) && ?", parameters: [convertToPostgresData(elements)])
    }

    /// The column cast to the type of a bound `[E]`, as `@>` and `&&` need equal array types:
    /// `[Int]` binds `bigint[]`, so an `integer[]` column would not match. The cast is free when
    /// the types already match, which also keeps a GIN index on the column usable.
    private func arrayColumn<E: DatabaseValue>(of element: E.Type) -> String {
        E.postgresType.arrayTypeName.map { "\(qualifiedName)::\($0)" } ?? qualifiedName
    }
}

extension QueryField {
    public func isNull() -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) IS NULL")
    }

    public func isNotNull() -> QueryCondition {
        QueryCondition(sql: "\(qualifiedName) IS NOT NULL")
    }
}


// MARK: - Logical Operators

public func && (lhs: QueryCondition, rhs: QueryCondition) -> QueryCondition {
    QueryCondition(
        sql: "(\(lhs.sql)) AND (\(rhs.sql))",
        parameters: lhs.parameters + rhs.parameters,
        referencedTables: lhs.referencedTables.union(rhs.referencedTables)
    )
}

public func || (lhs: QueryCondition, rhs: QueryCondition) -> QueryCondition {
    QueryCondition(
        sql: "(\(lhs.sql)) OR (\(rhs.sql))",
        parameters: lhs.parameters + rhs.parameters,
        referencedTables: lhs.referencedTables.union(rhs.referencedTables)
    )
}

public prefix func ! (condition: QueryCondition) -> QueryCondition {
    QueryCondition(sql: "NOT (\(condition.sql))", parameters: condition.parameters, referencedTables: condition.referencedTables)
}

// MARK: - PostgresData Conversion

func convertToPostgresData(_ value: Any) -> PostgresData {
    if let v = value as? any DatabaseValue, let data = try? v.toPostgresData() { return data }
    return PostgresData(string: "\(value)")
}

// MARK: - Supporting Types

internal struct OrderByClause: Sendable {
    let field: String
    let direction: OrderDirection
    var parameters: [PostgresData] = []
}

internal struct JoinTableReference: Hashable, Sendable {
    let identifier: String
    let table: String
}

internal struct JoinClause: Sendable {
    let type: JoinType
    let table: String
    let alias: String?
    let softDeleteColumn: String?
    let condition: String
    let parameters: [PostgresData]
    let referencedTables: Set<JoinTableReference>
    /// The rows of a lateral join, which `parameters` binds before the condition's.
    var source: QuerySource?

    var identifier: String { alias ?? table }

    init(type: JoinType, table: String, alias: String? = nil, softDeleteColumn: String?, condition: String, parameters: [PostgresData], referencedTables: Set<JoinTableReference> = [], source: QuerySource? = nil) {
        self.type = type
        self.table = table
        self.alias = alias
        self.softDeleteColumn = softDeleteColumn
        self.condition = condition
        self.parameters = parameters
        self.referencedTables = referencedTables
        self.source = source
    }
}

internal enum JoinType: Sendable {
    case inner, left, right, full

    var sql: String {
        switch self {
        case .inner: return "INNER JOIN"
        case .left: return "LEFT JOIN"
        case .right: return "RIGHT JOIN"
        case .full: return "FULL OUTER JOIN"
        }
    }
}

// MARK: - Join Builders

@dynamicMemberLookup
public struct JoinBuilder<T: Schema, U: Schema>: Sendable {
    public init() { self.rightTableName = U.tableName }

    private let rightTableName: String

    internal init(rightTableName: String) { self.rightTableName = rightTableName }

    public var left: JoinQueryField<T> { JoinQueryField<T>(tableName: T.tableName) }
    public var right: JoinQueryField<U> { JoinQueryField<U>(tableName: rightTableName) }

    /// Refer to a table already present in the query while building another join.
    public func table<Model: Schema>(_ type: Model.Type, as alias: String) -> JoinQueryField<Model> {
        JoinQueryField<Model>(tableName: alias)
    }

    public subscript<V>(dynamicMember keyPath: KeyPath<T, V>) -> JoinField<V> {
        JoinField<V>(tableName: T.tableName, fieldName: T.column(for: keyPath), schemaTable: T.tableName)
    }
}

public struct ThroughJoinBuilder<T: Schema, U: Schema, Junction: Schema>: Sendable {
    public init() {}

    public var main: JoinQueryField<T> { JoinQueryField<T>(tableName: T.tableName) }
    public var junction: JoinQueryField<Junction> { JoinQueryField<Junction>(tableName: Junction.tableName) }
    public var target: JoinQueryField<U> { JoinQueryField<U>(tableName: U.tableName) }
}

@dynamicMemberLookup
public struct JoinQueryField<T: Schema>: Sendable {
    let tableName: String

    init(tableName: String) {
        self.tableName = tableName
    }

    public subscript<V>(dynamicMember keyPath: KeyPath<T, V>) -> JoinField<V> {
        JoinField<V>(tableName: tableName, fieldName: T.column(for: keyPath), schemaTable: T.tableName)
    }
}

public struct JoinField<V>: Sendable {
    let tableName: String
    let fieldName: String
    let schemaTable: String

    init(tableName: String, fieldName: String, schemaTable: String) {
        self.tableName = tableName
        self.fieldName = fieldName
        self.schemaTable = schemaTable
    }

    internal var tableReference: JoinTableReference {
        JoinTableReference(identifier: tableName, table: schemaTable)
    }

    /// Fully-qualified, quoted identifier: `"table"."column"`
    var qualifiedName: String {
        "\(tableName.quoted).\(fieldName.quoted)"
    }
}

// MARK: - JoinField Operators

extension JoinField where V: Equatable {
    public static func == (lhs: JoinField<V>, rhs: JoinField<V>) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) = \(rhs.qualifiedName)", referencedTables: [lhs.tableReference, rhs.tableReference])
    }

    public static func == (lhs: JoinField<V>, rhs: V) -> QueryCondition {
        equality(lhs.qualifiedName, rhs, negated: false, referencedTables: [lhs.tableReference])
    }

    public static func != (lhs: JoinField<V>, rhs: JoinField<V>) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) != \(rhs.qualifiedName)", referencedTables: [lhs.tableReference, rhs.tableReference])
    }
}

extension JoinField where V: Comparable {
    public static func > (lhs: JoinField<V>, rhs: JoinField<V>) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) > \(rhs.qualifiedName)", referencedTables: [lhs.tableReference, rhs.tableReference])
    }

    public static func < (lhs: JoinField<V>, rhs: JoinField<V>) -> QueryCondition {
        QueryCondition(sql: "\(lhs.qualifiedName) < \(rhs.qualifiedName)", referencedTables: [lhs.tableReference, rhs.tableReference])
    }
}

/// SQL permits comparing a nullable foreign key with a nonnullable primary key.
public func == <Value: Equatable>(lhs: JoinField<Value?>, rhs: JoinField<Value>) -> QueryCondition {
    QueryCondition(sql: "\(lhs.qualifiedName) = \(rhs.qualifiedName)", referencedTables: [lhs.tableReference, rhs.tableReference])
}

public func == <Value: Equatable>(lhs: JoinField<Value>, rhs: JoinField<Value?>) -> QueryCondition {
    QueryCondition(sql: "\(lhs.qualifiedName) = \(rhs.qualifiedName)", referencedTables: [lhs.tableReference, rhs.tableReference])
}

// MARK: - KeyPath Field Name Extraction

internal func extractFieldName<T: Schema, V>(from keyPath: KeyPath<T, V>, schema: T.Type) -> String {
    if let name = T._keyPathToColumn[keyPath] { return name }
    let keyPathString = "\(keyPath)"
    return keyPathString.components(separatedBy: ".").last ?? keyPathString
}

extension PostgresDataType {
    /// The SQL type a sum is cast back to, so that it decodes as the column's Swift type.
    /// PostgreSQL widens sums (`SUM` of `bigint` is `numeric`); the cast raises an error
    /// on overflow rather than wrapping. `nil` keeps PostgreSQL's result type.
    fileprivate var aggregateCastName: String? {
        switch self {
        case .int2: "SMALLINT"
        case .int4: "INTEGER"
        case .int8: "BIGINT"
        case .float4: "REAL"
        case .float8: "DOUBLE PRECISION"
        default: nil
        }
    }
}
