import Foundation
import SpectroCommon

/// Splits a migration executable's standard output into stream lines and text to pass through.
///
/// The output is a JSON Lines stream only if its first line is a `begin` line of the
/// protocol this reader knows. Otherwise, as from an executable built against an older
/// Spectro or a wrapper that prints first, every byte passes through unchanged as it
/// arrives. Within a stream, a line that is not JSON passes through as text, and a JSON
/// object of an unknown `type` is skipped, as the protocol asks of readers; a known
/// type that does not decode passes through as text.
struct MigrationStreamReader {
    enum Item: Equatable, Sendable {
        case line(MigrationStreamLine)
        case text(Data)
    }

    /// A first line longer than this is not a `begin` line; stop holding output back.
    static let firstLineLimit = 64 * 1024

    private enum State { case undecided, stream, text }
    private var state = State.undecided
    private var buffer = Data()

    /// Consumes a chunk of output and returns what is complete so far.
    mutating func feed(_ chunk: Data) -> [Item] {
        switch state {
        case .text:
            return chunk.isEmpty ? [] : [.text(chunk)]
        case .undecided:
            buffer.append(chunk)
            guard let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) else {
                if buffer.count > Self.firstLineLimit { return passThrough() }
                return []
            }
            let first = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            guard let begin = try? MigrationStreamLine(jsonLine: first),
                  case .begin(MigrationStreamLine.protocolVersion, _) = begin else {
                return passThrough()
            }
            state = .stream
            let rest = Data(buffer[buffer.index(after: newline)...])
            buffer = Data()
            return [.line(begin)] + feed(rest)
        case .stream:
            buffer.append(chunk)
            var items: [Item] = []
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[buffer.startIndex...newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                if let item = Self.classify(line) { items.append(item) }
            }
            return items
        }
    }

    /// Returns what remains once the output has ended.
    mutating func finish() -> [Item] {
        defer { buffer = Data() }
        guard !buffer.isEmpty else { return [] }
        switch state {
        case .undecided, .text: return [.text(buffer)]
        case .stream: return Self.classify(buffer).map { [$0] } ?? []
        }
    }

    private mutating func passThrough() -> [Item] {
        state = .text
        defer { buffer = Data() }
        return [.text(buffer)]
    }

    private static let knownTypes: Set = ["begin", "started", "finished", "summary", "migration"]

    /// A stream line, nothing for an unknown line type, or the line itself as text.
    private static func classify(_ line: Data) -> Item? {
        var trimmed = line
        if trimmed.last == UInt8(ascii: "\n") { trimmed.removeLast() }
        if trimmed.last == UInt8(ascii: "\r") { trimmed.removeLast() }
        if let decoded = try? MigrationStreamLine(jsonLine: String(decoding: trimmed, as: UTF8.self)) {
            return .line(decoded)
        }
        if let object = try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any],
           let type = object["type"] as? String, !knownTypes.contains(type) {
            return nil
        }
        return .text(line)
    }
}
