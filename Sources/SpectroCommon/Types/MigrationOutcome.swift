/// The direction a migration ran in.
public enum MigrationDirection: String, Sendable, Hashable, CaseIterable, Codable {
    /// The migration's forward SQL ran and the ledger recorded it as completed.
    case up
    /// The migration's rollback SQL ran and the ledger recorded it as pending.
    case down
}

/// One migration that a run applied or rolled back.
///
/// A run returns one value per migration it executed, in execution order, and
/// reports the same value in ``MigrationEvent/finished(_:)`` as soon as the
/// migration and its ledger update have committed.
public struct MigrationOutcome: Sendable, Hashable {
    /// The full migration ID, the ledger's `version`.
    public let id: String
    /// Whether the migration was applied or rolled back.
    public let direction: MigrationDirection
    /// The time from starting the migration's SQL to committing its ledger update.
    public let duration: Duration

    /// Creates an outcome value.
    public init(id: String, direction: MigrationDirection, duration: Duration) {
        self.id = id
        self.direction = direction
        self.duration = duration
    }
}

/// Progress reported while a migration run is in flight.
///
/// For each migration the run executes, ``started(id:direction:)`` comes first.
/// ``finished(_:)`` follows once the migration has committed; a migration that
/// fails has no `finished` event, and the run throws its error.
public enum MigrationEvent: Sendable, Hashable {
    /// The run is about to execute this migration's SQL.
    case started(id: String, direction: MigrationDirection)
    /// The migration and its ledger update committed.
    case finished(MigrationOutcome)
}
