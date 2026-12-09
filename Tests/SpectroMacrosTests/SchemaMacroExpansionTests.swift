import SpectroCommon
import SpectroMacros
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

private let schemaSpecs: [String: MacroSpec] = [
    "Schema": MacroSpec(type: SchemaMacro.self, conformances: ["Schema", "SchemaBuilder", "Encodable"]),
    "EmbeddedSchema": MacroSpec(type: SchemaMacro.self, conformances: ["Schema", "SchemaBuilder", "JSONBValue"]),
]

/// swift-syntax's generic `assertMacroExpansion`, reporting through Swift Testing.
private func assertExpansion(
    _ source: String,
    expandedSource: String,
    diagnostics: [DiagnosticSpec] = [],
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column
) {
    assertMacroExpansion(
        source,
        expandedSource: expandedSource,
        diagnostics: diagnostics,
        macroSpecs: schemaSpecs,
        failureHandler: { failure in
            Issue.record(
                Comment(rawValue: failure.message),
                sourceLocation: SourceLocation(
                    fileID: failure.location.fileID,
                    filePath: failure.location.filePath,
                    line: failure.location.line,
                    column: failure.location.column
                )
            )
        },
        fileID: fileID, filePath: filePath, line: line, column: column
    )
}

@Suite("@Schema expansion")
struct SchemaMacroExpansionTests {

    @Test("An internal struct gets members without an access modifier")
    func internalStruct() {
        assertExpansion(
            """
            @Schema("users")
            struct User {
                @ID var id: UUID
                @Column var name: String
                @Column var bio: String?
            }
            """,
            expandedSource: """
            struct User {
                @ID var id: UUID
                @Column var name: String
                @Column var bio: String?

                static let tableName = "users"

                init() {
                    self.id = UUID()
                    self.name = ""
                    self.bio = nil
                }

                init(name: String, bio: String? = nil) {
                    self.id = UUID()
                    self.name = name
                    self.bio = bio
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\User.id: "id",
                    \\User.name: "name",
                    \\User.bio: "bio"
                ]
            }

            extension User: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["name"] as? String {
                        instance.name = __v
                    }
                    instance.bio = values["bio"] as? String
                    return instance
                }
            }

            extension User: Encodable {
                enum CodingKeys: String, CodingKey {
                    case id
                    case name
                    case bio
                }

                func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(self.id, forKey: .id)
                    try container.encode(self.name, forKey: .name)
                    try container.encodeIfPresent(self.bio, forKey: .bio)
                }
            }
            """
        )
    }

    @Test("A public struct gets public members")
    func publicStruct() {
        assertExpansion(
            """
            @Schema("pub_users")
            public struct PubUser {
                @ID public var id: UUID
                @Column public var name: String
                @SoftDelete public var deletedAt: Date?
            }
            """,
            expandedSource: """
            public struct PubUser {
                @ID public var id: UUID
                @Column public var name: String
                @SoftDelete public var deletedAt: Date?

                public static let tableName = "pub_users"

                public nonisolated static var softDeleteColumn: String? {
                    "deleted_at"
                }

                public init() {
                    self.id = UUID()
                    self.name = ""
                    self.deletedAt = nil
                }

                public init(name: String) {
                    self.id = UUID()
                    self.name = name
                    self.deletedAt = nil
                }

                public nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\PubUser.id: "id",
                    \\PubUser.name: "name",
                    \\PubUser.deletedAt: "deletedAt"
                ]
            }

            extension PubUser: Schema, SchemaBuilder {
                public static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["name"] as? String {
                        instance.name = __v
                    }
                    instance.deletedAt = values["deletedAt"] as? Date
                    return instance
                }
            }

            extension PubUser: Encodable {
                enum CodingKeys: String, CodingKey {
                    case id
                    case name
                    case deletedAt = "deleted_at"
                }

                public func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(self.id, forKey: .id)
                    try container.encode(self.name, forKey: .name)
                    try container.encodeIfPresent(self.deletedAt, forKey: .deletedAt)
                }
            }
            """
        )
    }

