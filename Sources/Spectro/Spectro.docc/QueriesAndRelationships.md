# Queries and relationships

Compose immutable queries and choose between joined reads and relationship preloading.

## Overview

### Build a query

```swift
let query = repo.query(User.self)
    .where { $0.name == "Alice" }
    .orderBy({ $0.createdAt }, .desc)

let users = try await query.limit(20).all()
let count = try await query.count()
let first = try await query.first()
```

``Query`` is a value type. Filtering, ordering, and limiting return a new query; terminal methods execute it. Use `firstOrFail()` when absence should throw, and `page(size:page:)` for a ``Page`` with items, total count, and navigation metadata. Page numbers start at one.

The query builder binds values separately from SQL text. Use the API's typed fields for filters, ordering, grouping, and aggregates.

### Write SQL fragments

```swift
let users = try await repo.query(User.self)
    .where { .fragment("lower(\($0.email)) = lower(\(email))") }
    .where { .fragment("\($0.settings) ? 'beta'") }
    .all()
```

``QueryCondition/fragment(_:)`` takes an ``SQLFragment``, like Ecto's `fragment`. Interpolated fields become qualified columns and interpolated values become bound parameters, while a literal `?`, such as the `jsonb` operator, stays in the SQL. Filter on a joined table with `$0.table(Post.self).title`.

``Query/orderBy(sql:_:)`` sorts by a fragment, in call order with field sorts, and ``Repo/executeRawQuery(_:)`` runs a whole statement written as a fragment.

### Compose queries

```swift
let latest = try await repo.query(Post.self).distinct { $0.authorId }.orderBy({ $0.createdAt }, .desc).all()
let commented = try await repo.query(Post.self)
    .where { post in .exists(repo.query(Comment.self).where { $0.postId == post.id }) }
    .all()
let authors = try await repo.query(User.self)
    .where { $0.id.in(repo.query(Post.self).select { $0.authorId }) }
    .all()
let feed = try await mine.union(pinned).orderBy({ $0.createdAt }, .desc).limit(20).all()
let subtree = try await repo.query(Category.self)
    .where { $0.id == rootID }
    .recursive { $0.left.parentId == $0.right.id }
    .all()
let latestPosts = try await repo.query(User.self)
    .leftJoinLateral { user in repo.query(Post.self).where { $0.userId == user.id }.orderBy({ $0.createdAt }, .desc).limit(3) }
    .executeJoin(with: Post.self)
    .all()
let topTwo = try await repo.query(Post.self)
    .qualify { "row_number() OVER (PARTITION BY \($0.userId) ORDER BY \($0.views) DESC) <= \(2)" }
    .all()
```

Projections select columns and SQL expressions, such as aggregates and window functions, with ``QueryBuilder/expression(_:as:)``; a projection of a grouped query returns one result per group. Five or more selections return a Swift tuple:

```swift
let totals = try await repo.query(Post.self)
    .groupBy { $0.authorId }
    .select { ($0.authorId, $0.expression("count(*)", as: Int.self)) }
    .all()
```

``Query/distinct()`` and ``Query/distinct(_:)`` remove duplicate rows or keep the first row per value. ``QueryCondition/exists(_:)`` and `in(_:)` take subqueries, which may refer to the outer query's fields. Fields also compare with each other, as in `$0.likes > $0.views`. ``Query/union(_:)`` and the other set operations combine queries that keep their own clauses, and ``Query/recursive(_:)`` follows rows like a recursive CTE. ``Query/joinLateral(as:_:)`` and ``Query/leftJoinLateral(as:_:)`` join the rows a subquery selects for each row, and ``Query/qualify(_:)`` filters on window functions. ``Query/exists()`` tests for any matching row, and ``Query/batches(of:)`` reads a large result in primary key batches.

### Update, delete, and lock many rows

```swift
let updated = try await repo.query(Post.self)
    .where { $0.authorId == authorID }
    .updateAll { [$0.views.increment(by: 1), $0.tags.push("featured")] }
let deleted = try await repo.query(Session.self).where { $0.expiresAt.before(Date()) }.deleteAll()

let job = try await client.transaction { tx in
    try await tx.query(Job.self).limit(1).lock(.update, .skipLocked).first()
}
```

