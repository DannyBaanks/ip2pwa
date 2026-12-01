// Wire format of ipwa.bridge.v1 and strict argument readers. Foundation-only.
import Foundation

public struct BridgeRequest: Sendable {
    public let id: Int
    public let cap: String
    public let method: String
    public let args: [String: AnyJSON]
}

/// Minimal JSON value type so arguments are never passed around as `Any`.
public enum AnyJSON: Sendable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([AnyJSON]), object([String: AnyJSON])

    public init(_ any: Any) throws {
        switch any {
        case is NSNull: self = .null
        #if canImport(Darwin)
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): self = .bool(n.boolValue)
        #else
        case let b as Bool: self = .bool(b)
        #endif
        case let n as NSNumber: self = .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(try a.map(AnyJSON.init))
        case let o as [String: Any]: self = .object(try o.mapValues(AnyJSON.init))
        default: throw IPWAError(.protocolError, "unsupported JSON value")
        }
    }

    public var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map { $0.foundation }
        case .object(let o): return o.mapValues { $0.foundation }
        }
    }
}

public enum BridgeEnvelope {
    public static let maxMessageBytes = 65_536

    public static func decode(_ body: Any) throws -> BridgeRequest {
        guard let text = body as? String else { throw IPWAError(.protocolError, "body must be a JSON string") }
        guard text.utf8.count <= maxMessageBytes else { throw IPWAError(.protocolError, "message too large") }
        guard let data = text.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IPWAError(.protocolError, "not a JSON object")
        }
        guard Set(obj.keys).isSubset(of: ["v", "id", "cap", "method", "args"]) else { throw IPWAError(.protocolError, "unexpected envelope keys") }
        guard (obj["v"] as? NSNumber)?.intValue == 1 else { throw IPWAError(.version, "bridge protocol version must be 1") }
        guard let id = (obj["id"] as? NSNumber)?.intValue, id > 0,
              let cap = obj["cap"] as? String, cap.count <= 64,
              let method = obj["method"] as? String, method.count <= 64,
              let rawArgs = obj["args"] as? [String: Any] else {
            throw IPWAError(.protocolError, "envelope fields missing or mistyped")
        }
        let args = try rawArgs.mapValues(AnyJSON.init)
        return BridgeRequest(id: id, cap: cap, method: method, args: args)
    }

    public static func ok(id: Int, result: [String: Any]) -> String {
        encode(["v": 1, "id": id, "ok": true, "result": result])
    }

    public static func error(id: Int, _ e: IPWAError) -> String {
        encode(["v": 1, "id": id, "ok": false, "error": ["code": e.code.rawValue, "message": e.message]])
    }

    public static func encode(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return #"{"v":1,"id":0,"ok":false,"error":{"code":"IPWA_E_PROTOCOL","message":"encode failed"}}"# }
        return s
    }
}

/// Strict typed access to call arguments: unknown keys are rejected.
public struct Args: Sendable {
    public let raw: [String: AnyJSON]
    public init(_ raw: [String: AnyJSON]) { self.raw = raw }

    public func only(_ keys: Set<String>) throws {
        let extra = Set(raw.keys).subtracting(keys)
        if !extra.isEmpty { throw IPWAError(.invalidArgs, "unexpected argument(s): \(extra.sorted().joined(separator: ","))") }
    }

    public func double(_ k: String, min: Double, max: Double, optional: Bool = false) throws -> Double? {
        guard let v = raw[k] else {
            if optional { return nil }
            throw IPWAError(.invalidArgs, "\(k) is required")
        }
        guard case .number(let d) = v, d.isFinite, d >= min, d <= max else { throw IPWAError(.invalidArgs, "\(k) must be a number in [\(min), \(max)]") }
        return d
    }

    public func bool(_ k: String) throws -> Bool {
        guard case .bool(let b)? = raw[k] else { throw IPWAError(.invalidArgs, "\(k) must be a boolean") }
        return b
    }

    public func string(_ k: String, maxLength: Int, pattern: String? = nil, optional: Bool = false) throws -> String? {
        guard let v = raw[k] else {
            if optional { return nil }
            throw IPWAError(.invalidArgs, "\(k) is required")
        }
        guard case .string(let s) = v, s.count <= maxLength else { throw IPWAError(.invalidArgs, "\(k) must be a string ≤ \(maxLength)") }
        if let p = pattern, s.range(of: p, options: .regularExpression) == nil { throw IPWAError(.invalidArgs, "\(k) has an invalid format") }
        return s
    }

    public func array(_ k: String, maxItems: Int) throws -> [AnyJSON] {
        guard case .array(let a)? = raw[k], a.count <= maxItems else { throw IPWAError(.invalidArgs, "\(k) must be an array ≤ \(maxItems)") }
        return a
    }
}

/// The compiled-in allowlist. Mirrors ipwa/contracts/bridge.v1.json; a package cannot
/// extend it (the JSON contract inside the package is only used by the JS side).
public enum BridgeContractV1 {
    public static let methods: [String: Set<String>] = [
        "audio.playback": ["load", "play", "pause", "stop", "getState", "seek", "setVolume"],
        "audio.equalizer": ["setEqualizer", "enableEqualizer"],
        "audio.spectrum": ["getSpectrum"],
        "audio.session.background": ["getSession"],
        "files.import": ["pick", "release"],
        "lifecycle.foreground": ["getPhase"],
    ]
    public static let tokenPattern = "^imp_[A-Za-z0-9]{16,64}$"
    public static let defaultTimeout: Duration = .seconds(5)
    /// files.import.pick waits for the user; everything else must be quick.
    public static func timeout(cap: String, method: String) -> Duration {
        cap == "files.import" && method == "pick" ? .seconds(120) : defaultTimeout
    }
}
