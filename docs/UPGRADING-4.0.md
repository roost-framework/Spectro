# Upgrading to Spectro 4.0

Spectro 4.0 fixes what a review of 3.0 found. Most fixes are in places where 3.x returned a wrong result without an error, so 4.0 changes behaviour your code may have come to rely on, and breaks source in a few places. This guide lists every such change; the [release notes](../CHANGELOG.md) mark the same entries with **Changed**.

Update your Swift package dependency to `from: "4.0.0"` and any Mint pin to `roost-framework/Spectro@4.0.0`. Check the installed CLI with `spectro --version`. The library requires Swift 6.1 or later. If updating from 2.x, follow the [3.0 upgrade guide](UPGRADING-3.0.md) first.

The changes most likely to need an edit are the first four sections: dependencies, transactions, aggregates, and `@BelongsTo` keys.

## Dependencies and the connection pool

Spectro now pools connections with PostgresNIO's `PostgresClient`. It no longer depends on postgres-kit, sql-kit, or async-kit, and requires postgres-nio 1.31.0.

If one of your targets has `import PostgresKit` and relied on Spectro to bring that package in, it no longer builds. Import `PostgresNIO`, which declares `PostgresData` and the other types a `DatabaseValue` conformance uses, and list the product in that target's dependencies:

```swift
// 3.x
import PostgresKit

// 4.0
import PostgresNIO
```

`DatabaseConfiguration` keeps every initializer label. The pool opens up to `maxConnectionsPerEventLoop × numberOfThreads` connections, the same total as before, but `numberOfThreads` no longer starts threads: the connections live on PostgresNIO's shared event loops. Idle connections close after 60 seconds.

Waiting for a connection changed in three ways:

- The wait is bounded by a new option, `connectionAcquireTimeout`, 10 seconds by default as with the old pool. Pass `nil` for no limit. The limit covers only the wait, never the work done on the connection.
- When it expires, the operation throws `SpectroError.connectionPoolExhausted`. In 3.x that case was never thrown, and a pool timeout surfaced as `queryExecutionFailed`. From 4.1.0, a wait that runs out because the server cannot be reached throws `SpectroError.connectionFailed` with the reason, after one second when the pool has no connection yet; in 4.0.0 that case also threw `connectionPoolExhausted`.
- A waiting task that is cancelled throws `CancellationError`, not a `SpectroError`, and so does a statement started from a task that is already cancelled; in 3.x the statement ran.

```swift
let configuration = DatabaseConfiguration(
    username: "postgres",
    password: "postgres",
    database: "myapp",
    connectionAcquireTimeout: .seconds(30)
)
```

`shutdown()` waits for operations in flight and no longer blocks a thread. `syncShutdown()` returns without waiting, so statements still running fail.

## Transactions

### Statements through the outer repository join the transaction

In 3.x, a statement issued inside a `transaction` closure through the repository the transaction was started from ran on a second connection, outside the transaction. In 4.0 it joins the transaction, as a `Repo` call inside `Repo.transaction` does in Ecto. This applies to every repository of the same `Spectro` instance, to lazy relationship loads, and to child tasks and `Task { }` started in the closure.

Code that relied on the old behaviour to write something that survives a rollback, such as an audit record, must now say so with `Task.detached`:

```swift
// 3.x: the audit entry was written on another connection and stayed if the transaction rolled back
try await spectro.transaction { tx in
    _ = try await tx.insert(order)
    _ = try await spectro.insert(entry)
}

// 4.0: spectro.insert would join the transaction; detach to keep it outside
try await spectro.transaction { tx in
    _ = try await tx.insert(order)
    try await Task.detached { _ = try await spectro.insert(entry) }.value
}
```

A detached statement needs a second connection, so on a pool of one it waits for `connectionAcquireTimeout` and then throws `connectionPoolExhausted`.

A statement from a `Task { }` that outlives the transaction throws `SpectroError.noActiveTransaction`. Await such tasks before the closure returns.

### A nested transaction is a savepoint

A `transaction` started inside another one is now a savepoint of the outer transaction, whichever repository starts it. It commits with the outer transaction, or rolls back alone and throws `transactionFailed`, leaving the outer one usable. Its `isolation` argument is ignored: the outer transaction's level applies.

