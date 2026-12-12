import Foundation
import Testing
import SpectroCommon
@testable import Spectro

@Schema("decl_essays")
private struct EssayWithAlias {
    @ID var id: UUID
    @Column var title: String
    @ForeignKey("author_id") var holderId: UUID
}

extension DatabaseIntegrationTests {
@Suite("Preload")
struct PreloadTests {

    private func withRelationshipTables(_ body: (GenericDatabaseRepo) async throws -> Void) async throws {
        let repo = try await TestDatabase.sharedRepo()

        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "rel_users" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                "name" TEXT NOT NULL DEFAULT '',
                "email" TEXT NOT NULL DEFAULT '',
                "created_at" TIMESTAMPTZ NOT NULL DEFAULT NOW()
            )
        """)
        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "rel_posts" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                "title" TEXT NOT NULL DEFAULT '',
                "body" TEXT NOT NULL DEFAULT '',
                "rel_user_id" UUID NOT NULL,
                "created_at" TIMESTAMPTZ NOT NULL DEFAULT NOW()
            )
        """)
        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "rel_profiles" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                "bio" TEXT NOT NULL DEFAULT '',
                "rel_user_id" UUID NOT NULL,
                "created_at" TIMESTAMPTZ NOT NULL DEFAULT NOW()
            )
        """)
        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "rel_tags" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                "name" TEXT NOT NULL DEFAULT ''
            )
        """)
        try await repo.executeRawSQL("""
            CREATE TABLE IF NOT EXISTS "rel_user_tags" (
                "id" UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                "rel_user_id" UUID NOT NULL,
                "rel_tag_id" UUID NOT NULL
            )
        """)

        try await repo.executeRawSQL("TRUNCATE \"rel_user_tags\", \"rel_tags\", \"rel_profiles\", \"rel_posts\", \"rel_users\"")

        // Seed: Alice (2 posts, 1 profile), Bob (1 post, no profile)
        let alice = try await repo.insert(RelUser(name: "Alice", email: "alice@test.com"))
        let bob = try await repo.insert(RelUser(name: "Bob", email: "bob@test.com"))
        let _ = try await repo.insert(RelPost(title: "Alice Post 1", body: "Body 1", relUserId: alice.id))
        let _ = try await repo.insert(RelPost(title: "Alice Post 2", body: "Body 2", relUserId: alice.id))
        let _ = try await repo.insert(RelPost(title: "Bob Post 1", body: "Body 3", relUserId: bob.id))
        let _ = try await repo.insert(RelProfile(bio: "Alice's bio", relUserId: alice.id))

        // Seed tags and junction rows for M2M tests
        let tagSwift = try await repo.insert(RelTag(name: "swift"))
        let tagORM = try await repo.insert(RelTag(name: "orm"))
        let tagDB = try await repo.insert(RelTag(name: "database"))
        // Alice has swift + orm, Bob has swift + database
        let _ = try await repo.insert(RelUserTag(relUserId: alice.id, relTagId: tagSwift.id))
        let _ = try await repo.insert(RelUserTag(relUserId: alice.id, relTagId: tagORM.id))
        let _ = try await repo.insert(RelUserTag(relUserId: bob.id, relTagId: tagSwift.id))
        let _ = try await repo.insert(RelUserTag(relUserId: bob.id, relTagId: tagDB.id))

        try await body(repo)
    }

    // MARK: - HasMany

    @Test("Preload HasMany loads related entities per parent")
    func preloadHasMany() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$posts)
                .orderBy({ $0.name }, .asc)
                .all()

            #expect(users.count == 2)
            #expect(users[0].name == "Alice")
            #expect(users[0].posts.count == 2)
            #expect(users[1].name == "Bob")
            #expect(users[1].posts.count == 1)
        }
    }

    // MARK: - HasOne

    @Test("Preload HasOne loads single related entity")
    func preloadHasOne() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$profile)
                .orderBy({ $0.name }, .asc)
                .all()

            #expect(users.count == 2)
            #expect(users[0].name == "Alice")
            #expect(users[0].profile != nil)
            #expect(users[0].profile?.bio == "Alice's bio")
            #expect(users[1].name == "Bob")
            #expect(users[1].profile == nil)
        }
    }

    // MARK: - BelongsTo

    @Test("Preload BelongsTo loads parent entity")
    func preloadBelongsTo() async throws {
        try await withRelationshipTables { repo in
            let posts = try await repo.query(RelPost.self)
                .preload(\.$relUser)
                .orderBy({ $0.title }, .asc)
                .all()

            #expect(posts.count == 3)
            for post in posts {
                #expect(post.relUser != nil)
            }
            #expect(posts[0].relUser?.name == "Alice")
            #expect(posts[2].relUser?.name == "Bob")
        }
    }

    // MARK: - Chained Preloads

    @Test("Chained preloads load multiple relationships")
    func chainedPreloads() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$posts)
                .preload(\.$profile)
                .orderBy({ $0.name }, .asc)
                .all()

            #expect(users.count == 2)
            // Alice: 2 posts + profile
            #expect(users[0].posts.count == 2)
            #expect(users[0].profile?.bio == "Alice's bio")
            // Bob: 1 post + no profile
            #expect(users[1].posts.count == 1)
            #expect(users[1].profile == nil)
        }
    }

    // MARK: - Preload with Where

    @Test("Preload only runs on filtered parent set")
    func preloadWithWhere() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$posts)
                .where { $0.name == "Alice" }
                .all()

            #expect(users.count == 1)
            #expect(users[0].name == "Alice")
            #expect(users[0].posts.count == 2)
        }
    }

    // MARK: - Empty Result

    @Test("Preload on empty result set does not crash")
    func preloadEmptyResult() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$posts)
                .where { $0.name == "Nobody" }
                .all()

            #expect(users.isEmpty)
        }
    }

    // MARK: - First

    @Test("Preload with first returns single entity with relations")
    func preloadFirst() async throws {
        try await withRelationshipTables { repo in
            let user = try await repo.query(RelUser.self)
                .preload(\.$posts)
                .orderBy({ $0.name }, .asc)
                .first()

            #expect(user != nil)
            #expect(user?.name == "Alice")
            #expect(user?.posts.count == 2)
        }
    }

    // MARK: - Explicit FK

    @Test("First respects a zero limit for models, projections, preloads, and joins")
    func firstWithZeroLimit() async throws {
        try await withRelationshipTables { repo in
            let empty = repo.query(RelUser.self).limit(0)
            let model = try await empty.first()
            let projected = try await empty.select { $0.name }.first()
            let preloaded = try await empty.preload(\.$posts).first()
            let joined = try await empty.join(RelPost.self, on: { $0.left.id == $0.right.relUserId })
                .executeJoin(with: RelPost.self).first()
            #expect(model == nil && projected == nil && preloaded == nil && joined == nil)
        }
    }

    @Test("Preload with explicit FK override")
    func preloadExplicitFK() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$posts, foreignKey: "relUserId")
                .orderBy({ $0.name }, .asc)
                .all()

            #expect(users.count == 2)
            #expect(users[0].posts.count == 2)
            #expect(users[1].posts.count == 1)
        }
    }

    @Test("Lazy has-many and has-one loaders take the foreign key as a property name or a column, as preload does")
    func lazyLoaderForeignKeyForms() async throws {
        let repo = try await TestDatabase.sharedRepo()
        try await DeclWriter.createTables(repo)
        let ana = try await repo.insert(DeclWriter(name: "Ana"))
        _ = try await repo.insert(DeclEssay(title: "One", authorId: ana.id))
        _ = try await repo.insert(DeclBio(text: "Ana's", authorId: ana.id))

        for key in ["holderId", "author_id"] {
            let essays = try await ana.loadHasMany(EssayWithAlias.self, foreignKey: key, using: repo)
            #expect(essays.map(\.title) == ["One"])
            let essay = try #require(try await ana.loadHasOne(EssayWithAlias.self, foreignKey: key, using: repo))
            let author = try await essay.loadBelongsTo(DeclWriter.self, foreignKey: key, using: repo)
            #expect(author?.id == ana.id)
        }
        for key in ["authorId", "author_id"] {
            let essays = try await SpectroLazyRelation<[DeclEssay]>.hasManyLoader(parentId: ana.id, foreignKey: key)(repo)
            #expect(essays.map(\.title) == ["One"])
            let bio = try await SpectroLazyRelation<DeclBio?>.hasOneLoader(parentId: ana.id, foreignKey: key)(repo)
            #expect(bio?.text == "Ana's")
        }
    }

    @Test("Preload uses the foreign key declared on the relationship")
    func preloadDeclaredFK() async throws {
        let repo = try await TestDatabase.sharedRepo()
        try await DeclWriter.createTables(repo)
        let ana = try await repo.insert(DeclWriter(name: "Ana"))
        let bo = try await repo.insert(DeclWriter(name: "Bo"))
        for title in ["One", "Two"] { _ = try await repo.insert(DeclEssay(title: title, authorId: ana.id)) }
        _ = try await repo.insert(DeclEssay(title: "Three", authorId: bo.id))
        _ = try await repo.insert(DeclBio(text: "Ana's", authorId: ana.id))

        let writers = try await repo.query(DeclWriter.self).orderBy { $0.name }
            .preload(\.$essays).preload(\.$bio).all()
        #expect(writers.map(\.essays.count) == [2, 1])
        #expect(writers.map { $0.bio?.text } == ["Ana's", nil])

        let essays = try await repo.query(DeclEssay.self).orderBy { $0.title }.preload(\.$writer).all()
        #expect(essays.map { $0.writer?.name } == ["Ana", "Bo", "Ana"])

        // An explicit argument still wins over the declaration.
        let byArgument = try await repo.query(DeclWriter.self).orderBy { $0.name }
            .preload(\.$essays, foreignKey: "authorId").all()
        #expect(byArgument.map(\.essays.count) == [2, 1])
    }

    // MARK: - ManyToMany

    @Test("Preload ManyToMany loads tags for users through junction table")
    func preloadManyToMany() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$tags)
                .orderBy({ $0.name }, .asc)
                .all()

            #expect(users.count == 2)
            // Alice has swift + orm
            #expect(users[0].name == "Alice")
            #expect(users[0].tags.count == 2)
            let aliceTagNames = Set(users[0].tags.map(\.name))
            #expect(aliceTagNames.contains("swift"))
            #expect(aliceTagNames.contains("orm"))
            // Bob has swift + database
            #expect(users[1].name == "Bob")
            #expect(users[1].tags.count == 2)
            let bobTagNames = Set(users[1].tags.map(\.name))
            #expect(bobTagNames.contains("swift"))
            #expect(bobTagNames.contains("database"))
        }
    }

    @Test("ManyToMany with empty junction returns empty arrays")
    func preloadManyToManyEmpty() async throws {
        try await withRelationshipTables { repo in
            // Insert a user with no tags
            let _ = try await repo.insert(RelUser(name: "Charlie", email: "charlie@test.com"))

            let users = try await repo.query(RelUser.self)
                .preload(\.$tags)
                .where { $0.name == "Charlie" }
                .all()

            #expect(users.count == 1)
            #expect(users[0].name == "Charlie")
            #expect(users[0].tags.isEmpty)
        }
    }

    @Test("ManyToMany with filtered parents only loads matching")
    func preloadManyToManyFiltered() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$tags)
                .where { $0.name == "Alice" }
                .all()

            #expect(users.count == 1)
            #expect(users[0].name == "Alice")
            #expect(users[0].tags.count == 2)
            let tagNames = Set(users[0].tags.map(\.name))
            #expect(tagNames.contains("swift"))
            #expect(tagNames.contains("orm"))
        }
    }

    @Test("ManyToMany chained with other preloads")
    func preloadManyToManyChained() async throws {
        try await withRelationshipTables { repo in
            let users = try await repo.query(RelUser.self)
                .preload(\.$posts)
                .preload(\.$tags)
                .orderBy({ $0.name }, .asc)
                .all()

            #expect(users.count == 2)
            // Alice: 2 posts + 2 tags
            #expect(users[0].posts.count == 2)
            #expect(users[0].tags.count == 2)
            // Bob: 1 post + 2 tags
            #expect(users[1].posts.count == 1)
            #expect(users[1].tags.count == 2)
        }
    }
}
}
