# Transactions and configuration

Share connection settings and keep transactional work on the supplied repository.

## Overview

### Configure a client

```swift
let configuration = DatabaseConfiguration(
    hostname: "localhost",
    port: 5432,
    username: "postgres",
    password: "postgres",
    database: "myapp_dev",
    maxConnectionsPerEventLoop: 4,
    numberOfThreads: 2
)
let client = try Spectro(configuration: configuration)
```

The client keeps a pool of at most `maxConnectionsPerEventLoop × numberOfThreads` connections, 8 here, opened on demand and closed after 60 idle seconds. Connections run on PostgresNIO's shared event loops; `numberOfThreads` only scales the pool's size. An operation waits at most `connectionAcquireTimeout`, 10 seconds by default, for a connection and then throws ``SpectroError/connectionPoolExhausted``; pass `nil` to wait without a limit. When the wait runs out because the server cannot be reached with the configuration, it throws ``SpectroError/connectionFailed(underlying:)`` with the reason instead, such as a database that does not exist, and a pool that has not handed out a connection yet finds that out after one second. The limit covers only the wait, never the work on the connection. A waiting task that is cancelled throws `CancellationError`.

``DatabaseConfiguration`` also accepts `tlsConfiguration` when your deployment requires TLS. ``DatabaseConnection`` rejects an invalid TLS configuration when it is created and honors the supplied one.

`DatabaseConfiguration.fromEnvironment()` reads `DB_HOST`, `DB_PORT`, `DB_USER`, `DB_PASSWORD`, and `DB_NAME` from process environment. The username, password, and database are required. Host defaults to `localhost`; an absent or noninteger port falls back to `5432`. The default Swift migration command provider has a stricter port policy, documented in its API collection.

The library does not automatically read `.env`. The legacy SQL CLI has its own `.env` loading policy. Keep configuration loading at your application's boundary and pass the resulting value to Spectro.

### Execute one transaction

```swift
let user = try await client.transaction { tx in
    let inserted = try await tx.insert(
        User(name: "Alice", email: "alice@example.com")
    )
    let fetched = try await tx.get(User.self, id: inserted.id)
    return fetched
}
```

Transactions use `READ COMMITTED` isolation unless you pass a ``TransactionIsolation`` to `transaction(isolation:_:)`. Under `repeatableRead` and `serializable`, PostgreSQL may abort a transaction with SQLSTATE `40001`; run it again. The closure receives a ``Repo`` backed by the reserved transaction connection. Use that `tx` for all work that belongs in the transaction, including query builders and changeset writes. Throwing rolls back; successful completion commits.

Spectro names tables without a schema, so `search_path` selects the schema of each statement. For tenant schemas, run `SET LOCAL search_path TO "tenant_42"` as the transaction's first statement; it ends with the transaction instead of staying on a pooled connection.

As in Ecto, any other repository of the same client used inside the closure joins the transaction too: a pooled repository captured earlier, `client.repository()`, or a lazy relationship load. This covers the closure and the tasks that inherit its task-local values, such as `async let`, task groups, and `Task { }`. Their statements take turns on the transaction's connection. A statement from a `Task { }` that runs after the transaction has ended throws `SpectroError.noActiveTransaction` instead of reaching the pool. To run something outside the transaction on purpose, such as an audit write that must survive a rollback, use `Task.detached`, which inherits nothing and takes its own pooled connection. Another client, connected to another database, is never captured.

A nested `transaction`, through `tx` or through any repository of the client, is a savepoint of the outer transaction, whose isolation level applies. It commits with the outer transaction; when its closure throws, only its work is rolled back, and it throws `SpectroError.transactionFailed`, leaving the outer transaction usable. `savepoint(_:)` on the ``TransactionRepo`` does the same but rethrows the body's error unchanged. Errors that escape the closure come back wrapped in `SpectroError.transactionFailed`; `SpectroError.serverError` returns the underlying PostgreSQL error's SQLSTATE and constraint, or `nil`. Do not retain the transaction repository or ``TransactionContext`` after the closure returns: once the transaction has ended, their statements throw `SpectroError.noActiveTransaction`.

### Observe statements

Set `logger` on ``DatabaseConfiguration`` to log each statement at debug level with its SQL, row count, and timings, but not its bound values. Set `onQuery` to a ``QueryObserver`` to receive a ``QueryEvent`` per statement, including `BEGIN`, `COMMIT`, and `ROLLBACK`, for metrics or tracing.

### Sandbox tests

```swift
try await client.sandbox { repo in
    _ = try await repo.insert(User(name: "Alice", email: "alice@example.com"))
    #expect(try await client.repository().query(User.self).count() == 1)
}
```

`sandbox(_:)` runs its body in a transaction that is always rolled back, like Ecto's SQL sandbox. Every repository of the client, in the body and the tasks that inherit it, uses it, and each statement runs in its own savepoint, so a failed one leaves the sandbox usable. `transaction` becomes a savepoint that holds the connection until it ends. Statements from a task that outlives the sandbox throw.

### Shut down cleanly

Call `await client.shutdown()` when the application's database lifetime ends, including failure paths. Reuse the client and its pool during normal operation rather than creating a new connection system for each request.

Migration commands have their own session and transaction lifecycle. See <doc:SQLMigrations> for the SQL facade, or the **SpectroMigrations** API collection for the compiled executable.