In 3.x, a nested `transaction` through the outer repository opened a second, independent transaction, and one through the transaction's own repository threw `SpectroError.transactionAlreadyStarted`. That case is no longer thrown; it stays in the enum, so exhaustive switches keep compiling.

### Cancellation rolls back

Cancelling the task that runs `transaction` rolls the transaction back and throws `transactionFailed` wrapping `CancellationError`. In 3.x the closure kept running and the transaction committed.

## Aggregates return the column's type

`sum`, `min`, and `max` return the column's type; they returned `Double?` whatever the column, which rounded sums above 2^53 and decimal sums. `avg` returns `Decimal?` for a `Decimal` column and `Double?` for any other.

Code that names `Double?` for a column of another type fails to compile with `no exact matches in call to instance method 'sum'`:

```swift
// 3.x
let total: Double? = try await repo.query(OrderLine.self).sum { $0.quantity }   // an Int column

// 4.0
let total: Int? = try await repo.query(OrderLine.self).sum { $0.quantity }
let mean: Double? = try await repo.query(OrderLine.self).avg { $0.quantity }    // unchanged
```

A sum too large for its type now makes PostgreSQL raise an error, such as `bigint out of range`; it no longer rounds. `min` and `max` also accept any `Comparable` column, such as dates and strings.

The grouped aggregates, `groupedSum` and its siblings, are unchanged and still return `Double` values.

## `@BelongsTo` finds its key by the relationship's name

Without `foreignKey:`, a `@BelongsTo` now looks for its key under the property's name plus `Id` in every path, as Ecto's `belongs_to` does. In 3.x the lazy loader used that rule, but preloads used the related type's name plus `Id`.

A relationship whose property is not named after its type, and whose key is, must declare the key:

```swift
// 3.x: preloads found userId through the type's name
@ForeignKey var userId: UUID
@BelongsTo var owner: User?

// 4.0: the convention is ownerId; name the @ForeignKey property
@ForeignKey var userId: UUID
@BelongsTo(foreignKey: "userId") var owner: User?
```

Without the declaration, a preload throws a `relationshipError` that names the relationship, the key it looked for, and the fix. In 3.x a belongs-to preload whose key did not exist left the relationship unloaded without an error.

`@BelongsTo(foreignKey:)` takes the name of the `@ForeignKey` property. `@Schema` warns at compile time when that property does not exist, because the relationship then gets no lazy loader.

## Other relationship changes

- `preload` and `castAssoc` use the `foreignKey` declared on `@HasMany`, `@HasOne`, and `@BelongsTo`. In 3.x they ignored it and used the naming convention. An argument at the call still wins. This only changes results for a relationship that declared a key and was nevertheless loaded through the convention.
- The lazy loaders of `@HasMany` and `@HasOne` accept `foreignKey:` as a property name or as a column, as preloads do. In 3.x they used the string as the column, so `foreignKey: "authorId"` queried a column named `authorId`.
- Reading a relationship that was never loaded still returns `[]` or `nil` in release builds, and now logs an error under the `Spectro` label. Debug builds assert, as before.
- A preload through an executor that is neither a repository's nor a transaction's throws `invalidQuery`; it returned the records without their relationships.

## Queries

### Comparing with `nil`

`$0.deletedAt == nil` and `!= nil` on an optional field now compare with `IS NULL` and `IS NOT NULL`. In 3.x they bound NULL to `=`, which matches no row. No edit is needed, but a query written this way now returns rows where it returned none. `isNull()` and `isNotNull()` are unchanged.

### Grouped queries

`groupBy` and `having` were applied only by the grouped aggregates and ignored everywhere else. They are now part of the query wherever it runs:

- `all()`, `exists()`, unions, and the other compositions keep the grouping. PostgreSQL rejects a selection the grouping does not allow.
- `count()` of a grouped query returns the number of groups; it returned the number of rows. Use `groupedCount()` for a count per group.
- `sum`, `avg`, `min`, and `max` of a grouped query throw `invalidQuery`, which names the grouped function to use, such as `groupedSum()`.

`updateAll` and `deleteAll` still ignore grouping, as documented.

## Schemas

