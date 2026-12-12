/// Represents a single row from a grouped aggregate query.
///
/// `group` maps each GROUP BY column name to its value (as a string).
/// `value` holds the aggregate result (e.g., SUM, AVG) for that group.
public struct GroupedValue<Value: Sendable>: Sendable {
    public let group: [String: String]
    public let value: Value?
}

/// A grouped aggregate returned as a floating-point value.
public typealias GroupedResult = GroupedValue<Double>
