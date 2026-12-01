// Serves the verified package at ipwa://app/<path>. Nothing is fetched from the network
// to build the page; only files listed in integrity.sha256 are served.
#if canImport(WebKit)
import Foundation
import IPWACore
import UniformTypeIdentifiers
import WebKit

public final class IPWASchemeHandler: NSObject, WKURLSchemeHandler {
    public static let scheme = "ipwa"
    public static let host = "app"
    private let package: IPWAPackage
    private let csp: String

    public init(package: IPWAPackage) {
        self.package = package
        // Built from manifest.web.network; script-src never includes remote origins.
        let net = (package.manifest["web"] as? [String: Any])?["network"] as? [String: Any]
        let connect = (net?["connect"] as? [String] ?? []).joined(separator: " ")
        let img = (net?["img"] as? [String] ?? []).joined(separator: " ")
        csp = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' blob: data: \(img); media-src 'self' blob:; connect-src 'self' \(connect); worker-src 'self' blob:; object-src 'none'; base-uri 'self'; form-action 'none'; frame-src 'none'"
    }

    public func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.scheme == Self.scheme, url.host == Self.host else {
            return fail(task, 400)
        }
        guard (task.request.httpMethod ?? "GET") == "GET" else { return fail(task, 405) }
        var path = url.path
        if path.hasPrefix("/") { path.removeFirst() }
        if path.isEmpty { path = package.entry }
        do {
            let data = try package.data(for: path)
            let type = UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let mime = path.hasSuffix(".wasm") ? "application/wasm" : (path.hasSuffix(".js") || path.hasSuffix(".mjs") ? "text/javascript" : type)
            let headers = [
                "Content-Type": mime,
                "Content-Length": String(data.count),
                "Content-Security-Policy": csp,
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
                "Cache-Control": "no-store",
            ]
            guard let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else { return fail(task, 500) }
            task.didReceive(resp)
            task.didReceive(data)
            task.didFinish()
        } catch {
            fail(task, 404)
        }
    }

    public func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        // responses are synchronous; nothing to cancel
    }

    private func fail(_ task: WKURLSchemeTask, _ code: Int) {
        if let url = task.request.url, let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "0"]) {
            task.didReceive(resp)
            task.didReceive(Data())
            task.didFinish()
        } else {
            task.didFailWithError(URLError(.badURL))
        }
    }
}
#endif
