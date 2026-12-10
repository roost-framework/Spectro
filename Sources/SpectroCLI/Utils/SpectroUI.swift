#if RichTerminal
@preconcurrency import Noora
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum SpectroUI {
    #if RichTerminal
    static let theme = Theme(
        primary: "6C63FF",
        secondary: "A78BFA",
        muted: "6B7280",
        accent: "F59E0B",
        danger: "EF4444",
        success: "10B981",
        info: "3B82F6",
        selectedRowText: "FFFFFF",
        selectedRowBackground: "4C1D95"
    )
    static let noora = Noora(theme: theme)

    /// Progress on standard error, for steps around another program's standard output.
    ///
    /// It leaves signal handling alone: the migration launcher forwards signals to its child.
    static let status = Noora(
        theme: theme,
        terminal: Terminal(isInteractive: isatty(STDERR_FILENO) != 0,
                           isColored: isatty(STDERR_FILENO) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil,
                           signalBehavior: .none),
        standardPipelines: StandardPipelines(output: StandardErrorPipeline())
    )

    /// Draws a launched migration executable's progress on standard output.
    ///
    /// It leaves signal handling alone: the migration launcher forwards signals to its child.
    static let child = Noora(theme: theme, terminal: Terminal(signalBehavior: .none))
    #else
    static let noora = PlainTerminal()

    /// Progress on standard error, for steps around another program's standard output.
    static let status = PlainTerminal(progressToStandardError: true)
    #endif

    // MARK: - Fun Messages

    static let migrationCreatedMessages = [
        "Fresh migration dropped.",
        "New migration, who dis?",
        "New migration ready for takeoff!",
        "Migration created!",
    ]

    static let migrationAppliedMessages = [
        "Migration applied!",
        "Migration complete. All systems go!",
        "Migration applied successfully.",
        "Smooth — migration applied.",
    ]

    static let rollbackAppliedMessages = [
        "Rollback complete.",
        "Rolled back successfully.",
        "Rollback done.",
        "Rollback complete.",
    ]

    static func randomMigrationCreated() -> String {
        migrationCreatedMessages.randomElement()!
    }

    static func randomMigrationApplied() -> String {
        migrationAppliedMessages.randomElement()!
    }

    static func randomRollbackApplied() -> String {
        rollbackAppliedMessages.randomElement()!
    }
}
