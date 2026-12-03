// Same rules as tools/ipwa/lib/zip.mjs + ipwa/runtime/manifest.js, transcribed for the host.

public enum PackageRules {
    public static let topLevel: Set<String> = ["manifest.json", "integrity.sha256", "web", "wasm", "native", "contracts", "resources", "provenance", "evidence"]
    public static let supportedFormat = (major: 0, minor: 1)

    /// Validates a package-relative path. Returns its segments.
    public static func segments(of path: String) throws -> [Substring] {
        func bad(_ why: String) -> IPWAError { IPWAError(.path, "illegal path \(path): \(why)") }
        if path.isEmpty || path.utf8.count > 240 { throw bad("empty or too long") }
        if path.hasPrefix("/") || path.hasSuffix("/") { throw bad("absolute or directory") }
        for scalar in path.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f || "\\:*?\"<>|".unicodeScalars.contains(scalar) { throw bad("forbidden character") }
        }
        let segs = path.split(separator: "/", omittingEmptySubsequences: false)
        if segs.count > 16 { throw bad("too deep") }
        for s in segs where s.isEmpty || s == "." || s == ".." || s.hasSuffix(" ") || s.hasSuffix(".") {
            throw bad("bad segment")
        }
        guard let first = segs.first, topLevel.contains(String(first)) else { throw bad("not in the IPWA layout") }
        return segs
    }

    /// Parses integrity.sha256 ("<64 hex>  <path>\n", byte-sorted, unique, LF only).
    public static func parseIntegrity(_ text: String) throws -> [String: String] {
        guard !text.isEmpty, text.hasSuffix("\n"), !text.contains("\r") else {
            throw IPWAError(.integrity, "integrity.sha256 malformed")
        }
        var map: [String: String] = [:]
        var previous: [UInt8]? = nil
        for line in text.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1].isEmpty, parts[0].count == 64,
                  parts[0].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                throw IPWAError(.integrity, "integrity line malformed")
            }
            let path = String(parts[2])
            _ = try segments(of: path)
            if path == "integrity.sha256" || map[path] != nil { throw IPWAError(.integrity, "integrity lists \(path) twice or itself") }
            let bytes = Array(path.utf8)
            if let p = previous, !p.lexicographicallyPrecedes(bytes) { throw IPWAError(.integrity, "integrity not byte-sorted") }
            previous = bytes
            map[path] = String(parts[0])
        }
        return map
    }

    public static func checkFormatVersion(_ v: String) throws {
        let parts = v.split(separator: ".").prefix(2).compactMap { Int($0) }
        guard parts.count == 2, parts[0] == supportedFormat.major, parts[1] == supportedFormat.minor else {
            throw IPWAError(.version, "formatVersion \(v) not supported")
        }
    }
}
