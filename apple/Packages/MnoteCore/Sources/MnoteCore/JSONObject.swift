import Foundation

/// A JSON object of the engine's configs: read, change, write back.
public struct JSONObject: @unchecked Sendable {
    // Only value types from `JSONSerialization` are stored.
    private var values: [String: Any]

    public init() { values = [:] }

    private init(_ values: [String: Any]) { self.values = values }

    public init?(_ json: String) {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
            let values = value as? [String: Any]
        else { return nil }
        self.values = values
    }

    public var string: String {
        let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public func object(_ key: String) -> JSONObject? {
        (values[key] as? [String: Any]).map(JSONObject.init)
    }

    public subscript(string key: String) -> String? {
        get { values[key] as? String }
        set { values[key] = newValue }
    }

    public subscript(double key: String) -> Double? {
        get { (values[key] as? NSNumber)?.doubleValue }
        set { values[key] = newValue }
    }

    public subscript(object key: String) -> JSONObject? {
        get { object(key) }
        set { values[key] = newValue?.values }
    }

    /// These values, replaced by those of `other` where it has the same key with the same kind.
    func merging(_ other: JSONObject) -> JSONObject {
        var result = values
        for (key, expected) in values {
            guard let actual = other.values[key] else { continue }
            switch expected {
            case let expected as [String: Any]:
                if let actual = actual as? [String: Any] {
                    result[key] = JSONObject(expected).merging(JSONObject(actual)).values
                }
            case is String where actual is String, is NSNumber where actual is NSNumber:
                result[key] = actual
            default: break
            }
        }
        return JSONObject(result)
    }

    /// Whether every key of `model` is here with a value of the same kind.
    func matches(_ model: JSONObject) -> Bool {
        model.values.allSatisfy { key, expected in
            guard let actual = values[key] else { return false }
            return switch expected {
            case let expected as [String: Any]:
                (actual as? [String: Any]).map {
                    JSONObject($0).matches(JSONObject(expected))
                } ?? false
            case is String: actual is String
            case is NSNumber: actual is NSNumber
            default: true
            }
        }
    }
}
