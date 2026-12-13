# Changelog

## Unreleased

- Changeset validation sees declared Swift defaults, including the same dynamic
  default later written on insert. Presence errors no longer stack with format,
  length, membership or custom checks on blank text.
- `@Column(required: true)` lets an optional enum start unset. Changeset and
  record writes reject a missing value. Keep `NOT NULL` in the migration.

## 4.2.0 — 2026-12-13

- `Changeset.scoped(_:to:)` binds the owner on insert and checks it on
  update, including empty edits, prepared changes and optimistic locking.
- Grouped queries and queries with `HAVING` reject `updateAll` and `deleteAll` before writing.
- Nested transactions and savepoints reserve their connection through both repository handles. Transactions report an error when PostgreSQL rolls back at commit, and multi-batch `insertAll` rolls back all batches together.
- Batches of composed queries preserve repeated rows. Reading SQL NULL into a required field raises a decoding error. Direct relationship loaders accept the foreign key's Swift name or declared column.
- `groupedSum(as:)` returns a sum in the column's Swift numeric type. String substring helpers match literal text, including SQL wildcard characters. `first()` respects a zero limit on models, projections, joins, and preloads.

### Upgrade

- Code catching `validationError` directly from `repo.insert(changeset)` or `repo.update(changeset)` should read `SpectroError.fieldErrors` instead. Invalid writes throw `changesetFailed`, which retains the underlying validation diagnostic and every field's messages, including those added by `prepareChanges`. Direct calls to `applyChanges()` and `applyToInstance()` still throw `validationError`.

## 4.1.1 — 2026-12-12

### Fixed

- A trusted SQL expression in a migration, such as `.default(.sql("NOW()"))`, a check or a partial index predicate, is followed by a line break only when it contains `--`, which the line break keeps from commenting out the comma or parenthesis after it. Every expression was followed by one, so the SQL that `plan` prints broke lines after each `DEFAULT` and put the comma on the next line.

## 4.1.0 — 2026-12-10

### Added

- `MigrationRunner.runMigrations(onEvent:)` and `runRollback(steps:onEvent:)` report a `MigrationEvent` when each migration starts and when it commits, and return a `MigrationOutcome`, with its ID, direction, and duration, for each migration run; the list is empty when there was nothing to do. A failed run throws as before, after reporting the migrations that committed. `runMigrations()` and `runRollback(steps:)` are unchanged.
- The migration executable's `up` and `down` print each migration as it commits, with its duration, then a summary, or say that there was nothing to do; they printed only "Migrations applied." or "Rollback complete.". `status` prints aligned columns under an `ID  STATUS` header instead of tab-separated lines.
- `--format json` on the executable's `up`, `down`, and `status`, or `SPECTRO_MIGRATION_FORMAT=json` when the option is absent, writes JSON Lines for other programs: a `begin` line, then `started` and `finished` lines, or a `migration` line per ID for `status`, then a `summary` when the run succeeded. `MigrationStreamLine` in `SpectroCommon` encodes and decodes them; [the guide](docs/MIGRATIONS.md#machine-readable-output) documents protocol 1.
- With the rich terminal and standard output on a terminal, `spectro migrate up`, `down`, and `status` in a Swift project draw the executable's JSON stream as the SQL-file commands look: a spinner per migration, a summary, and a status table. Output that is not the stream, as from an executable built against an older Spectro, passes through unchanged.

### Changed

- A statement that cannot get a connection because the server cannot be reached with the configuration throws `SpectroError.connectionFailed` with the reason, such as `database "app_dev" does not exist`, a refused password, or the network error, and its description says it. Since 4.0.0 such a statement waited the whole `connectionAcquireTimeout` and threw `connectionPoolExhausted`, which did not say why. Until the pool has handed out its first connection the reason is found after one second, so a wrong host, database, or password fails then and not after 10 seconds. `connectionPoolExhausted` now means that the server answers and the pool stayed busy.
- `spectro migrate` in a Swift project builds the executable with `swift build`, hiding SwiftPM's output unless the build fails, then runs it directly instead of through `swift run`, which printed SwiftPM's build progress before every command. A build that takes more than two seconds shows `Building <product>` on standard error; a failed build prints SwiftPM's output, compiler errors included, and exits with its status.

## 4.0.0 — 2026-12-09

Spectro 4.0 fixes what a review of 3.0.0 found: places where the library returned a wrong result without an error where Ecto raises, and the connection pool, now PostgresNIO's `PostgresClient`. Entries marked **Changed** alter behaviour or break source; the [4.0 upgrade guide](docs/UPGRADING-4.0.md) covers each of them.

### Fixed

