import Foundation
import Testing
import SpectroCommon
@testable import SpectroCLI

@Suite("Migration stream reader")
struct MigrationStreamReaderTests {
    typealias Item = MigrationStreamReader.Item
    let begin = #"{"type":"begin","protocol":1,"command":"up"}"#
    let started = #"{"type":"started","id":"1700000000_a","direction":"up"}"#
    let finished = #"{"type":"finished","id":"1700000000_a","direction":"up","durationMs":12}"#
    let summary = #"{"type":"summary","command":"up","count":1,"durationMs":20}"#

    /// Feeds `text` in chunks of `size` bytes and returns everything the reader produced.
    private func read(_ text: String, chunk size: Int = .max) -> [Item] {
        var reader = MigrationStreamReader()
        let bytes = Array(text.utf8)
        var items: [Item] = []
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + size)
            items += reader.feed(Data(bytes[start..<end]))
            start = end
        }
        return items + reader.finish()
    }

    private func text(_ items: [Item]) -> String {
        items.map { if case .text(let data) = $0 { String(decoding: data, as: UTF8.self) } else { "<line>" } }.joined()
    }

    @Test("A stream decodes line by line, however the output is chunked", arguments: [1, 7, 4096])
    func stream(size: Int) {
        let items = read([begin, started, finished, summary].joined(separator: "\n") + "\n", chunk: size)
        #expect(items == [
            .line(.begin(protocol: 1, command: "up")), .line(.started(id: "1700000000_a", direction: .up)),
            .line(.finished(id: "1700000000_a", direction: .up, durationMs: 12)),
            .line(.summary(command: "up", count: 1, durationMs: 20)),
        ])
    }

    @Test("Plain text from an older executable passes through unchanged", arguments: [1, 5, 4096])
    func plainText(size: Int) {
        let output = "Migrations applied.\nwith a partial line"
        let items = read(output, chunk: size)
        #expect(text(items) == output)
        #expect(!items.contains { if case .line = $0 { true } else { false } })
    }

    @Test("Text before begin turns the whole output into text, JSON included")
    func textBeforeBegin() {
        let output = "Starting the app…\n\(begin)\n\(summary)\n"
        let items = read(output, chunk: 3)
        #expect(text(items) == output)
    }

    @Test("A begin line of another protocol version is text")
    func otherProtocol() {
        let output = #"{"type":"begin","protocol":2,"command":"up"}"# + "\n\(summary)\n"
        #expect(text(read(output)) == output)
    }

    @Test("A malformed line mid-stream passes through as text; unknown types are skipped")
    func malformed() {
        let items = read([begin, "not json at all", #"{"type":"progress","percent":50}"#,
                          #"{"type":"started"}"#, summary, "trailing without newline"].joined(separator: "\n"))
        #expect(items == [
            .line(.begin(protocol: 1, command: "up")),
            .text(Data("not json at all\n".utf8)),
            .text(Data((#"{"type":"started"}"# + "\n").utf8)),
            .line(.summary(command: "up", count: 1, durationMs: 20)),
            .text(Data("trailing without newline".utf8)),
        ])
    }

    @Test("Every line type round-trips through its JSON line")
    func roundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000.5)
        let lines: [MigrationStreamLine] = [
            .begin(protocol: 1, command: "status"), .started(id: "1700000000_a", direction: .down),
            .finished(id: "1700000000_a", direction: .down, durationMs: 3), .summary(command: "down", count: 1, durationMs: 4),
            .migration(id: "1700000000_a", status: .completed, registered: true, appliedAt: date),
            .migration(id: "1700000001_b", status: .pending, registered: false, appliedAt: nil),
        ]
        for line in lines {
            let json = line.jsonLine()
            #expect(!json.contains("\n"))
            #expect(try MigrationStreamLine(jsonLine: json) == line, "\(json)")
        }
        #expect(lines[0].jsonLine() == #"{"type":"begin","protocol":1,"command":"status"}"#)
        #expect(lines[2].jsonLine() == #"{"type":"finished","id":"1700000000_a","direction":"down","durationMs":3}"#)
        #expect(lines[5].jsonLine() == #"{"type":"migration","id":"1700000001_b","status":"pending","registered":false}"#)
        #expect(lines[4].jsonLine().contains(#""appliedAt":"2023-11-14T22:13:20.500Z""#))
        #expect(!lines[5].jsonLine().contains("appliedAt"))
        #expect(throws: (any Error).self) { try MigrationStreamLine(jsonLine: #"{"type":"progress"}"#) }
        #expect(try MigrationStreamLine(jsonLine: #"{"type":"summary","command":"up","count":0,"durationMs":1,"extra":true}"#)
                == .summary(command: "up", count: 0, durationMs: 1))
    }
}
