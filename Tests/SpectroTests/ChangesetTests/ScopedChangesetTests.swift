import Foundation
import Testing
@testable import Spectro

@Schema("scoped_docs")
private struct ScopedDoc {
    @ID var id: UUID
    @Column("tenant_key") var ownerId: UUID = UUID()
    @Column var title: String
    @Column var lockVersion: Int = 1
    @SoftDelete var deletedAt: Date?
}

extension DatabaseIntegrationTests {
    @Suite("Scoped changesets")
    struct ScopedChangesetTests {
        @Test func ownerIsBoundAtWriteTime() async throws {
            let repo = try await TestDatabase.sharedRepo()
            try await repo.transaction { tx in
                try await Self.checkWrites(tx)
            }
        }

        private static func checkWrites(_ repo: any Repo) async throws {
            try await repo.executeRawSQL("""
                CREATE TEMP TABLE scoped_docs (
                    id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_key uuid NOT NULL,
                    title text NOT NULL, lock_version integer NOT NULL, deleted_at timestamptz) ON COMMIT DROP
                """)
            let alice = UUID(), bob = UUID()
            let create = try Changeset<ScopedDoc>().putChange(\.title, "Draft")
                .putChange(\.ownerId, bob).scoped(\.ownerId, to: alice)
            let doc = try await repo.insert(create)
            #expect(doc.ownerId == alice)
            let edit = try Changeset(data: doc).putChange(\.title, "First")
                .optimisticLock().scoped(\.ownerId, to: alice)
            let updated = try await repo.update(edit)
            #expect(updated.lockVersion == 2)
            #expect(updated.title == "First")
            do {
                _ = try await repo.update(edit)
                Issue.record("A stale write succeeded")
            } catch SpectroError.staleRecord {}

            let prepared = try Changeset(data: updated).scoped(\.ownerId, to: alice)
                .prepareChanges { _, _ in
                    Changeset(data: updated).putChange(\.ownerId, bob).putChange(\.title, "Prepared")
                }
            let saved = try await repo.update(prepared)
            #expect(saved.ownerId == alice)
            #expect(saved.title == "Prepared")

            // A transfer after reading the record invalidates even an empty edit.
            _ = try await repo.update(Changeset(data: saved).putChange(\.ownerId, bob))
            let empty = try Changeset(data: saved).scoped(\.ownerId, to: alice)
            for write in [empty, empty.putChange(\.title, "Stale owner"), prepared] {
                do {
                    _ = try await repo.update(write)
                    Issue.record("The previous owner still had access")
                } catch SpectroError.notFound {}
            }
            #expect(try await repo.reload(saved)?.title == "Prepared")
            let current = try await repo.update(Changeset(data: saved).scoped(\.ownerId, to: bob))
            #expect(current.ownerId == bob)
            try await repo.delete(ScopedDoc.self, id: doc.id)
            do {
                _ = try await repo.update(Changeset(data: current).scoped(\.ownerId, to: bob))
                Issue.record("A deleted record was returned")
            } catch SpectroError.notFound {}
        }
    }
}
