#if RichTerminal
import Foundation
@preconcurrency import Noora
import SpectroCommon

/// Draws a migration executable's JSON Lines stream with Noora, as the SQL-file commands look.
///
/// Text that is not part of the stream is written to standard output unchanged, in order.
enum MigrationStreamRenderer {
    /// Holds the stream's items so a progress step can wait for the line that ends it.
    private final class Feed {
        private var chunks: AsyncStream<Data>.Iterator
        private var reader = MigrationStreamReader()
        private var queue: [MigrationStreamReader.Item] = []
        private var ended = false

        init(_ chunks: AsyncStream<Data>) { self.chunks = chunks.makeAsyncIterator() }

        func next() async -> MigrationStreamReader.Item? {
            while queue.isEmpty {
                if ended { return nil }
                if let chunk = await chunks.next() { queue += reader.feed(chunk) }
                else { ended = true; queue += reader.finish() }
            }
            return queue.removeFirst()
        }

        func pushBack(_ items: [MigrationStreamReader.Item]) { queue = items + queue }
    }

    private struct StreamEnded: Error {}

    private struct Row { let id: String; let status: MigrationStatus; let registered: Bool }

    static func render(_ chunks: AsyncStream<Data>) async {
        let noora = SpectroUI.child
        let feed = Feed(chunks)
        var rows: [Row] = []
        while let item = await feed.next() {
            switch item {
            case .text(let data):
                FileHandle.standardOutput.write(data)
            case .line(.begin):
                break
            case .line(.started(let id, let direction)):
                let (doing, done) = direction == .up ? ("Applying", "Applied") : ("Rolling back", "Rolled back")
                var held: [MigrationStreamReader.Item] = []
                // The step ends with this migration's finished line; anything else waits until then.
                try? await noora.progressStep(
                    message: "\(doing) \(id)", successMessage: "\(done) \(id)",
                    errorMessage: "\(doing) \(id) failed", showSpinner: true
                ) { _ in
                    while let next = await feed.next() {
                        if case .line(.finished(let finished, _, _)) = next, finished == id { return }
                        held.append(next)
                    }
                    throw StreamEnded()
                }
                feed.pushBack(held)
            case .line(.finished):
                break
            // Only a run that succeeded ends with a summary: a status that failed draws no table.
            case .line(.summary("status", _, _)):
                drawStatus(rows, with: noora)
            case .line(.summary(let name, let count, let milliseconds)):
                let up = name == "up"
                if count == 0 {
                    noora.info(.alert(up ? "No pending migrations." : "No migrations to roll back."))
                } else {
                    let migrations = count == 1 ? "1 migration" : "\(count) migrations"
                    noora.success(.alert("\(up ? "Applied" : "Rolled back") \(migrations) in \(format(milliseconds))"))
                }
            case .line(.migration(let id, let status, let registered, _)):
                rows.append(Row(id: id, status: status, registered: registered))
            }
        }
    }

    private static func drawStatus(_ rows: [Row], with noora: Noora) {
        guard !rows.isEmpty else {
            noora.info(.alert("No migrations registered or applied.",
                              takeaways: ["Run \(.command("spectro generate migration <name>")) to create one"]))
            return
        }
        // The ID already holds the name; leaving out a name column keeps IDs whole in narrow terminals.
        let missing = rows.filter { !$0.registered }.count
        var headers: [TableCellStyle] = [.primary("Version"), .primary("Status")]
        if missing > 0 { headers.append(.primary("Note")) }
        let table: [StyledTableRow] = rows.map { row in
            let label = row.status.rawValue.capitalized
            let cell: TableCellStyle = switch row.status {
            case .completed: .success(label)
            case .pending: .warning(label)
            case .failed: .danger(label)
            }
            guard missing > 0 else { return [.plain(row.id), cell] }
            return [.plain(row.id), cell, row.registered ? .plain("") : .danger("missing from this artifact")]
        }
        noora.table(headers: headers, rows: table)
        let completed = rows.filter { $0.status == .completed }.count
        let pending = rows.filter { $0.status == .pending }.count
        let failed = rows.filter { $0.status == .failed }.count
        let summary: TerminalText = "\(rows.count) total: \(.success("\(completed) applied")), \(.accent("\(pending) pending")), \(.danger("\(failed) failed"))"
        if missing == 0 {
            noora.info(.alert(summary))
        } else {
            noora.info(.alert(summary, takeaways: ["\(.danger("\(missing) recorded \(missing == 1 ? "ID is" : "IDs are") missing from this artifact"))"]))
        }
    }

    private static func format(_ milliseconds: Int) -> String {
        milliseconds < 1000 ? "\(milliseconds) ms" : String(format: "%.1f s", Double(milliseconds) / 1000)
    }
}
#endif