    @Test("A package struct gets package members")
    func packageStruct() {
        assertExpansion(
            """
            @Schema("tags", encodable: false)
            package struct Tag {
                @ID package var id: Int
            }
            """,
            expandedSource: """
            package struct Tag {
                @ID package var id: Int

                package static let tableName = "tags"

                package init() {
                    self.id = 0
                }

                package nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Tag.id: "id"
                ]
            }

            extension Tag: Schema, SchemaBuilder {
                package static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? Int {
                        instance.id = __v
                    }
                    return instance
                }
            }
            """
        )
    }

    @Test("Written defaults are listed for changeset inserts; init() placeholders and the primary key are not")
    func writtenDefaults() {
        assertExpansion(
            """
            @Schema("drafts")
            struct Draft {
                @ID var id: UUID = UUID()
                @Column var status: String = "draft"
                @Column var views: Int
                @Timestamp var publishedAt: Date = Date()
            }
            """,
            expandedSource: """
            struct Draft {
                @ID var id: UUID = UUID()
                @Column var status: String = "draft"
                @Column var views: Int
                @Timestamp var publishedAt: Date = Date()

                static let tableName = "drafts"

                nonisolated static var _fieldsWithWrittenDefaults: Set<String> {
                    ["status", "publishedAt"]
                }

                init() {
                    self.id = UUID()
                    self.status = "draft"
                    self.views = 0
                    self.publishedAt = Date()
                }

                init(status: String, views: Int) {
                    self.id = UUID()
                    self.status = status
                    self.views = views
                    self.publishedAt = Date()
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Draft.id: "id",
                    \\Draft.status: "status",
                    \\Draft.views: "views",
                    \\Draft.publishedAt: "publishedAt"
                ]
            }

            extension Draft: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["status"] as? String {
                        instance.status = __v
                    }
                    if let __v = values["views"] as? Int {
                        instance.views = __v
                    }
                    if let __v = values["publishedAt"] as? Date {
                        instance.publishedAt = __v
                    }
                    return instance
                }
            }

            extension Draft: Encodable {
                enum CodingKeys: String, CodingKey {
                    case id
                    case status
                    case views
                    case publishedAt = "published_at"
                }

                func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(self.id, forKey: .id)
                    try container.encode(self.status, forKey: .status)
                    try container.encode(self.views, forKey: .views)
                    try container.encode(self.publishedAt, forKey: .publishedAt)
                }
            }
            """
        )
    }

    @Test("@Column(\"custom\") renames the key and leaves the convenience init")
    func customColumnName() {
        assertExpansion(
            """
            @Schema("people")
            struct Person {
                @ID var id: UUID
                @Column("custom") var displayName: String = "anon"
                @Column var email: String
            }
            """,
            expandedSource: """
            struct Person {
                @ID var id: UUID
                @Column("custom") var displayName: String = "anon"
                @Column var email: String

                static let tableName = "people"

                nonisolated static var _fieldsWithWrittenDefaults: Set<String> {
                    ["displayName"]
                }

                init() {
                    self.id = UUID()
                    self.displayName = "anon"
                    self.email = ""
                }

                init(email: String) {
                    self.id = UUID()
                    self.displayName = ""
                    self.email = email
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Person.id: "id",
                    \\Person.displayName: "displayName",
                    \\Person.email: "email"
                ]
            }

            extension Person: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["displayName"] as? String {
                        instance.displayName = __v
                    }
                    if let __v = values["email"] as? String {
                        instance.email = __v
                    }
                    return instance
                }
            }

            extension Person: Encodable {
                enum CodingKeys: String, CodingKey {
                    case id
                    case displayName = "custom"
                    case email
                }

                func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(self.id, forKey: .id)
                    try container.encode(self.displayName, forKey: .displayName)
                    try container.encode(self.email, forKey: .email)
                }
            }
            """
        )
    }

