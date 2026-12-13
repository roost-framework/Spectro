import Foundation
import Testing
@testable import Spectro

@Schema("draft_articles")
struct DraftArticle {
    @ID var id: UUID
    @Column var title: String
    @Column var status: String = "draft"   // a written default
    @Column var views: Int                 // no written default: the database's DEFAULT 7
    @Column var note: String? = nil        // a written nil is no value: the database's DEFAULT 'db-note'
    @Timestamp var insertedAt: Date
    @Timestamp var updatedAt: Date
    @Timestamp var publishedAt: Date       // an ordinary date column
}

/// A schema written by hand, whose `init()` placeholders are never defaults.
struct HandNote: Schema, SchemaBuilder {
    static let tableName = "hand_notes"
    @ID var id: UUID
    @Column var body: String
    @Column var pinned: Bool
    @Timestamp var createdAt: Date

    init() {
        id = UUID()
        body = ""
        pinned = true
        createdAt = Date(timeIntervalSince1970: 0)
    }

    static func build(from values: [String: Any]) -> HandNote {
        var note = HandNote()
        if let v = values["id"] as? UUID { note.id = v }
        if let v = values["body"] as? String { note.body = v }
        if let v = values["pinned"] as? Bool { note.pinned = v }
        if let v = values["createdAt"] as? Date { note.createdAt = v }
        return note
    }
}

extension DatabaseIntegrationTests {
@Suite("Changeset defaults and timestamps", .serialized)
struct ChangesetDefaultsTests {
    private static let epoch2000 = Date(timeIntervalSince1970: 946_684_800)

