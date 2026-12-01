// WKWebView host for a verified IPWA package.
//  - content comes only from ipwa://app (IPWASchemeHandler, files listed in integrity.sha256);
//  - main-frame and sub-frame navigations to any other origin are cancelled; user-tapped
//    https links open in Safari, outside the app, without bridge access;
//  - the bridge is attached to the .page world and answers the package main frame only.
#if canImport(UIKit) && canImport(WebKit)
import IPWACore
import UIKit
import WebKit

@MainActor
public final class IPWAWebViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let package: IPWAPackage
    private var webView: WKWebView!
    private var bridge: IPWABridge!
    private var audio: AudioEngineCapability?
    private var files: FilesImportCapability?

    public init(package: IPWAPackage) {
        self.package = package
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not supported") }

    public override func loadView() {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(IPWASchemeHandler(package: package), forURLScheme: IPWASchemeHandler.scheme)
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        #endif
        view = webView

        var caps: [IPWACapability] = []
        let emitter: (String, String, [String: Any]) -> Void = { [weak self] cap, event, data in
            self?.bridge?.emit(cap: cap, event: event, data: data)
        }
        if let files = try? FilesImportCapability(presenter: self) {
            self.files = files
            let audio = AudioEngineCapability(files: files, emit: emitter)
            self.audio = audio
            caps += [files, audio, EqualizerCapability(audio: audio), SpectrumCapability(audio: audio)]
        }
        caps += [BackgroundSessionCapability(), LifecycleCapability(emit: emitter)]
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        bridge = IPWABridge(capabilities: caps, hostVersion: version)
        bridge.attach(to: webView)
    }

    /// The web content, for the host app (e.g. its DEBUG self-test). Never handed to the page.
    public var contentWebView: WKWebView { loadViewIfNeeded(); return webView }

    /// Imports a file the user opened in this app from outside it ("Open in…"). Returns the
    /// token record the page would get from files.import.pick. See FilesImportCapability.
    @discardableResult
    public func importUserFile(at url: URL) throws -> [String: Any] {
        if webView == nil { loadViewIfNeeded() }
        guard let files else { throw IPWAError(.capabilityUnavailable, "files.import unavailable") }
        return try files.importUserFile(at: url)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        if let url = URL(string: "\(IPWASchemeHandler.scheme)://\(IPWASchemeHandler.host)/\(package.entry)") {
            webView.load(URLRequest(url: url))
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == IPWASchemeHandler.scheme, url.host == IPWASchemeHandler.host { return decisionHandler(.allow) }
        if url.scheme == "about" || url.scheme == "blob" { return decisionHandler(.allow) }
        if action.navigationType == .linkActivated, url.scheme == "https", action.targetFrame?.isMainFrame != false {
            UIApplication.shared.open(url) // Safari, outside the app and without the bridge
        }
        decisionHandler(.cancel) // remote content never loads inside the host
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil // no popups
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Native audio keeps playing; reload the UI and let the page re-sync via getState.
        webView.reload()
    }
}
#endif
