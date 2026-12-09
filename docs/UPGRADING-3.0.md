# Upgrading to Spectro 3.0

Spectro 3.0 breaks source compatibility with 2.x in a few places, and changes how some values are stored and decoded. Most applications need only the changes below; everything else in the [release notes](../CHANGELOG.md) is additive.

Update your Swift package dependency to `from: "3.0.0"` and any Mint pin to `roost-framework/Spectro@3.0.0`. Check the installed CLI with `spectro --version`. The library requires Swift 6.1 or later. If updating from 2.0 or earlier, follow the [2.1 upgrade guide](UPGRADING-2.1.md) first, and from 1.x the [2.0 upgrade guide](UPGRADING-2.0.md).

## `@Column` requires a `DatabaseValue` type

`Column` is now declared `Column<T: DatabaseValue>`; it was `Column<T: Sendable>`. In 2.x a property of any other type compiled, but was silently neither stored nor decoded. Such a property now fails to compile with an error like:

```
generic struct 'Column' requires that 'Status' conform to 'DatabaseValue'
```

`String`, `Int`, `Bool`, `UUID`, `Date`, `Double`, `Float`, `Data`, `Decimal`, arrays of these, `[String: Value]` dictionaries, and `Optional`s of all of them conform already. Conform a raw-value enum or a `Codable` type, or move the property out of `@Column`:

```swift
// 2.x: compiled, but status and address were never written or read
enum Status: String, Codable { case draft, published }
struct Address: Codable { var city: String }

@Schema("listings")
struct Listing {
    @ID var id: UUID
    @Column var status: Status = .draft
    @Column var address: Address = Address(city: "")
}

// 3.0
enum Status: String, Codable, DatabaseValue { case draft, published }   // stored as its raw value
struct Address: Codable, JSONBValue { var city: String }               // stored as jsonb
```

Any other type implements `toPostgresData()` and `fromPostgresData(_:)`; see [Column types](../README.md#column-types).

Once a property's type conforms, Spectro writes and reads its column, so the table must have it with a matching type: an enum in a text, varchar, or PostgreSQL enum column, a `JSONBValue` in a `jsonb` column. This also applies without any change on your side to `@Column` properties of type `Data`, which 2.x did not write or read either, and to `Decimal`, array, and dictionary properties. Inserts that previously left these columns to their database default now send the property's value.

Custom `PrimaryKeyType` conformances keep compiling: `PrimaryKeyType` now refines `DatabaseValue`, whose requirements they already implement.

## New enum cases

Exhaustive `switch` statements over these public enums no longer compile until you add the new cases, or a `default`:

- `SpectroError` gained `staleRecord(schema:id:)`, thrown by updates of a changeset using `optimisticLock`.
- `FieldType` gained `custom`, the field type of any `DatabaseValue` other than the built-in scalars, such as `Decimal`, an array, an enum, or a `JSONBValue`. `FieldInfo.valueType` gives the stored type.
- `MigrationColumnType`, in `SpectroMigrations`, gained `smallint`, `real`, `doublePrecision`, `date`, `timestamp`, `bytea`, `json`, `array(_:)`, and `named(_:schema:)`.

```swift
func label(_ field: FieldInfo) -> String {
    switch field.fieldType {
    case .string, .uuid: "text"
    case .int, .double, .float: "number"
    case .bool: "flag"
    case .date: "date"
    // 3.0: required, or the switch no longer compiles
    case .custom: String(describing: field.valueType)
    }
}
```

## `SchemaMapper.extractData` throws

`SchemaMapper.extractData(from:metadata:excludePrimaryKey:)` is now `throws`. In 2.x a value that could not be encoded was silently left out of the result; it now throws. Calls without `try` fail to compile with "call can throw but is not marked with 'try'":

```swift
let metadata = await SchemaRegistry.shared.register(User.self)

// 2.x
let data = SchemaMapper.extractData(from: user, metadata: metadata)

// 3.0
let data = try SchemaMapper.extractData(from: user, metadata: metadata)
```

Inserts and upserts throw for the same reason instead of leaving the column out.

## Values a field cannot decode throw

A non-NULL column value that a field's type cannot decode, such as an enum label the Swift enum lacks or JSON of another shape, now throws `SpectroError.resultDecodingFailed(column:expectedType:)`. In 2.x the field silently kept its default, which a later save wrote back over the stored value. A result that lacks one of the model's columns also throws this error, where 2.x trapped; models read with `selectFields` are the exception, and keep their defaults for the columns not selected.

```swift
do {
    let listings = try await repo.query(Listing.self).all()
} catch SpectroError.resultDecodingFailed(let column, let expectedType) {
    // e.g. "listings.status", "Status": add the label to the enum
}
```

`String` fields of extension and user-defined column types, such as `citext` and PostgreSQL enums, now decode; 2.x left them at their default.

## Dates inside `jsonb` values

`JSONBValue` types, embedded schemas, and `[String: Value]` dictionaries write `Date` values as ISO 8601 strings with milliseconds, such as `"2026-10-22T13:46:14.000Z"`, as Ecto does, and read only that form. 2.x had no way to store a `Codable` value in a `jsonb` column, so data written through Spectro is not affected. Rows written by other means, with dates as numbers or another string format, fail to decode with `SpectroError.resultDecodingFailed`; rewrite them in ISO 8601 first:

```swift
struct Shipment: Codable, JSONBValue {
    var shippedAt: Date
}
// Stored as {"shippedAt": "2026-10-22T13:46:14.000Z"}
```

## Grouped projections

A projection of a query with `groupBy` is now grouped: it returns one result per group, and its `count()` counts the groups. 2.x ignored the grouping and returned one result per row.

```swift
let authorIDs = try await repo.query(Post.self)
    .groupBy { $0.authorId }
    .select { $0.authorId }
    .all()
// 2.x: one ID per post. 3.0: one ID per author.
```

## Transactions

A transaction's repository and `TransactionContext` throw `SpectroError.noActiveTransaction` once the transaction has ended. In 2.x a repository captured by a task that outlived the transaction ran its statements on the released connection, outside any transaction. Do not keep a transaction's repository beyond its closure.

`upsert` and `insertAll` of a record with no inserted columns throw `SpectroError.invalidSchema` instead of trapping or sending invalid SQL; `insert` of such a record uses `DEFAULT VALUES`.
