// Loads an IPWA package that was extracted (by `ipwa extract`, after `ipwa verify`) into
// the app bundle, and re-verifies it at launch with CryptoKit: every file listed in
// integrity.sha256 must match, and no unlisted file may exist. On device the app bundle
// is additionally covered by Apple's code signature; integrity.sha256 is integrity only.
#if canImport(CryptoKit)
import CryptoKit
import Foundation
import IPWACore

public final class IPWAPackage: @unchecked Sendable {
    public let root: URL
    public let integrity: [String: String]
    public let digest: String
    public let manifest: [String: Any]
    public let entry: String

    /// - Parameter expectedDigest: optional pin (sha256 of integrity.sha256) compiled into
    ///   the app, e.g. from Info.plist `IPWAExpectedDigest`.
    public init(root: URL, expectedDigest: String? = nil) throws {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        let integrityURL = self.root.appendingPathComponent("integrity.sha256")
        let integrityData = try Data(contentsOf: integrityURL)
        guard let integrityText = String(data: integrityData, encoding: .utf8) else { throw IPWAError(.integrity, "integrity.sha256 not UTF-8") }
        integrity = try PackageRules.parseIntegrity(integrityText)
        digest = Self.hex(SHA256.hash(data: integrityData))
        if let pin = expectedDigest, pin != digest { throw IPWAError(.pin, "package digest \(digest) != pinned \(pin)") }

        // 1. every listed file matches
        for (path, want) in integrity {
            let url = try Self.resolve(path, under: self.root)
            guard FileManager.default.fileExists(atPath: url.path) else { throw IPWAError(.missing, "\(path) is listed but missing") }
            let got = Self.hex(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)))
            if got != want { throw IPWAError(.integrity, "\(path): sha256 mismatch") }
        }
        // 2. nothing unlisted, no links
        let fm = FileManager.default
        guard let e = fm.enumerator(at: self.root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]) else {
            throw IPWAError(.missing, "cannot enumerate package")
        }
        for case let url as URL in e {
            let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
            if v.isSymbolicLink == true { throw IPWAError(.path, "symlink in package: \(url.lastPathComponent)") }
            if v.isDirectory == true { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(self.root.path.count + 1))
            if rel == "integrity.sha256" { continue }
            if integrity[rel] == nil { throw IPWAError(.unlisted, "\(rel) is not listed in integrity.sha256") }
        }
        // 3. manifest basics (full schema validation happens in the packer and the JS runtime)
        let mdata = try Data(contentsOf: try Self.resolve("manifest.json", under: self.root))
        guard let m = try JSONSerialization.jsonObject(with: mdata) as? [String: Any],
              m["format"] as? String == "ipwa",
              let fv = m["formatVersion"] as? String,
              let web = m["web"] as? [String: Any],
              let entry = web["entry"] as? String,
              web["remoteContent"] as? String == "deny" else {
            throw IPWAError(.protocolError, "manifest.json invalid")
        }
        try PackageRules.checkFormatVersion(fv)
        _ = try PackageRules.segments(of: entry)
        manifest = m
        self.entry = entry
    }

    /// Resolves a package-relative path to a file URL inside root (no traversal, no links).
    public static func resolve(_ path: String, under root: URL) throws -> URL {
        let segs = try PackageRules.segments(of: path)
        var url = root
        for s in segs { url.appendPathComponent(String(s), isDirectory: false) }
        let real = url.standardizedFileURL.resolvingSymlinksInPath()
        guard real.path.hasPrefix(root.path + "/"), real.path == url.standardizedFileURL.path else {
            throw IPWAError(.path, "\(path) escapes the package")
        }
        return real
    }

    /// Returns the bytes of a listed file; unlisted files are never served.
    public func data(for path: String) throws -> Data {
        guard integrity[path] != nil || path == "integrity.sha256" else { throw IPWAError(.unlisted, "\(path) not in package") }
        return try Data(contentsOf: try Self.resolve(path, under: root), options: .mappedIfSafe)
    }

    static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }
}
#endif
