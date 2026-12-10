#if Migrations
import Foundation
import Testing
import Spectro
import SpectroCommon
@testable import SpectroMigrations

/// Collects the lines a command writes.
// The lock guards every access to `lines`, so sharing the buffer across tasks is safe.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    var write: @Sendable (String) -> Void { { line in self.lock.withLock { self.lines.append(line) } } }
}

extension DatabaseIntegrationTests {
    @Suite("Migration command output")
    struct MigrationCommandOutputTests {
        struct First: Migration {
            static let id = "1950000000_command_output_first"
            var change: MigrationPlan { CreateTable("command_output_first") { $0.column("id", .integer).primaryKey() } }
        }
        struct Second: Migration {
            static let id = "1950000001_command_output_second"
            var change: MigrationPlan { CreateTable("command_output_second") { $0.column("id", .integer).primaryKey() } }
        }
        static let gone = "1949999999_command_output_gone"

        let registry = MigrationRegistry { First(); Second() }
        let configuration: @Sendable () throws -> DatabaseConfiguration = {
            DatabaseConfiguration(hostname: TestDatabase.hostname, port: TestDatabase.port, username: TestDatabase.username,
                                  password: TestDatabase.password, database: TestDatabase.database,
                                  maxConnectionsPerEventLoop: 1, numberOfThreads: 1)
        }

        private func command(_ arguments: [String], environment: [String: String] = [:]) async -> (code: Int32, lines: [String]) {
            let lines = Lines()
            let env = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
                .filter { $0.key != MigrationStreamLine.formatVariable || environment[$0.key] != nil }
            let code = await MigrationCommand.run(arguments: arguments, migrations: registry,
                                                  configuration: configuration, environment: env, output: lines.write)
            return (code, lines.all)
        }

        /// Decodes every line, failing the test on any line that is not part of the stream.
        private func decode(_ lines: [String]) throws -> [MigrationStreamLine] {
            try lines.map { try MigrationStreamLine(jsonLine: $0) }
        }

        @Test("JSON Lines: up, status and down write only decodable lines, starting with begin")
        func jsonStream() async throws {
            try await reset()
            do {
                let up = await command(["up", "--format", "json"])
                #expect(up.code == 0)
                let applied = try decode(up.lines)
                #expect(applied.count == 6, "\(up.lines)")
                #expect(applied.first == .begin(protocol: 1, command: "up"))
                #expect(applied[1] == .started(id: First.id, direction: .up))
                guard case .finished(First.id, .up, let ms)? = applied.dropFirst(2).first else {
                    Issue.record("Expected First to finish: \(up.lines)"); return
                }
                #expect(ms >= 0)
                #expect(applied[3] == .started(id: Second.id, direction: .up))
                guard case .finished(Second.id, .up, _) = applied[4], case .summary("up", 2, _) = applied[5] else {
                    Issue.record("Unexpected stream: \(up.lines)"); return
                }
                #expect(up.lines.allSatisfy { !$0.contains("\n") })

                let idle = try decode(await command(["up"], environment: [MigrationStreamLine.formatVariable: "json"]).lines)
                guard idle.count == 2, idle[0] == .begin(protocol: 1, command: "up"), case .summary("up", 0, _) = idle[1] else {
                    Issue.record("Unexpected idle stream: \(idle)"); return
                }

                let db = try DatabaseConnection(configuration: configuration())
                try await db.executeUpdate(sql: "INSERT INTO schema_migrations (version, name, status) VALUES ($1, 'gone', 'completed')",
                                           parameters: [.init(string: Self.gone)])
                await db.shutdown()
                let status = try decode(await command(["status"], environment: [MigrationStreamLine.formatVariable: "json"]).lines)
                #expect(status.first == .begin(protocol: 1, command: "status"))
                // The summary counts the migration lines, and only a status that succeeded has one.
                if case .summary("status", status.count - 2, _)? = status.last {} else { Issue.record("Unexpected \(String(describing: status.last))") }
                let mine = status.filter {
                    if case .migration(let id, _, _, _) = $0 { return id.contains("_command_output_") }
                    return false
                }
                #expect(mine.count == 3, "\(status)")
                for (index, id) in [First.id, Second.id].enumerated() {
                    guard case .migration(id, .completed, true, let appliedAt?) = mine[index] else {
                        Issue.record("Unexpected \(mine[index])"); continue
                    }
                    #expect(abs(appliedAt.timeIntervalSinceNow) < 600)
                }
                guard case .migration(Self.gone, .completed, false, _) = mine[2] else {
                    Issue.record("Expected the missing ID last: \(mine)"); return
                }

                let down = try decode(await command(["down", "--step", "1", "--format", "json"]).lines)
                guard down.count == 4, down[0] == .begin(protocol: 1, command: "down"),
                      down[1] == .started(id: Second.id, direction: .down),
                      case .finished(Second.id, .down, _) = down[2], case .summary("down", 1, _) = down[3] else {
                    Issue.record("Unexpected rollback stream: \(down)"); return
                }
                let zero = try decode(await command(["down", "--step", "0", "--format", "json"]).lines)
                #expect(zero == [.begin(protocol: 1, command: "down"), .summary(command: "down", count: 0, durationMs: 0)])

                let pending = try decode(await command(["status", "--format", "json"]).lines)
                #expect(pending.contains(.migration(id: Second.id, status: .pending, registered: true, appliedAt: nil)))
            } catch {
                try await reset()
                throw error
            }
            try await reset()
        }