`updateAll(_:)` and `deleteAll()` change every matching row in one statement and return how many changed. Each ``FieldAssignment`` sets a value, a SQL expression, an increment, or an array element. `deleteAll()` sets the deletion time of soft-deleted models. `lock(_:_:)` takes a ``RowLockStrength`` and a ``RowLockWait`` and locks the queried table's rows until the transaction ends.

### Declare a relationship

```swift
@Schema("users")
struct User {
    @ID var id: UUID
    @Column var name: String
    @Timestamp var createdAt: Date
    @HasMany var posts: [Post]
}

@Schema("posts")
struct Post {
    @ID var id: UUID
    @Column var title: String
    @ForeignKey var userId: UUID
    @BelongsTo var user: User?
}
```

``ForeignKey`` describes the stored key, `Optional` for a nullable one, such as `@ForeignKey var editorId: UUID?`, while ``HasMany``, ``HasOne``, ``BelongsTo``, and ``ManyToMany`` describe loading relationships. Create actual foreign-key constraints and indexes through migrations.

### Preload related records

```swift
let users = try await repo.query(User.self)
    .orderBy({ $0.name }, .asc)
    .preload(\.$posts)
    .all()
```

Use the projected relationship key path, such as `\.$posts`. Preloading batches related records for the selected parents instead of issuing one query per parent. Supply `foreignKey:` when the field does not follow the naming convention: for a ``HasMany`` or ``HasOne``, the parent type's name with `Id` on the related table; for a ``BelongsTo``, as in Ecto, the relationship's name with `Id`, so `@BelongsTo var owner: User?` reads `ownerId`, both when preloaded and when loaded lazily. A belongs-to preload whose key does not exist throws an error naming the key it looked for. Chain preloads to load multiple relationships.

```swift
let authors = try await repo.query(User.self)
    .preload(\.$posts) { $0.where { $0.published == true }.preload(\.$comments) }
    .all()
let withProfiles = try await repo.preload(authors, \.$profile)
```

A ``PreloadCustomization`` returns a ``ModelQuery`` that loads the related records: filter and order them, or preload their own relationships, with one query per level. `preload(_:_:foreignKey:_:)` on a ``Repo`` loads a relationship of records already fetched.

### Return typed joined models

```swift
let postsWithUsers: [(Post, User?)] = try await repo.query(Post.self)
    .leftJoinAndExecute(User.self, on: { $0.left.userId == $0.right.id })
```

Each side has its own column projection. A missing right-side row is `nil`; a present row that cannot decode throws. Typed left joins require a nonnullable primary key on the optional side to distinguish absence.

Model-returning right joins cannot represent an absent main model and throw. Reverse the query and use a left join when you need to retain all rows from the other table.

### Alias repeated tables

For a `User` with `@Column var managerId: UUID?`, use a distinct alias for its manager:

```swift
let pairs = try await repo.query(User.self)
    .leftJoin(User.self, as: "manager", on: { $0.left.managerId == $0.right.id })
    .executeJoin(with: User.self, as: "manager")
    .orderBy { $0.main.name }
    .all()
```

Select the joined occurrence with `executeJoin(with:as:)`. When building a later join, `builder.table(User.self, as: "manager")` references an earlier alias. Each occurrence retains its own custom column mapping and soft-delete filter. Aliases must be distinct, contain 1–63 ASCII letters, digits, or underscores, and start with a letter or underscore.

### Inspect and measure a query

```swift
let query = repo.query(User.self).where { $0.name == "Alice" }
let statement = try query.statement()
let sql = statement.sql
let parameters = statement.parameters
let plan = try await query.explain()
let measured = try await query.timedAll()
```

``QueryStatement`` keeps SQL and bind values separate. `statement()` renders the SELECT used by `all()` without executing it. `explain()` uses plain PostgreSQL EXPLAIN without ANALYZE. ``TimedQueryResult`` contains `rows` and a `Duration` measured over one execution including decoding. These methods also support projections and typed joins, use the original executor, and never log automatically.

Query operations also work on the repository supplied to a transaction. See <doc:TransactionsAndConfiguration>.
