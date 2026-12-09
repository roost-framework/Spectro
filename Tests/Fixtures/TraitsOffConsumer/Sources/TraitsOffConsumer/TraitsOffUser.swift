import Foundation
import Spectro
import SpectroMigrations

/// A public schema in another module: it compiles only if the macro's members are public too.
@Schema("traits_off_users")
public struct TraitsOffUser {
    @ID public var id: UUID
    @Column public var name: String
}