        @Test("The option wins over the variable, and an unknown variable value means text")
        func formatSelection() async throws {
            try await reset()
            let json = [MigrationStreamLine.formatVariable: "json"]
            let text = await command(["status", "--format", "text"], environment: json)
            #expect(text.lines.first?.range(of: "^ID +STATUS$", options: .regularExpression) != nil, "\(text.lines)")
            let unknown = await command(["status"], environment: [MigrationStreamLine.formatVariable: "yaml"])
            #expect(unknown.lines.first?.range(of: "^ID +STATUS$", options: .regularExpression) != nil, "\(unknown.lines)")
            let invalid = await command(["status", "--format", "yaml"])
            #expect(invalid.code != 0)
            #expect(invalid.lines.isEmpty)
            let plan = await command(["plan"], environment: json)
            #expect(plan.lines.first?.hasPrefix("-- Registered migrations") == true)
            try await reset()
        }

        @Test("A failed JSON run stops after the last committed migration and writes the error to standard error")
        func jsonFailure() async throws {
            struct Broken: Migration {
                static let id = "1950000003_command_output_broken"
                var change: MigrationPlan { SQL(up: "SELECT 1/0", down: "SELECT 1") }
            }
            try await reset()
            let lines = Lines()
            let code = await MigrationCommand.run(arguments: ["up", "--format", "json"], migrations: MigrationRegistry { First(); Broken() },
                                                  configuration: configuration, output: lines.write)
            try await reset()
            #expect(code != 0)
            let stream = try decode(lines.all)
            #expect(stream.count == 4, "\(lines.all)")
            #expect(stream.last == .started(id: Broken.id, direction: .up))
        }

        private func reset() async throws {
            let db = try DatabaseConnection(configuration: configuration())
            try await MigrationManager(connection: db).ensureMigrationTableExists()
            try await db.executeUpdate(sql: "DROP TABLE IF EXISTS command_output_first, command_output_second")
            try await db.executeUpdate(sql: "DELETE FROM schema_migrations WHERE version LIKE '19%_command_output_%'")
            await db.shutdown()
        }

        /// Matches `Applied <id> (<n> ms)` and the like, with any duration.
        private func matches(_ line: String, _ verb: String, _ id: String) -> Bool {
            line.range(of: "^\(verb) \(id) \\([0-9.]+ m?s\\)$", options: .regularExpression) != nil
        }

        @Test("up, status and down print one line per migration and a summary")
        func lifecycle() async throws {
            try await reset()
            do {
                let pending = await command(["status"])
                #expect(pending.code == 0)
                let header = try #require(pending.lines.first)
                #expect(header.range(of: "^ID +STATUS$", options: .regularExpression) != nil, "\(pending.lines)")
                let statusColumn = try #require(header.range(of: "STATUS")).lowerBound.utf16Offset(in: header)
                let rows = pending.lines.filter { $0.contains("_command_output_") }
                #expect(rows == [
                    First.id.padding(toLength: statusColumn, withPad: " ", startingAt: 0) + "pending",
                    Second.id.padding(toLength: statusColumn, withPad: " ", startingAt: 0) + "pending",
                ])

                let up = await command(["up"])
                #expect(up.code == 0)
                #expect(up.lines.count == 3, "\(up.lines)")
                #expect(matches(up.lines[0], "Applied", First.id), "\(up.lines)")
                #expect(matches(up.lines[1], "Applied", Second.id), "\(up.lines)")
                #expect(up.lines[2].range(of: "^Applied 2 migrations in [0-9.]+ m?s\\.$", options: .regularExpression) != nil,
                        "\(up.lines)")

                let again = await command(["up"])
                #expect(again.code == 0)
                #expect(again.lines == ["No pending migrations."])

                let db = try DatabaseConnection(configuration: configuration())
                try await db.executeUpdate(sql: "INSERT INTO schema_migrations (version, name, status) VALUES ($1, 'gone', 'completed')",
                                           parameters: [.init(string: Self.gone)])
                await db.shutdown()
                let status = await command(["status"])
                #expect(status.code == 0)
                let width = try #require(status.lines.first?.range(of: "STATUS")).lowerBound.utf16Offset(in: status.lines[0])
                func row(_ id: String, _ rest: String) -> String { id.padding(toLength: width, withPad: " ", startingAt: 0) + rest }
                #expect(status.lines.contains(row(First.id, "completed")), "\(status.lines)")
                #expect(status.lines.contains(row(Second.id, "completed")), "\(status.lines)")
                #expect(status.lines.contains(row(Self.gone, "completed  missing from this artifact")), "\(status.lines)")

                let down = await command(["down", "--step", "1"])
                #expect(down.code == 0)
                #expect(down.lines.count == 2, "\(down.lines)")
                #expect(matches(down.lines[0], "Rolled back", Second.id), "\(down.lines)")
                #expect(down.lines[1].range(of: "^Rolled back 1 migration in [0-9.]+ m?s\\.$", options: .regularExpression) != nil,
                        "\(down.lines)")

                let zero = await command(["down", "--step", "0"])
                #expect(zero.code == 0)
                #expect(zero.lines == ["No migrations to roll back."])
            } catch {
                try await reset()
                throw error
            }
            try await reset()
        }

        @Test("A failed up reports the migrations that committed and exits non-zero")
        func failure() async throws {
            struct Broken: Migration {
                static let id = "1950000003_command_output_broken"
                var change: MigrationPlan { SQL(up: "SELECT 1/0", down: "SELECT 1") }
            }
            try await reset()
            let lines = Lines()
            let code = await MigrationCommand.run(arguments: ["up"], migrations: MigrationRegistry { First(); Broken() },
                                                  configuration: configuration, output: lines.write)
            try await reset()
            #expect(code != 0)
            #expect(lines.all.count == 1, "\(lines.all)")
            #expect(lines.all.first.map { matches($0, "Applied", First.id) } == true, "\(lines.all)")
        }
    }
}
#endif
