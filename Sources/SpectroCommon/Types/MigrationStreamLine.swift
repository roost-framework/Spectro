import Foundation

/// One line of a migration executable's machine-readable output.
///
/// With `--format json`, or `SPECTRO_MIGRATION_FORMAT=json` when the option is
/// absent, `up`, `down`, and `status` write JSON Lines to standard output: one
/// object per line, each with a `type` field, and nothing else. The first line is
/// always ``begin(protocol:command:)``. Errors still go to standard error, and the
/// exit status is the same as in text mode. Encode and decode a line with
/// ``init(jsonLine:)`` and ``jsonLine()``, or with any `Encoder` and `Decoder`.
///
/// Readers ignore lines whose `type` they do not know, and fields they do not know;
/// a later protocol version adds lines and fields without changing these.
public enum MigrationStreamLine: Sendable, Hashable, Codable {
    /// The protocol version this library writes.
    public static let protocolVersion = 1
    /// The environment variable that selects the output format when `--format` is absent.
    public static let formatVariable = "SPECTRO_MIGRATION_FORMAT"

    /// `{"type":"begin","protocol":1,"command":"up"}`: the stream's first line.
    /// `command` is `up`, `down`, or `status`.
    case begin(protocol: Int, command: String)
    /// `{"type":"started","id":"…","direction":"up"}`: a migration is about to run.
    case started(id: String, direction: MigrationDirection)
    /// `{"type":"finished","id":"…","direction":"up","durationMs":12}`: a migration committed.
    case finished(id: String, direction: MigrationDirection, durationMs: Int)
    /// `{"type":"summary","command":"up","count":2,"durationMs":25}`: the last line of a
    /// successful run, so a stream without it is one that failed. `count` is the migrations
    /// run, zero when there was nothing to do; for `status`, the `migration` lines written.
    case summary(command: String, count: Int, durationMs: Int)
    /// `{"type":"migration","id":"…","status":"completed","registered":true,"appliedAt":"…"}`:
    /// one line per migration in `status`, registered ones first in ID order, then applied
    /// IDs missing from the executable (`registered` false). `status` is `pending`,
    /// `completed`, or `failed`; `appliedAt`, an ISO 8601 time, is present for completed ones.
    case migration(id: String, status: MigrationStatus, registered: Bool, appliedAt: Date?)

    /// Decodes one line of the stream.
    public init(jsonLine: String) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(jsonLine.utf8))
    }

    /// Encodes the line as one line of JSON, without its line break, with `type` first
    /// and the other fields in the order documented on each case.
    public func jsonLine() -> String {
        var fields: [(String, String)] = []
        func add(_ key: String, _ value: some Encodable) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            // Strings, integers and Booleans always encode.
            fields.append((key, (try? String(decoding: encoder.encode(value), as: UTF8.self)) ?? "null"))
        }
        switch self {
        case .begin(let version, let command):
            add("type", "begin"); add("protocol", version); add("command", command)
        case .started(let id, let direction):
            add("type", "started"); add("id", id); add("direction", direction.rawValue)
        case .finished(let id, let direction, let durationMs):
            add("type", "finished"); add("id", id); add("direction", direction.rawValue); add("durationMs", durationMs)
        case .summary(let command, let count, let durationMs):
            add("type", "summary"); add("command", command); add("count", count); add("durationMs", durationMs)
        case .migration(let id, let status, let registered, let appliedAt):
            add("type", "migration"); add("id", id); add("status", status.rawValue); add("registered", registered)
            if let appliedAt { add("appliedAt", Self.formatDate(appliedAt)) }
        }
        return "{" + fields.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
    }

    private enum Key: String, CodingKey {
        case type, `protocol`, command, id, direction, durationMs, count, status, registered, appliedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "begin":
            self = .begin(protocol: try c.decode(Int.self, forKey: .protocol), command: try c.decode(String.self, forKey: .command))
        case "started":
            self = .started(id: try c.decode(String.self, forKey: .id),
                            direction: try c.decode(MigrationDirection.self, forKey: .direction))
        case "finished":
            self = .finished(id: try c.decode(String.self, forKey: .id),
                             direction: try c.decode(MigrationDirection.self, forKey: .direction),
                             durationMs: try c.decode(Int.self, forKey: .durationMs))
        case "summary":
            self = .summary(command: try c.decode(String.self, forKey: .command), count: try c.decode(Int.self, forKey: .count),
                            durationMs: try c.decode(Int.self, forKey: .durationMs))
        case "migration":
            let raw = try c.decode(String.self, forKey: .status)
            guard let status = MigrationStatus(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(forKey: .status, in: c, debugDescription: "Unknown status \(raw)")
            }
            var appliedAt: Date?
            if let text = try c.decodeIfPresent(String.self, forKey: .appliedAt) {
                guard let date = Self.parseDate(text) else {
                    throw DecodingError.dataCorruptedError(forKey: .appliedAt, in: c, debugDescription: "Not ISO 8601: \(text)")
                }
                appliedAt = date
            }
            self = .migration(id: try c.decode(String.self, forKey: .id), status: status,
                              registered: try c.decode(Bool.self, forKey: .registered), appliedAt: appliedAt)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown line type \(type)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .begin(let version, let command):
            try c.encode("begin", forKey: .type)
            try c.encode(version, forKey: .protocol)
            try c.encode(command, forKey: .command)
        case .started(let id, let direction):
            try c.encode("started", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(direction, forKey: .direction)
        case .finished(let id, let direction, let durationMs):
            try c.encode("finished", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(direction, forKey: .direction)
            try c.encode(durationMs, forKey: .durationMs)
        case .summary(let command, let count, let durationMs):
            try c.encode("summary", forKey: .type)
            try c.encode(command, forKey: .command)
            try c.encode(count, forKey: .count)
            try c.encode(durationMs, forKey: .durationMs)
        case .migration(let id, let status, let registered, let appliedAt):
            try c.encode("migration", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(status.rawValue, forKey: .status)
            try c.encode(registered, forKey: .registered)
            if let appliedAt { try c.encode(Self.formatDate(appliedAt), forKey: .appliedAt) }
        }
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
