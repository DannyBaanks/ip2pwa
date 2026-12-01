// files.import — the only way native code gets audio bytes.
//
// Swift cannot read the page's OPFS/IndexedDB. Instead the user explicitly picks files in
// the system document picker (that act IS the permission), the host copies them into its
// sandbox (Application Support/ipwa-imports/<token>), hashes them, and hands the page an
// opaque token. Paths never cross the bridge. `release` deletes the copy.
#if canImport(UIKit) && canImport(CryptoKit)
import CryptoKit
import Foundation
import IPWACore
import UIKit
import UniformTypeIdentifiers

@MainActor
public final class FilesImportCapability: NSObject, IPWACapability, UIDocumentPickerDelegate {
    public let id = "files.import"
    public let version = 1
    public let impl = "swift-adapted"
    public var permissions: [String: String] { ["files.user-selected": "prompt"] }

    private weak var presenter: UIViewController?
    private var tokens: [String: URL] = [:]
    private var pending: CheckedContinuation<[URL], Error>?
    private let dir: URL

    public init(presenter: UIViewController) throws {
        self.presenter = presenter
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        dir = base.appendingPathComponent("ipwa-imports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dir
        try? d.setResourceValues(values)
    }

    public func url(for token: String) -> URL? { tokens[token] }

    public func call(method: String, args: Args) async throws -> [String: Any] {
        switch method {
        case "pick":
            try args.only(["kind", "multiple"])
            guard try args.string("kind", maxLength: 8) == "audio" else { throw IPWAError(.invalidArgs, "kind must be audio") }
            let multiple = args.raw["multiple"] == nil ? false : try args.bool("multiple")
            let picked = try await present(multiple: multiple)
            return ["imports": try picked.prefix(64).map { try adopt($0) }]
        case "release":
            try args.only(["token"])
            let t = try args.string("token", maxLength: 80, pattern: BridgeContractV1.tokenPattern)!
            guard let url = tokens.removeValue(forKey: t) else { return ["released": false] }
            try? FileManager.default.removeItem(at: url)
            return ["released": true]
        default:
            throw IPWAError(.methodDenied, "files.import.\(method)")
        }
    }

    /// Host-side import of a file the USER chose outside the picker (e.g. "Open in…" from
    /// the Files app, handled by the app's onOpenURL). Same path as `pick`: copy into the
    /// sandbox, hash, opaque token. Not reachable from the page: it is not in the contract.
    @discardableResult
    public func importUserFile(at src: URL) throws -> [String: Any] {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        return try adopt(src)
    }

    private func adopt(_ src: URL) throws -> [String: Any] {
        let token = "imp_" + Self.randomToken()
        var dst = dir.appendingPathComponent(token, isDirectory: false)
        let ext = String(src.pathExtension.prefix(8))
        if !ext.isEmpty { dst.appendPathExtension(ext) }
        do { try FileManager.default.copyItem(at: src, to: dst) } catch {
            throw IPWAError(.nativeFailure, "could not copy the selected file")
        }
        let data = try Data(contentsOf: dst, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        tokens[token] = dst
        return ["token": token, "name": String(src.lastPathComponent.prefix(256)), "size": data.count, "sha256": hash]
    }

    private func present(multiple: Bool) async throws -> [URL] {
        guard pending == nil else { throw IPWAError(.nativeFailure, "a picker is already open") }
        guard let presenter else { throw IPWAError(.capabilityUnavailable, "no presenter") }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio, .mpeg4Audio, .mp3, .wav, .aiff], asCopy: true)
        picker.allowsMultipleSelection = multiple
        picker.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[URL], Error>) in
                pending = c
                presenter.present(picker, animated: true)
            }
        } onCancel: {
            Task { @MainActor in
                picker.dismiss(animated: true)
                self.pending?.resume(throwing: IPWAError(.cancelled, "picker cancelled by caller"))
                self.pending = nil
            }
        }
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        pending?.resume(returning: urls)
        pending = nil
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        // the user declining is a permission denial, not an empty success
        pending?.resume(throwing: IPWAError(.permissionDenied, "user cancelled the picker"))
        pending = nil
    }

    static func randomToken() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var g = SystemRandomNumberGenerator()
        return String((0..<32).map { _ in alphabet[Int(g.next(upperBound: UInt64(alphabet.count)))] })
    }
}
#endif