    private func repo() async throws -> GenericDatabaseRepo {
        let repo = try await TestDatabase.sharedRepo()
        try await repo.executeRawSQL(#"DROP TABLE IF EXISTS "draft_articles""#)
        try await repo.executeRawSQL("""
            CREATE TABLE "draft_articles" ("id" UUID PRIMARY KEY DEFAULT gen_random_uuid(), "title" TEXT NOT NULL DEFAULT 'untitled', \
            "status" TEXT NOT NULL DEFAULT 'db-status', "views" INTEGER NOT NULL DEFAULT 7, "note" TEXT DEFAULT 'db-note', \
            "inserted_at" TIMESTAMPTZ NOT NULL DEFAULT '2000-01-01T00:00:00Z', "updated_at" TIMESTAMPTZ NOT NULL DEFAULT '2000-01-01T00:00:00Z', \
            "published_at" TIMESTAMPTZ NOT NULL DEFAULT '2000-01-01T00:00:00Z')
            """)
        try await repo.executeRawSQL(#"DROP TABLE IF EXISTS "hand_notes""#)
        try await repo.executeRawSQL("""
            CREATE TABLE "hand_notes" ("id" UUID PRIMARY KEY DEFAULT gen_random_uuid(), "body" TEXT NOT NULL, \
            "pinned" BOOLEAN NOT NULL DEFAULT false, "created_at" TIMESTAMPTZ NOT NULL DEFAULT '2000-01-01T00:00:00Z')
            """)
        return repo
    }

    private func isRecent(_ date: Date, since start: Date) -> Bool {
        // PostgreSQL keeps microseconds; allow for the rounding.
        date >= start.addingTimeInterval(-0.001) && date <= Date().addingTimeInterval(0.001)
    }

    @Test("An insert writes written defaults and timestamps, and leaves the rest to the database")
    func insertDefaults() async throws {
        let repo = try await repo()
        let start = Date()
        let article = try await repo.insert(Changeset<DraftArticle>.cast(nil, params: ["title": "Hello"], permitted: ["title"]))

        #expect(article.title == "Hello")
        #expect(article.status == "draft")
        // As in Ecto, a nil field is not sent, so the database default applies.
        #expect(article.note == "db-note")
        #expect(article.views == 7)
        #expect(isRecent(article.insertedAt, since: start))
        #expect(article.insertedAt == article.updatedAt)
        #expect(article.publishedAt == Self.epoch2000)
    }

    @Test("Values in the changes win over defaults and timestamps")
    func explicitValuesWin() async throws {
        let repo = try await repo()
        let stamp = Date(timeIntervalSince1970: 1_000_000_000)
        let article = try await repo.insert(Changeset<DraftArticle>.cast(
            nil,
            params: ["title": "Hi", "status": "live", "views": 3, "insertedAt": stamp, "updatedAt": stamp],
            permitted: ["title", "status", "views", "insertedAt", "updatedAt"]
        ))
        #expect(article.status == "live")
        #expect(article.views == 3)
        #expect(article.insertedAt == stamp)
        #expect(article.updatedAt == stamp)

        let later = Date(timeIntervalSince1970: 1_100_000_000)
        let updated = try await repo.update(Changeset.cast(article, params: ["title": "Yo", "updatedAt": later], permitted: ["title", "updatedAt"]))
        #expect(updated.updatedAt == later)
        #expect(updated.insertedAt == stamp)
    }

    @Test("An insert with no changes writes the defaults and timestamps")
    func insertWithoutChanges() async throws {
        let repo = try await repo()
        let article = try await repo.insert(Changeset<DraftArticle>())
        #expect(article.title == "untitled")
        #expect(article.status == "draft")
        #expect(article.insertedAt != Self.epoch2000)
        // With nothing to write at all, the insert still throws: see ChangesetIntegrationTests.
    }

    @Test("An update moves updatedAt, not insertedAt, and an empty one writes nothing")
    func updateTimestamps() async throws {
        let repo = try await repo()
        let stamp = Date(timeIntervalSince1970: 1_000_000_000)
        let article = try await repo.insert(Changeset<DraftArticle>.cast(
            nil, params: ["title": "A", "insertedAt": stamp, "updatedAt": stamp], permitted: ["title", "insertedAt", "updatedAt"]))

        let start = Date()
        let updated = try await repo.update(Changeset.cast(article, params: ["title": "B"], permitted: ["title"]))
        #expect(updated.title == "B")
        #expect(updated.insertedAt == stamp)
        #expect(isRecent(updated.updatedAt, since: start))
        #expect(updated.publishedAt == Self.epoch2000)

        let untouched = try await repo.update(Changeset.cast(updated, params: ["title": "B"], permitted: []))
        #expect(untouched.updatedAt == updated.updatedAt)
        let reloaded = try #require(try await repo.get(DraftArticle.self, id: article.id))
        #expect(reloaded.updatedAt == updated.updatedAt)
    }

    @Test("A plain update moves updatedAt unless the changes set it")
    func plainUpdate() async throws {
        let repo = try await repo()
        let stamp = Date(timeIntervalSince1970: 1_000_000_000)
        let article = try await repo.insert(Changeset<DraftArticle>.cast(
            nil, params: ["title": "A", "insertedAt": stamp, "updatedAt": stamp], permitted: ["title", "insertedAt", "updatedAt"]))

        let start = Date()
        let updated = try await repo.update(DraftArticle.self, id: article.id, changes: ["title": "B"])
        #expect(updated.insertedAt == stamp)
        #expect(isRecent(updated.updatedAt, since: start))

        let explicit = try await repo.update(DraftArticle.self, id: article.id, changes: ["updated_at": stamp])
        #expect(explicit.updatedAt == stamp)
    }

    @Test("A hand-written schema writes no init() values, but gets its creation timestamp")
    func handWrittenSchema() async throws {
        let repo = try await repo()
        let start = Date()
        let note = try await repo.insert(Changeset<HandNote>.cast(nil, params: ["body": "x"], permitted: ["body"]))
        #expect(note.body == "x")
        #expect(note.pinned == false)
        #expect(isRecent(note.createdAt, since: start))
        #expect(HandNote._fieldsWithWrittenDefaults.isEmpty)
    }
}
}

@Schema("draft_memberships")
struct DraftMembership {
    @ID var id: UUID
    @Column(required: true) var role: KeyPathRole?
    @Column var token: UUID = UUID()
}

@Test func declaredDefaultsAreStableAndPlaceholdersAreAbsent() throws {
    let draft = Changeset<DraftArticle>().validateRequired(\.status, \.views)
    #expect(draft.errors == ["views": ["can't be blank"]])
    #expect(draft.getField("status") as? String == "draft")
    let membership = Changeset<DraftMembership>()
    let token = try #require(membership.getField("token") as? UUID)
    #expect(try membership.applyToInstance().token == token)
}

@Test func blankTextOnlyFailsPresence() {
    let draft = Changeset<DraftArticle>(changes: ["title": " \n "])
        .validateFormat(\.title, pattern: "https?://")
        .validateRequired(\.title)
        .validateLength(\.title, min: 10)
        .validateCustom(\.title) { _ in "invalid URL" }
        .validateRequired(\.title)
    #expect(draft.errors(on: \.title) == ["can't be blank"])
}

extension DatabaseIntegrationTests {
    @Test func requiredEnumHasNoImplicitRole() async throws {
        let repo = try await TestDatabase.sharedRepo()
        try await repo.executeRawSQL("DROP TABLE IF EXISTS draft_memberships")
        try await repo.executeRawSQL("""
            CREATE TABLE draft_memberships (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), role TEXT, token UUID)
            """)
        let empty = DraftMembership()
        #expect(empty.role == nil)
        await #expect(throws: SpectroError.self) { _ = try await repo.insert(empty) }
        let draft = Changeset<DraftMembership>()
        do {
            _ = try await repo.insert(draft)
            Issue.record("Saved a draft with no role")
        } catch SpectroError.changesetFailed(let errors, _) {
            #expect(errors.errors["role"] == ["can't be blank"])
        }
        let saved = try await repo.insert(draft.putChange("role", value: KeyPathRole.member))
        #expect(saved.role == .member)
        #expect(saved.token == draft.getField("token") as? UUID)
        let clear = Changeset(data: saved, changes: ["role": Optional<KeyPathRole>.none as any Sendable])
        await #expect(throws: SpectroError.self) { _ = try await repo.update(clear) }
    }
}