    @Test("Relationships use the convention foreign key unless overridden")
    func foreignKeyOverride() {
        assertExpansion(
            """
            @Schema("blog_posts", encodable: false)
            struct BlogPost {
                @ID var id: UUID
                @ForeignKey var writerId: UUID
                @HasMany var comments: [Comment]
                @HasMany(foreignKey: "article_id") var tags: [Tag]
                @BelongsTo(foreignKey: "writerId") var author: User?
            }
            """,
            expandedSource: """
            struct BlogPost {
                @ID var id: UUID
                @ForeignKey var writerId: UUID
                @HasMany var comments: [Comment]
                @HasMany(foreignKey: "article_id") var tags: [Tag]
                @BelongsTo(foreignKey: "writerId") var author: User?

                static let tableName = "blog_posts"

                init() {
                    self.id = UUID()
                    self.writerId = UUID()
                    self.comments = []
                    self.tags = []
                    self.author = nil
                }

                init(writerId: UUID) {
                    self.id = UUID()
                    self.writerId = writerId
                    self.comments = []
                    self.tags = []
                    self.author = nil
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\BlogPost.id: "id",
                    \\BlogPost.writerId: "writerId",
                    \\BlogPost.$comments: "comments",
                    \\BlogPost.$tags: "tags",
                    \\BlogPost.$author: "author"
                ]
            }

            extension BlogPost: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["writerId"] as? UUID {
                        instance.writerId = __v
                    }
                    if let __parentId = values["id"] as? UUID {
                        instance.$comments = instance.$comments.withLoader(SpectroLazyRelation<[Comment]>.hasManyLoader(parentId: __parentId, foreignKey: "blog_post_id"))
                    }
                    if let __parentId = values["id"] as? UUID {
                        instance.$tags = instance.$tags.withLoader(SpectroLazyRelation<[Tag]>.hasManyLoader(parentId: __parentId, foreignKey: "article_id"))
                    }
                    if let __fk = values["writerId"] as? UUID {
                        instance.$author = instance.$author.withLoader(SpectroLazyRelation<User?>.belongsToLoader(foreignKeyValue: __fk))
                    }
                    return instance
                }
            }
            """
        )
    }

    @Test("A @BelongsTo without its @ForeignKey property warns that it gets no loader")
    func belongsToWithoutForeignKey() {
        assertExpansion(
            """
            @Schema("essays", encodable: false)
            struct Essay {
                @ID var id: UUID
                @ForeignKey var authorId: UUID
                @BelongsTo(foreignKey: "author_id") var writer: User?
            }
            """,
            expandedSource: """
            struct Essay {
                @ID var id: UUID
                @ForeignKey var authorId: UUID
                @BelongsTo(foreignKey: "author_id") var writer: User?

                static let tableName = "essays"

                init() {
                    self.id = UUID()
                    self.authorId = UUID()
                    self.writer = nil
                }

                init(authorId: UUID) {
                    self.id = UUID()
                    self.authorId = authorId
                    self.writer = nil
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Essay.id: "id",
                    \\Essay.authorId: "authorId",
                    \\Essay.$writer: "writer"
                ]
            }

            extension Essay: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["authorId"] as? UUID {
                        instance.authorId = __v
                    }
                    return instance
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@BelongsTo 'writer' gets no lazy loader: no '@ForeignKey var author_id' property. "
                        + "Declare it, or pass the name of the @ForeignKey property, not its column, as @BelongsTo(foreignKey:)",
                    line: 5, column: 5, severity: .warning
                )
            ]
        )
    }

    @Test("encodable: false generates no Encodable extension")
    func encodableFalse() {
        assertExpansion(
            """
            @Schema("secrets", encodable: false)
            struct Secret {
                @ID var id: UUID
            }
            """,
            expandedSource: """
            struct Secret {
                @ID var id: UUID

                static let tableName = "secrets"

                init() {
                    self.id = UUID()
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Secret.id: "id"
                ]
            }

            extension Secret: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    return instance
                }
            }
            """
        )
    }

    @Test("@EmbeddedSchema on a public struct is decodable and public")
    func embeddedSchema() {
        assertExpansion(
            """
            @EmbeddedSchema
            public struct Address {
                @Column public var postalCode: String
                @Column public var line2: String?
            }
            """,
            expandedSource: """
            public struct Address {
                @Column public var postalCode: String
                @Column public var line2: String?

                public static let tableName = ""

                public init() {
                    self.postalCode = ""
                    self.line2 = nil
                }

                public init(postalCode: String, line2: String? = nil) {
                    self.postalCode = postalCode
                    self.line2 = line2
                }