- `==` and `!=` with `nil` on an optional field compare with `IS NULL` and `IS NOT NULL`, as Ecto's `is_nil`; they bound NULL and matched no row.
- **Changed:** `all()` and composed queries keep `groupBy` and `having`, which were ignored outside grouped aggregates. `count()` of a grouped query counts its groups; `sum`, `avg`, `min`, and `max` of one throw `invalidQuery`.
- **Changed:** `PreloadQuery.all()` throws `invalidQuery` for an executor that is not a repository's or a transaction's; it returned records without their relations.
- `@Schema` and `@EmbeddedSchema` work on `public` and `package` structs: generated members take the struct's access level. Before, a public schema did not compile.
- **Changed:** the macro derives JSON keys and convention foreign keys with the runtime's snake case, so `userID` is `user_id`, not `user_i_d`. Only names with consecutive capitals change: `URLString` becomes `urlstring`, and `HTTPLog`'s foreign key becomes `h_ttplog_id`.
- **Changed:** cancelling the task that runs `transaction` rolls the transaction back and throws `transactionFailed` wrapping `CancellationError`; the closure kept running and committed. A failed ROLLBACK closes the connection instead of returning it to the pool.
- The query logger records the redacted error description and its SQLSTATE under `sqlstate`, not the debug form, which could include the query and its bound values.
- Printing, interpolating, or dumping a `DatabaseConfiguration` hides its password.
- **Changed:** Spectro pools connections with PostgresNIO's `PostgresClient` and no longer depends on postgres-kit, sql-kit, or async-kit; it requires postgres-nio 1.31.0. The pool opens up to `maxConnectionsPerEventLoop × numberOfThreads` connections on PostgresNIO's shared event loops and closes those idle for 60 seconds; `numberOfThreads` no longer starts threads.
- **Changed:** a statement, transaction, sandbox, or migration session waits at most `DatabaseConfiguration.connectionAcquireTimeout` for a pooled connection, 10 seconds by default as with the old pool, then throws `SpectroError.connectionPoolExhausted`, which was never thrown before; pass `nil` to wait without a limit. The limit covers only the wait, never the work on the connection. A waiting task that is cancelled throws `CancellationError`.
- `shutdown()` waits for operations in flight, then closes the pool without blocking a thread; `syncShutdown()` closes it without waiting.
- **Changed:** `preload` and `castAssoc` use the `foreignKey` declared on `@HasMany`, `@HasOne`, and `@BelongsTo`; they used the naming convention. An argument at the call still wins.
- `@Schema` warns when a `@BelongsTo` has no matching `@ForeignKey` property; it silently got no lazy loader and read as `nil`.
- Reading a relationship that was never loaded logs an error in release builds; it returned an empty value with no trace.
- `validateUniqueness` checks a `@Column("name")` field's own column.
- **Changed:** `validateFormat` fails when the pattern is invalid; it passed.
- **Changed:** `validateNumber` compares `Decimal` values exactly, not as `Double`.
- **Changed:** `validateInclusion` and `validateExclusion` by field name compare values with their types: `1` no longer matches `"1"`, nor an enum its raw string.
- **Changed:** permitting a field the schema lacks makes `applyChanges()`, `applyToInstance()`, insert and update throw `invalidField`; it was dropped.
- Migration SQL is split only at semicolons outside parentheses and outside `BEGIN ATOMIC ... END` function and procedure bodies. A body or a rule with several actions, such as `DO ALSO (INSERT ...; UPDATE ...)`, was cut at its first semicolon and rejected or run in halves.
- `SpectroMigrations` builds when Spectro is a dependency with `traits: []`; `MigrationCommand` exists only with the `Migrations` trait.
- **Changed:** a `.sql` file in a migration directory not named `<unix_epoch_seconds>_<name>.sql` fails with an error naming the file, instead of being silently skipped.
- **Changed:** `spectro database drop` without a terminal and without `--force` exits non-zero and says to pass `--force`; it printed "Drop cancelled" and exited 0, or crashed in the rich-terminal build.
- `Tests/setup_test_db.sh` creates the database when `~/.psqlrc` turns `\timing` on.
- **Changed:** a changeset insert writes the default written in a property's declaration, such as `"draft"` for `@Column var status: String = "draft"`, when the changes leave it out; it was left to the database default, or failed on a NOT NULL column. Properties without a written default, or with a written `nil`, are still left to the database, and the placeholders of the generated `init()` are never written. `@Schema` generates `_fieldsWithWrittenDefaults`, a new `Schema` requirement whose default, for schemas written by hand, is empty.
- **Changed:** like Ecto's `timestamps()`, a changeset insert sets `@Timestamp` properties named `insertedAt`, `createdAt`, and `updatedAt` to the current time, one reading for all, and a changeset update, or `update(_:id:changes:)`, that changes something sets `updatedAt`, including one that only increments an `optimisticLock` version. A value in the changes wins. These were never set. Inserting a record, `insertAll`, `upsert`, `updateAll`, and soft deletes are unchanged.
- **Changed:** a changeset insert with no changes throws `invalidSchema` only when there are no defaults or timestamps to write either.
- **Changed:** `@BelongsTo` without `foreignKey:` finds its key by the relationship's name plus `Id` in preloads and in `load(from:relatedType:using:)`, matching the lazy loader and Ecto; preloads used the related type's name. A key named after the related type must now be declared, as in `@BelongsTo(foreignKey: "userId") var owner: User?`.
- A belongs-to preload whose key does not exist throws an error naming the relationship, the key, and the column; it left the relationship unloaded.
- The lazy loaders of `@HasMany` and `@HasOne` take `foreignKey:` as a property name or a column, as preloads do; they used a property name as the column.
- **Changed:** `sum`, `min`, and `max` return the column's type instead of `Double?`, and `avg` returns `Decimal?` for a `Decimal` column. Sums above 2^53 and decimal sums were rounded; a sum too large for its type now throws.
- **Changed:** statements through any repository of the same `Spectro` instance inside `transaction`, including lazy relationship loads, child tasks, and `Task { }`, join the transaction, as in Ecto; they ran on another connection, outside it. Use `Task.detached` to run outside it.
- **Changed:** a nested `transaction`, through the outer or the transaction's repository, is a savepoint: it commits with the outer transaction, or rolls back alone and throws `transactionFailed`. It opened a second transaction through the outer repository, and threw `transactionAlreadyStarted`, which is no longer thrown, through the transaction's.
- A statement from a `Task { }` after its transaction ended throws `noActiveTransaction`.

