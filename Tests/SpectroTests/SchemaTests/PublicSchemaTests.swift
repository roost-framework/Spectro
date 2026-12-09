import Foundation
import Testing
import Spectro

// Compiles only if the macro gives a public type public members.
@Schema("pub_users")
public struct PubUser {
    @ID public var id: UUID
    @Column public var name: String
    @SoftDelete public var deletedAt: Date?
}

@EmbeddedSchema
public struct PubAddress {
    @Column public var postalCode: String
}

@Suite("Public schema")
struct PublicSchemaTests {
    @Test("A public @Schema struct conforms with public members")
    func publicSchema() {
        let user = PubUser(name: "Ada")
        #expect(PubUser.tableName == "pub_users")
        #expect(PubUser.softDeleteColumn == "deleted_at")
        #expect(user.name == "Ada")
        #expect(PubAddress.cast(PubAddress()) != nil)
    }
}