`@Schema` and `@EmbeddedSchema` now work on `public` and `package` structs: the generated members take the struct's access level. Generated members of an internal struct that were `public` in 3.x are now internal, which no code outside the module could observe.

The macro derives JSON keys and convention foreign keys with the same snake case as the runtime. Only names with consecutive capitals change:

| Property or type | 3.x | 4.0 |
|---|---|---|
| JSON key of `userID` | `user_i_d` | `user_id` |
| JSON key of `URLString` | `u_r_l_string` | `urlstring` |
| Lazy-loader foreign key for `HTTPLog` | `h_t_t_p_log_id` | `h_ttplog_id` |

Column names did not change; clients that read the encoded JSON of such a schema must use the new keys. For a type whose name starts with an acronym, declare `foreignKey:` on the relationship.

## Changesets

### What an insert writes

A changeset insert wrote only its changes. For each field the changes leave out, it now also writes:

- the default written in the property's declaration, such as `"draft"` for `@Column var status: String = "draft"`;
- the current time in `@Timestamp` properties named `insertedAt`, `createdAt`, or `updatedAt`, like Ecto's `timestamps()`.

A changeset update, and `update(_:id:changes:)`, that changes something also sets `updatedAt`. A value in the changes always wins.

```swift
@Schema("articles")
struct Article {
    @ID var id: UUID
    @Column var title: String
    @Column var status: String = "draft"
    @Timestamp var insertedAt: Date
    @Timestamp var updatedAt: Date
}

let changeset = Changeset<Article>.cast(nil, params: ["title": "Hello"], permitted: ["title"])
let article = try await repo.insert(changeset)
// 3.x wrote "title" only: status and the timestamps came from the columns' database defaults
// 4.0 writes "title", "status", "inserted_at", and "updated_at"
```

Check two things. Where a column's database default differs from the default written in Swift, the Swift one now applies. Where an application set `updatedAt` itself on every update, that code is now redundant but harmless.

Properties without a written default, properties whose written default is `nil`, and the primary key are still left to the database. `insert(_:)` of a record, `insertAll`, `upsert`, and `updateAll` are unchanged: they write the values they are given.

A changeset insert with no changes now succeeds when there are defaults or timestamps to write; it threw `invalidSchema`.

### Validations

- `validateInclusion` and `validateExclusion` by field name compare values with their types. In 3.x they compared descriptions, so `1` matched `"1"` and an enum matched its raw string. Pass values of the field's type, or use the key path form:

```swift
// 3.x: matched, because "admin" is the description of Role.admin
changeset.validateInclusion("role", in: ["admin", "member"])

// 4.0
changeset.validateInclusion(\.role, in: [.admin, .member])
```

- `validateFormat` with a pattern that is not a valid regular expression fails the validation and logs the pattern; it passed.
- `validateNumber` compares `Decimal` values exactly; it converted them to `Double`.
- `validateUniqueness` checks the column of a `@Column("name")` field; it used the conventional column name.

### Permitted fields

Permitting a name that is not a property of the schema is now an error: `applyChanges()`, `applyToInstance()`, and inserting or updating the changeset throw `SpectroError.invalidField`. In 3.x the name was dropped, which hid typos. Unknown keys in the params are still ignored.

## Migrations and the CLI

- A `.sql` file in a migration directory whose name is not `<unix_epoch_seconds>_<name>.sql` now fails `up`, `down`, `status`, and `plan` with an error naming the file. In 3.x it was skipped, so a migration could silently never run. Rename the file, or move files that are not migrations out of the directory.
- `spectro database drop` without a terminal and without `--force` exits with a non-zero status and says to pass `--force`. It printed "Drop cancelled" and exited 0, so a script could not tell that nothing was dropped. Scripts must pass `--force`.
- `SpectroMigrations` now builds when Spectro is a dependency with `traits: []`. `MigrationCommand` exists only with the `Migrations` trait, which is on by default.
- Migration SQL is split only at semicolons outside parentheses and outside `BEGIN ATOMIC ... END` bodies, so SQL-standard function bodies and rules with several actions run whole. No edit is needed.

## Logging

The query logger records an error's redacted description and its SQLSTATE under the `sqlstate` key. It recorded the debug form, which could include the query and its bound values. Printing, interpolating, or dumping a `DatabaseConfiguration` hides its password.