### Added

- A `LICENSE` file (MIT), `docs/UPGRADING-3.0.md`, `docs/UPGRADING-4.0.md`, and macro expansion tests (`SpectroMacrosTests`).
- `min` and `max` work on any `Comparable` column, such as dates and strings, and on optional columns.

## 3.0.0 — 2026-10-22

Spectro 3.0 closes most of the gap with Ecto for PostgreSQL. Upgrading from 2.x: give `@Column` properties a `DatabaseValue` type; properties of other types were silently neither stored nor decoded. Add `staleRecord` to exhaustive switches over `SpectroError`, `custom` to those over `FieldType`, and the new column types to those over `MigrationColumnType`. Call `SchemaMapper.extractData` with `try`. A non-NULL value a field cannot decode, such as an unknown enum label, now throws `SpectroError.resultDecodingFailed` instead of leaving the field's default.

- Add `orderBy(sql:_:)` to `Query` and `TupleQuery`, to sort by an `SQLFragment`. Fragment and field sorts keep call order, and the fragment's parameters bind after the filters'. `count()`, aggregates, and direct bulk writes drop the ordering with its parameters.
- Add `Repo.executeRawQuery(_:)`, like Ecto's `Repo.query`, to run a statement written as an `SQLFragment`, with its placeholders numbered.
- Add `Query.distinct()` and `Query.distinct(_:)` for `DISTINCT` and `DISTINCT ON`, and `TupleQuery.distinct()`. DISTINCT ON columns the ordering does not start with are sorted first, as Ecto does. `count()` and aggregates count each distinct row once.
- Add subqueries: `in(_:)` and `notIn(_:)` take a single-column `TupleQuery`, and `QueryCondition.exists(_:)` takes a `Query`, correlated through the outer query's fields. Add `Query.exists()`, like Ecto's `Repo.exists?`.
- Compare columns with columns: `==`, `!=`, `<`, `<=`, `>`, and `>=` between `QueryField`s; `==` and `!=` also compare a nullable column with a nonnullable one.
- Add `union`, `unionAll`, `intersect`, `intersectAll`, `except`, and `exceptAll`. Each query keeps its filters, joins, ordering, and limit; clauses added to the result apply to the combined rows. Queries with a row lock or `selectFields` throw `invalidQuery`.
- Add `Query.recursive(_:)`, a `WITH RECURSIVE` query that follows rows from the query's rows, such as a tree's descendants or ancestors. It skips soft-deleted rows and ends on cycles.
- Select SQL expressions with `QueryBuilder.expression(_:as:)`, such as aggregates and window functions, alongside columns: `select` takes any `Selection`, a `QueryField` of a `DatabaseValue` type or an `SQLExpression`. A projection of a query with `groupBy` and `having` is now grouped, one result per group, and its `count()` counts the groups; the grouping was ignored.
- Declare nullable foreign keys with `@ForeignKey var editorId: UUID?`. `ForeignKey` now takes a `ForeignKeyValue`: a `PrimaryKeyType`, or an `Optional` of one. A nil key stores NULL and preloads no record.
- Add `Changeset.castAssoc` for has-many and has-one relationships, like Ecto's `cast_assoc`. Nested params become changesets of the loaded or new related records, which inserting or updating the changeset writes with their foreign key in one transaction, returning the record with the relationship loaded. Related errors join as `"posts[1].title"`, and `OnReplace` decides what happens to loaded records the params leave out; has-one params carrying another key replace the loaded record. Inside a caller's transaction, the writes run in a savepoint, and errors keep their type, such as `staleRecord`, instead of `transactionFailed`. `Changeset.errors` has an internal setter instead of a private one.
- Cast many-to-many relationships with `castAssoc`: it writes the related records and inserts their missing join rows, and `onReplace: .delete` deletes only the join rows of the records left out, as in Ecto. A relationship of another kind gets the error "is not a has-many or many-to-many relationship".
- Add `Changeset.putAssoc` for has-many, has-one, and many-to-many relationships, like Ecto's `put_assoc`. It sets a relationship to records already stored, inserting the missing join rows or setting the foreign key of records that belong elsewhere, or to changesets, which insert or update related records in the same transaction. A join row that exists is not inserted again. A later `castAssoc` or `putAssoc` of the same relationship replaces an earlier one, with its errors, as in Ecto.
- Select five or more columns and expressions: `select` takes a closure returning any number of `Selection`s and returns Swift tuples, such as `(UUID, String, String, Int, Bool)`. Selections of one to four columns still return values and `Tuple2` to `Tuple4`.
- Add `Query.joinLateral(as:_:)` and `leftJoinLateral(as:_:)` for `JOIN LATERAL`, like Ecto's lateral joins: the rows a subquery selects for each row, such as each author's latest posts. The subquery refers to the row through the closure's builder; decode the joined rows with `executeJoin(with:as:)`. The subquery keeps its own soft-delete filter, and cannot lock rows.
- Add `Query.qualify(_:)`, which keeps the rows for which a condition that may use window functions holds, as SQL's `QUALIFY` does, such as the top posts of each author. The window functions see the rows left by the query's distinct, limit, and offset; clauses added after it apply to the remaining rows.
- Add `@EmbeddedSchema`, like Ecto's `embedded_schema`: a schema without a table, which may omit `@ID`, conforming to `JSONBValue` and stored in a `jsonb` column of another schema, or a list of them in a `jsonb[]` column. Properties are stored under their column names, with `nil` as null, and a missing key keeps the property's default. `cast` accepts only values of the type for such a field. On its own, an embedded schema validates input without a table, such as a form.
- Add `Changeset.castEmbed` and `putEmbed` for an optional, a nonoptional, and a list of embedded schemas, like Ecto's `cast_embed` and `put_embed`. `castEmbed` reads the field's nested params from the params given to `cast`, now kept as `Changeset.params`: without them, the field is left as it is, and `nil` or `NSNull` removes an optional value. The values are changes of the field, written with the record, and their errors join as `"address.city"` and `"phones[1].number"`. In a list, params carrying the primary key of one of the record's values update it, others add values, and the values left out are removed. A later cast or put of the field replaces an earlier one, with its errors.
- The `@Schema` macro extends a type nested in another one, and skips conformances the type already declares, such as `Encodable`. Both failed to compile.
- `Changeset.applyToInstance()` applies the changes to `@Schema` and `@EmbeddedSchema` types, like Ecto's `apply_action`; it returned their data unchanged. The result does not keep loaded relationships.
- Add `Changeset.prepareChanges(_:)`, like Ecto's `prepare_changes`: a function that runs in the write's transaction just before it, and is skipped for an invalid changeset.
- Name changeset fields with key paths: `cast(_:params:permitting:)`, `validateRequired(_:)`, `validateLength`, `validateFormat`, `validateNumber`, `validateCustom`, and the constraint declarations take key paths; `validateInclusion` and `validateExclusion` compare values of the field's type; `getField`, `getChange`, and `putChange` are typed; `errors(on:)` reads a field's errors.
- Add `Changeset.optimisticLock(_:)`, like Ecto's `optimistic_lock`. An update increments the integer version field and matches the row only while it holds the loaded version; otherwise it throws the new `SpectroError.staleRecord`. A version cast from params, such as a form's hidden field, wins over the loaded one, as in Ecto. Add `staleRecord` to exhaustive `SpectroError` switches.
- Extend the migration DSL. `AlterTable` removes columns, changes types, nullability, and defaults, and adds check, unique, and foreign-key constraints, each with an automatic rollback; `dropConstraint` belongs in an explicit branch. Add `RenameTable`, `CreateEnum`, `DropIndex`, and `CreateIndex.concurrently()`, and the column types `smallint`, `real`, `doublePrecision`, `date`, `timestamp`, `bytea`, `json`, `array(_:)`, and `named(_:schema:)`. Add the new cases to exhaustive `MigrationColumnType` switches.
- Run a migration outside a transaction, for `CREATE INDEX CONCURRENTLY`, like Ecto's `@disable_ddl_transaction`: set `Migration.runsInTransaction` to `false`, or start a SQL file with `-- migrate:up transaction:false`, as in dbmate. `PreparedMigration` gains `runsInTransaction`.
- Add `transaction(isolation:_:)` to `GenericDatabaseRepo`, `Spectro`, and `DatabaseConnection`, with `TransactionIsolation` levels `readCommitted`, `repeatableRead`, and `serializable`.
- Add `insertAll(_:onConflict:includePrimaryKey:)` and `insert(_:onConflict:includePrimaryKey:)` with `ConflictAction.nothing(on:)` and `.replace(on:columns:)`, like Ecto's `on_conflict`. They return the records inserted or updated.
- Add `Repo.reload(_:)` for one record or many, in one query, like Ecto's `Repo.reload`.
- Add `Query.batches(of:)`, an `AsyncSequence` of primary key batches for reading large results, like Ecto's `Repo.stream`. A row that a join repeats appears once.
- Load no parent with `loadBelongsTo` for a nil foreign key; it threw `missingRequiredField`.
- Add `DatabaseValue`, Spectro's counterpart of `Ecto.Type`. `@Column`, filters, changesets, selections, and updates accept any conforming type. Built in: `Decimal` (`numeric`), `Data` (`bytea`), arrays of conforming types (`text[]`, `uuid[]`, `integer[]`, …), `[String: Value]` dictionaries (`jsonb`), and `Optional`s of all of them. Conform a raw-value enum to store its raw value; a `String` raw value fits text, varchar, and PostgreSQL enum columns. Conform a `Codable` type to `JSONBValue` to store it as `jsonb`; dates in `jsonb` values are stored as ISO 8601 strings with milliseconds, as Ecto does. Implement `toPostgresData()`, `fromPostgresData(_:)`, and optionally `cast(_:)` for other types. `PrimaryKeyType` now refines `DatabaseValue`; existing conformances keep compiling.
- `@Column` requires a `DatabaseValue` type. Properties of other types compiled but were silently neither stored nor decoded; conform the type, or store it in a plain property.
- Add `FieldType.custom` and `FieldInfo.valueType`. Add `custom` to exhaustive switches over `FieldType`.
- Decode `String` columns of extension and user-defined types, such as `citext` and PostgreSQL enums. They decoded as missing values.
- Register `@Column` properties of type `Data`. They were neither inserted nor decoded.
- Add array filters `contains(_:)` (`= ANY`), `containsAll(_:)` (`@>`), and `overlaps(_:)` (`&&`). The latter two cast the column to the bound array type, so `[Int]` filters `integer[]` columns and `[String]` filters `varchar[]` and PostgreSQL enum arrays; the cast is free, and keeps GIN indexes usable, when the types match.
- `Decimal` holds 38 significant digits: decoding a longer `numeric` fails instead of rounding, encoding NaN throws instead of trapping in PostgresNIO, and changesets reject strings such as `"1,000"` or `"12 USD"` instead of reading their numeric prefix.
- Add `QueryCondition.fragment(_:)` and `SQLFragment`, like Ecto's `fragment`. Interpolated fields become qualified columns, interpolated values become bound parameters, and a literal `?`, such as the `jsonb` operator, stays in the SQL. Use fragments in `where` and `having`.
- Add `QueryBuilder.table(_:as:)` to filter on a joined table's columns.
- Add `Query.updateAll(_:)` and `Query.deleteAll()`, like Ecto's `update_all` and `delete_all`. They return the number of affected rows. Assignments are `set(_:)`, `set(sql:)`, `increment(by:)`, `push(_:)`, and `pull(_:)`. Joins, ordering, limits, and offsets select the affected rows. `deleteAll()` marks rows of `@SoftDelete` schemas as deleted, as `delete` does.
- Add `Query.lock(_:_:)` for `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE`, and `FOR KEY SHARE`, with `NOWAIT` or `SKIP LOCKED`. Only the queried table's rows are locked.
- Preload relationships of preloaded records, and customize the query that loads a relationship: `.preload(\.$posts) { $0.where { … }.orderBy { … }.preload(\.$comments) }`. Many-to-many preloads keep the related query's order.
- Add `Repo.preload(_:_:)` for records already fetched, in one query for all of them, also inside transactions.
- Preload belongs-to relationships through nullable foreign key columns such as `@Column var editorId: UUID?`. Accept a preload's `foreignKey:` as a property or a column name; a column name loaded no records. Match many-to-many keys of any `PrimaryKeyType`.
- Add `logger` and `onQuery` to `DatabaseConfiguration`. The logger receives a debug message for each statement with its SQL, rows, and timings, and never its bound values. `onQuery` receives a `QueryEvent` with the SQL, parameters, query time, queue time, row count, and error of each statement, including `BEGIN`, `COMMIT`, and `ROLLBACK`.
- Add `Spectro.sandbox(_:)`, like Ecto's SQL sandbox. It runs its body in a transaction that is always rolled back. Every repository of the instance, in the body and the tasks that inherit its task-local values, uses that transaction. `transaction` becomes a savepoint that holds the connection until it ends. Each statement outside a transaction runs in its own savepoint, so a failed one, such as an expected unique violation, leaves the sandbox usable. Statements from a `Task { }` that outlives the sandbox throw instead of reaching the database.
- A transaction's repository and `TransactionContext` throw `SpectroError.noActiveTransaction` once the transaction has ended. A repository captured by a task that outlived the transaction ran its statements on the released connection, outside any transaction.
- Insert a record with no inserted columns using `DEFAULT VALUES`. It trapped. `upsert` and `insertAll` without columns throw `SpectroError.invalidSchema`; they trapped or sent invalid SQL.
- Throw from inserts, upserts, and `SchemaMapper.extractData`, now `throws`, when a value cannot be encoded. The column was silently left out.
- Size `insertAll` batches to stay under PostgreSQL's 65535 parameters for tables with more than 65 columns.
- Key `SchemaRegistry` by type identity. Two schema types with the same name, such as nested types in different enclosing types, shared metadata.
- Throw `SpectroError.resultDecodingFailed` for a non-NULL value a field's type cannot decode, such as an unknown enum label or JSON of another shape. The field silently kept its default, which a later save wrote back.
- Decode models selected with `selectFields` from a subset of their columns; the other fields keep their defaults. Decoding trapped. Decoding any other result that lacks a model's column throws `SpectroError.resultDecodingFailed` instead of trapping.
- Share one implementation of CRUD between `GenericDatabaseRepo` and `TransactionRepo`.
- Report 3.0.0 from `spectro --version`, pin the Mint installation examples and the Mintfile to 3.0.0, and require 3.0.0 in the package installation examples.