                public nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Address.postalCode: "postalCode",
                    \\Address.line2: "line2"
                ]
            }

            extension Address: Schema, SchemaBuilder {
                public static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["postalCode"] as? String {
                        instance.postalCode = __v
                    }
                    instance.line2 = values["line2"] as? String
                    return instance
                }
            }

            extension Address: JSONBValue {
                enum CodingKeys: String, CodingKey {
                    case postalCode = "postal_code"
                    case line2
                }

                public func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(self.postalCode, forKey: .postalCode)
                    try container.encode(self.line2, forKey: .line2)
                }

                public init(from decoder: Decoder) throws {
                    self.init()
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    if let __v = try container.decodeIfPresent(String.self, forKey: .postalCode) {
                        self.postalCode = __v
                    }
                    if container.contains(.line2) {
                        self.line2 = try container.decodeIfPresent(String.self, forKey: .line2)
                    }
                }

                /// Changesets cast params into an embedded schema with `castEmbed`.
                public static func cast(_ value: any Sendable) -> Self? {
                    value as? Self
                }
            }
            """
        )
    }
}

/// The macro and the runtime must derive the same column names, or compile-time keys and
/// run-time SQL disagree.
@Suite("Snake case")
struct SnakeCaseTests {
    static let cases: [(String, String)] = [
        ("userID", "user_id"),
        ("URLString", "urlstring"),
        ("createdAt", "created_at"),
        ("id", "id"),
        ("htmlBody2", "html_body2"),
    ]

    @Test("The runtime's snakeCase()", arguments: cases)
    func runtime(name: String, expected: String) {
        #expect(name.snakeCase() == expected)
    }

    @Test("The macro's CodingKeys use the runtime's names")
    func macroKeys() {
        assertExpansion(
            """
            @Schema("names")
            struct Names {
                @ID var id: UUID
                @Column var userID: UUID
                @Column var URLString: String
                @Column var htmlBody2: String
                @Timestamp var createdAt: Date
            }
            """,
            expandedSource: """
            struct Names {
                @ID var id: UUID
                @Column var userID: UUID
                @Column var URLString: String
                @Column var htmlBody2: String
                @Timestamp var createdAt: Date

                static let tableName = "names"

                init() {
                    self.id = UUID()
                    self.userID = UUID()
                    self.URLString = ""
                    self.htmlBody2 = ""
                    self.createdAt = Date()
                }

                init(userID: UUID, URLString: String, htmlBody2: String) {
                    self.id = UUID()
                    self.userID = userID
                    self.URLString = URLString
                    self.htmlBody2 = htmlBody2
                    self.createdAt = Date()
                }

                nonisolated(unsafe) static let _keyPathToColumn: [AnyKeyPath: String] = [
                    \\Names.id: "id",
                    \\Names.userID: "userID",
                    \\Names.URLString: "URLString",
                    \\Names.htmlBody2: "htmlBody2",
                    \\Names.createdAt: "createdAt"
                ]
            }

            extension Names: Schema, SchemaBuilder {
                static func build(from values: [String: Any]) -> Self {
                    var instance = Self()
                    if let __v = values["id"] as? UUID {
                        instance.id = __v
                    }
                    if let __v = values["userID"] as? UUID {
                        instance.userID = __v
                    }
                    if let __v = values["URLString"] as? String {
                        instance.URLString = __v
                    }
                    if let __v = values["htmlBody2"] as? String {
                        instance.htmlBody2 = __v
                    }
                    if let __v = values["createdAt"] as? Date {
                        instance.createdAt = __v
                    }
                    return instance
                }
            }

            extension Names: Encodable {
                enum CodingKeys: String, CodingKey {
                    case id
                    case userID = "user_id"
                    case URLString = "urlstring"
                    case htmlBody2 = "html_body2"
                    case createdAt = "created_at"
                }

                func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    try container.encode(self.id, forKey: .id)
                    try container.encode(self.userID, forKey: .userID)
                    try container.encode(self.URLString, forKey: .URLString)
                    try container.encode(self.htmlBody2, forKey: .htmlBody2)
                    try container.encode(self.createdAt, forKey: .createdAt)
                }
            }
            """
        )
    }
}
