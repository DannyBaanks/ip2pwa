// Typed errors shared with the JS runtime (ipwa/runtime/errors.js). Codes are the wire format.

public enum IPWAErrorCode: String, Sendable, CaseIterable {
    case invalidArgs = "IPWA_E_INVALID_ARGS"
    case capabilityUnavailable = "IPWA_E_CAPABILITY_UNAVAILABLE"
    case permissionDenied = "IPWA_E_PERMISSION_DENIED"
    case methodDenied = "IPWA_E_METHOD_DENIED"
    case timeout = "IPWA_E_TIMEOUT"
    case cancelled = "IPWA_E_CANCELLED"
    case protocolError = "IPWA_E_PROTOCOL"
    case nativeFailure = "IPWA_E_NATIVE_FAILURE"
    case originDenied = "IPWA_E_ORIGIN_DENIED"
    case version = "IPWA_E_VERSION"
    // package
    case integrity = "IPWA_E_HASH_MISMATCH"
    case unlisted = "IPWA_E_UNLISTED_ENTRY"
    case missing = "IPWA_E_MISSING_ENTRY"
    case path = "IPWA_E_PATH"
    case pin = "IPWA_E_PIN_MISMATCH"
}

public struct IPWAError: Error, Sendable, CustomStringConvertible {
    public let code: IPWAErrorCode
    public let message: String
    public init(_ code: IPWAErrorCode, _ message: String) {
        self.code = code
        // never echo unbounded text back over the bridge
        self.message = String(message.prefix(256))
    }
    public var description: String { "\(code.rawValue): \(message)" }
}