[Full comparison with 2.6.0](https://github.com/roost-framework/Spectro/compare/2.6.0...3.0.0)

## 2.6.0 — 2026-10-19

- Add explicit aliases to joins and typed joined reads, including self joins and repeated tables. Select a joined occurrence with `executeJoin(with:as:)`; nullable join keys can be compared with nonnullable keys. Duplicate, invalid, and missing alias references fail before execution. Preserve the original join overloads so existing method references still compile.
- Add opt-in `Changeset.uniqueConstraint`, `foreignKeyConstraint`, and `checkConstraint` declarations. Matching database failures become `SpectroError.changesetFailed` with structured `fieldErrors`, while retaining `serverError`. Match exact database names, SQLSTATE, and the reported table; `onTable:` explicitly accepts another origin such as a partition. Undeclared failures and existing local validation behavior are unchanged.
- Add `statement()`, `explain()`, and `timedAll()` to model queries, projections, and typed joins. Inspect bound parameters separately from SQL, request plain PostgreSQL EXPLAIN, or measure one execution including decoding. These operations use the query's executor, including inside transactions.
- Qualify `Query<T>` fields with their owning table in filters, ordering, selections, grouping, and aggregates. Joined tables with overlapping column names could make these operations fail with an ambiguous-column error, including with custom column names and soft deletes. Filters and ordering also retain their owning table when a join is added later.
- Add PostgreSQL integration coverage combining custom column names, soft deletes, joined reads, aggregates, restoration, transactions, and savepoints, including restoration conflicts and rollbacks after a nested savepoint has been released.
- Highlight the 2.4.0 update/restore migration in the README.
- Report 2.6.0 from `spectro --version`, pin the Mint installation examples and the Mintfile to 2.6.0, and require 2.6.0 in the package installation examples. Add `changesetFailed` to exhaustive `SpectroError` switches when upgrading.

[Full comparison with 2.5.0](https://github.com/roost-framework/Spectro/compare/2.5.0...2.6.0)

## 2.5.0 — 2026-10-17

- Add `TransactionRepo.savepoint(_:)`. A failed statement aborts the enclosing PostgreSQL transaction, so every later statement failed with SQLSTATE 25P02. `savepoint` releases the savepoint when its body returns, and rolls back to it when the body throws, rethrowing the body's error unchanged, so the transaction stays usable. Savepoints nest. `transaction()` on a `TransactionRepo` still throws `transactionAlreadyStarted`.
- Add `SpectroError.serverError`, which returns a `DatabaseServerError` with the PostgreSQL error's SQLSTATE, message, constraint, table, column, and detail. It unwraps `transactionFailed`, `transactionAndRollbackFailed`, `queryExecutionFailed`, `invalidSql`, `migrationFailed`, and `connectionFailed`, and reads both PostgresNIO error types. It returns `nil` when the server reported no error.
- Add `Schema.column(for:)`, which returns the database column for a key path, with the snake_case convention and `@Column` and `@ForeignKey` names applied. Use it instead of `_keyPathToColumn`, which holds Swift property names.
- Fix query builders ignoring `@Column("x")` and `@ForeignKey("x")` names. Filters, ordering, selection, grouping, aggregates, and join conditions used the snake_cased property name, so with `@Column("display_name") var name`, `.where { $0.name == "a" }` queried a `name` column. Inserts and decoding already used the custom names. Every earlier release is affected.
- Correct the `TransactionRepo` documentation: `query()` runs inside transactions.
- Report 2.5.0 from `spectro --version`, pin the Mint installation examples and the Mintfile to 2.5.0, and require 2.5.0 in the package installation examples.

[Full comparison with 2.4.0](https://github.com/roost-framework/Spectro/compare/2.4.0...2.5.0)

## 2.4.0 — 2026-10-17

- Add `restore(_:id:)` to `Repo`. It clears a soft-deleted record's deletion timestamp and returns the record, returns a record that is not deleted unchanged, and throws `SpectroError.notFound` for an unknown id.
- Add `get(_:id:withDeleted:)` to `Repo`. With `withDeleted: true` it returns soft-deleted records too, like `Query.withDeleted()`. Both additions are protocol extensions, so custom `Repo` conformances keep compiling.
- `update(_:id:changes:)` and changeset updates now treat soft-deleted records as missing, as `get` does. They modified soft-deleted records and returned them as if they were active. An update that matches no record now throws `SpectroError.notFound` instead of `SpectroError.databaseError`. If you revive records by setting their deletion timestamp to `nil` through `update`, call `restore` instead.
- Report 2.4.0 from `spectro --version`, pin the Mint installation examples and the Mintfile to 2.4.0, and require 2.4.0 in the package installation examples.

[Full comparison with 2.3.3](https://github.com/roost-framework/Spectro/compare/2.3.3...2.4.0)

## 2.3.3 — 2026-10-17

- Exclude soft-deleted records of joined tables from `join`, `leftJoin`, `rightJoin`, and `joinThrough`. Only the queried table's soft-delete filter was applied, so joins returned the joined table's soft-deleted records and typed left joins decoded them, while `preload` and lazy relations on the same models excluded them. `.withDeleted()` still includes them. Every release since soft deletes were added in 2.0.0 is affected.
- Report 2.3.3 from `spectro --version`, pin the Mint installation examples and the Mintfile to 2.3.3, and require 2.3.3 in the package installation examples.

[Full comparison with 2.3.2](https://github.com/roost-framework/Spectro/compare/2.3.2...2.3.3)

## 2.3.2 — 2026-10-11

- Exclude soft-deleted records from `sum`, `avg`, `min`, `max`, their `grouped` forms, and `select`. These read the query's filters without the automatic soft-delete filter, so `select` returned soft-deleted records' values and aggregates counted them, while `all()` and `count()` on the same query excluded them. `.withDeleted()` still includes them. Every release since soft deletes were added in 2.0.0 is affected.
- Report 2.3.2 from `spectro --version`, pin the Mint installation examples and the Mintfile to 2.3.2, and require 2.3.2 in the package installation examples.

[Full comparison with 2.3.1](https://github.com/roost-framework/Spectro/compare/2.3.1...2.3.2)

## 2.3.1 — 2026-10-11

- Fix queries that combine `||` with other filters returning rows those filters should exclude. `Query.where` joined clauses with a bare `AND`, so `.where { $0.a == x || $0.b == y }.where { $0.ownerID == me }` ran as `a = x OR (b = y AND owner_id = me)` and returned other owners' rows matching `a`. The automatic soft-delete filter was combined the same way, so a single `||` condition also returned soft-deleted rows. Each `where` and `having` clause is now parenthesized. Every earlier release is affected; upgrade if any query combines `||` with an ownership, tenant, or authorization filter.
- Report 2.3.1 from `spectro --version`, pin the Mint installation examples and the Mintfile to 2.3.1, and require 2.3.1 in the package installation examples.

[Full comparison with 2.3.0](https://github.com/roost-framework/Spectro/compare/2.3.0...2.3.1)

## 2.3.0 — 2026-10-07

- Put Noora behind a new `RichTerminal` package trait, on by default with `CLI` and `Migrations`. With only `CLI` enabled, the `spectro` command prints plain text: alerts with their takeaways, progress steps, a `[y/N]` confirmation, and aligned tables. Roost enables only `CLI`, so `roost spectro` keeps working without fetching Noora.
- CI builds the `spectro` command without Noora.
- Report 2.3.0 from `spectro --version` and pin the Mint installation examples and the Mintfile to 2.3.0.

[Full comparison with 2.2.0](https://github.com/roost-framework/Spectro/compare/2.2.0...2.3.0)

## 2.2.0 — 2026-10-07

- Put the `spectro` command's dependencies (ArgumentParser and Noora) behind the `CLI` package trait, and SpectroMigrations' ArgumentParser dependency behind the `Migrations` trait. Both are on by default. A package that only uses SpectroKit, such as a framework built on Spectro, can depend on it with `traits: []`; SwiftPM then skips fetching those tools' dependencies.
- Require Swift 6.1 (swift-tools-version 6.1), the first version with package traits. Swift 6.0 projects keep resolving Spectro 2.1.x.
- Report 2.2.0 from `spectro --version` and pin the Mint installation examples and the Mintfile to 2.2.0.

[Full comparison with 2.1.1](https://github.com/roost-framework/Spectro/compare/2.1.1...2.2.0)

## 2.1.1 — 2026-10-06

- Depend on swift-syntax through its canonical `swiftlang/swift-syntax` URL. Packages that also depend on ESW no longer get SwiftPM's conflicting-identity warning, which future SwiftPM versions turn into an error.
- Report 2.1.1 from `spectro --version` and pin the Mint installation examples and the Mintfile to 2.1.1.

[Full comparison with 2.1.0](https://github.com/roost-framework/Spectro/compare/2.1.0...2.1.1)

## 2.1.0 — 2026-10-06

- Add the optional `SpectroMigrations` product: deterministic Swift declarations, PostgreSQL compilation, explicit registration, reversible schema operations, references/checks, and explicit SQL/irreversible branches.
- Ship a project-owned migration executable with offline `plan`, lazy database configuration, bundled SQL history, and strict rollback preflight for missing or irreversible history.
- Add `spectro migrate init`, configured Swift migration generation, and project-aware command forwarding with exit-status and signal propagation.
- Stop package discovery at the filesystem root so SQL migration commands also work outside Swift packages on macOS.
- Share the existing session lock and transactional engine through `MigrationRunner`; retain `MigrationManager` and the legacy SQL CLI APIs.
- Fix statement splitting for quoted identifiers, PostgreSQL escape strings, bind parameters, and nested comments.
- Add copied release-artifact and compiler-free Linux deployment acceptance, plus a compiled migration scenario in the HTTP example.
- Document Swift target setup, explicit registration, SQL adoption, exported configuration, and compiled deployment; expand launcher and project-executable help with examples, preview options, and rollback defaults.
- Add a merged DocC website with guides and API navigation for Spectro, SpectroMigrations, and SpectroCommon; build and check it with `python3 scripts/build_docs.py`.
- Report the CLI release version with `spectro --version` and pin installation examples and the Mintfile to 2.1.0.

Existing `SpectroKit` consumers need no additional product dependency or protocol changes. The minor version reflects an additive public surface. See the [upgrade guide](docs/UPGRADING-2.1.md) and [migration guide](docs/MIGRATIONS.md).

[Full comparison with 2.0.0](https://github.com/roost-framework/Spectro/compare/2.0.0...2.1.0)

## 2.0.0 — 2026-10-04

Spectro 2.0 focuses on PostgreSQL correctness and application-level validation. It also includes the changeset, pagination, and soft-delete APIs added since 1.2.0.

### Breaking changes

- Custom `Repo` conformers must implement `insert(_ changeset:)` and `update(_ changeset:)`. Spectro's built-in repositories already implement both requirements, including inside transactions.
- Model-returning right joins now throw because their result types cannot represent an absent main model. Reverse the query and use a left join. Typed self joins and repeated tables are rejected until table aliases are supported; typed left joins require a nonnullable primary key on the joined schema.
- Typed joined reads now throw when a present row cannot be decoded, instead of substituting default values or silently omitting it.
- Migration runners require a direct or session-pooled connection and transaction-compatible SQL. Use the 2.0 runner consistently when multiple processes can migrate the same database.

See the [upgrade guide](docs/UPGRADING-2.0.md) for migration examples and operational changes.

### Added

- Changesets with permitted-field casting, validators, serializable errors, uniqueness checks, and repository insert/update support.
- `Query.page(size:page:)` with total counts and navigation metadata.
- Opt-in soft deletes with `@SoftDelete` and `.withDeleted()`.
- A public-API IssueTracker HTTP application and repeatable acceptance command covering transactions, joined reads, competing writes, populated migrations, rollback/reapply, and restart persistence.

### Fixed

- `@Schema` recognizes `@SoftDelete`, generates filtering metadata, and preserves deletion timestamps in decoded models and JSON.
- Migration SQL and status recording now use the same transaction. Competing migration commands serialize through a PostgreSQL advisory lock, with bounded lock waiting and cancellation cleanup.
- Joined models decode from separate projections, preserving IDs, timestamps, custom column mappings, and nullable fields without column collisions. An unmatched left-joined model is `nil`.
- Query parameters follow SQL order across joins, filters, and HAVING clauses; soft-delete filters are qualified in joined queries.
- Changeset casting rejects invalid field types and non-finite numbers before persistence. Both repositories honor custom column names.
- Recursive error formatting no longer crashes when reporting `SpectroError`; transaction failures preserve the original error after successful rollback.
- Database connections honor configured TLS settings and reject invalid settings before allocating event-loop threads.
- Fresh-database migration commands initialize their tracking state, while migration status remains read-only.
- CI propagates test failures. Acceptance build artifacts use a local cache to avoid macOS signing failures caused by Finder metadata in cloud-synced folders.

### Compatibility and validation

- Spectro requires Swift 6.0+ and supports macOS 13+ and Linux with PostgreSQL.
- The core suite contains 368 tests, including concurrent migration processes, cancellation, and macro-defined soft deletes. CI runs PostgreSQL-backed tests on macOS and Linux.
- Building the IssueTracker acceptance application requires Swift 6.3+ and an Xcode 26.3+ SDK on a compatible host (macOS 15.6+ for Xcode 26.3); its package deployment target is macOS 14. Its pinned Peregrine 1.2.0 dependency currently prevents that example from building on Linux; Spectro's core Linux support is unaffected.

[Full comparison with 1.2.0](https://github.com/roost-framework/Spectro/compare/1.2.0...2.0.0)
