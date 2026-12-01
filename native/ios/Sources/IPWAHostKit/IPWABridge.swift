// Native side of ipwa.bridge.v1. Deny-by-default:
//  - only the main frame of ipwa://app may talk to it (remote content never can);
//  - only (capability, method) pairs in BridgeContractV1 AND implemented by a registered
//    capability are dispatched; there is no generic "call Swift" entry point;
//  - every call has a deadline and can be cancelled; errors are typed;
//  - capabilities are registered once at init; the page cannot add or replace them.
#if canImport(WebKit)
import Foundation
import IPWACore
import WebKit

@MainActor
public protocol IPWACapability: AnyObject {
    var id: String { get }
    var version: Int { get }
    var impl: String { get } // "swift-adapted" | "swift-original" | "linked-native"
    var permissions: [String: String] { get }
    func call(method: String, args: Args) async throws -> [String: Any]
}

@MainActor
public final class IPWABridge: NSObject, WKScriptMessageHandlerWithReply {
    public static let handlerName = "ipwa"
    private let capabilities: [String: IPWACapability]
    private var inFlight: [Int: Task<Void, Never>] = [:]
    private weak var webView: WKWebView?
    private let hostVersion: String

    public init(capabilities: [IPWACapability], hostVersion: String) {
        var map: [String: IPWACapability] = [:]
        for c in capabilities {
            // a capability outside the compiled contract is never exposed
            guard BridgeContractV1.methods[c.id] != nil else { continue }
            map[c.id] = c
        }
        self.capabilities = map
        self.hostVersion = hostVersion
    }

    public func attach(to webView: WKWebView) {
        self.webView = webView
        webView.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
    }

    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                      replyHandler: @escaping (Any?, String?) -> Void) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == IPWASchemeHandler.scheme, origin.host == IPWASchemeHandler.host else {
            replyHandler(BridgeEnvelope.error(id: 0, IPWAError(.originDenied, "bridge is only available to the package main frame")), nil)
            return
        }
        let req: BridgeRequest
        do { req = try BridgeEnvelope.decode(message.body) } catch let e as IPWAError {
            replyHandler(BridgeEnvelope.error(id: 0, e), nil); return
        } catch {
            replyHandler(BridgeEnvelope.error(id: 0, IPWAError(.protocolError, "undecodable message")), nil); return
        }

        if req.cap == "$bridge" {
            switch req.method {
            case "hello": replyHandler(BridgeEnvelope.ok(id: req.id, result: hello()), nil)
            case "cancel":
                if case .number(let target)? = req.args["id"] { inFlight.removeValue(forKey: Int(target))?.cancel() }
                replyHandler(BridgeEnvelope.ok(id: req.id, result: ["cancelled": true]), nil)
            default: replyHandler(BridgeEnvelope.error(id: req.id, IPWAError(.methodDenied, "unknown bridge method")), nil)
            }
            return
        }
        guard let allowed = BridgeContractV1.methods[req.cap], allowed.contains(req.method) else {
            replyHandler(BridgeEnvelope.error(id: req.id, IPWAError(.methodDenied, "\(req.cap).\(req.method) is not in ipwa.bridge.v1")), nil)
            return
        }
        guard let cap = capabilities[req.cap] else {
            replyHandler(BridgeEnvelope.error(id: req.id, IPWAError(.capabilityUnavailable, "\(req.cap) not provided by this host")), nil)
            return
        }
        guard inFlight.count < 32 else {
            replyHandler(BridgeEnvelope.error(id: req.id, IPWAError(.nativeFailure, "too many calls in flight")), nil)
            return
        }
        let deadline = BridgeContractV1.timeout(cap: req.cap, method: req.method)
        let task = Task { @MainActor [weak self] in
            let reply: String
            do {
                let box = try await Self.withDeadline(deadline) { ResultBox(value: try await cap.call(method: req.method, args: Args(req.args))) }
                reply = BridgeEnvelope.ok(id: req.id, result: box.value)
            } catch let e as IPWAError {
                reply = BridgeEnvelope.error(id: req.id, e)
            } catch is CancellationError {
                reply = BridgeEnvelope.error(id: req.id, IPWAError(.cancelled, "cancelled"))
            } catch {
                reply = BridgeEnvelope.error(id: req.id, IPWAError(.nativeFailure, String(describing: error)))
            }
            self?.inFlight.removeValue(forKey: req.id)
            replyHandler(reply, nil)
        }
        inFlight[req.id] = task
    }

    /// host → page event. Uses callAsyncJavaScript arguments: no string concatenation into JS.
    public func emit(cap: String, event: String, data: [String: Any]) {
        guard let webView, capabilities[cap] != nil else { return }
        let json = BridgeEnvelope.encode(["v": 1, "event": event, "cap": cap, "data": data])
        webView.callAsyncJavaScript("if (typeof window.__ipwaNativeEvent === 'function') window.__ipwaNativeEvent(m);",
                                    arguments: ["m": json], in: nil, in: .page, completionHandler: nil)
    }

    private func hello() -> [String: Any] {
        [
            "protocol": "ipwa.bridge.v1",
            "host": ["name": "IPWAHost", "version": hostVersion, "platform": "ios"],
            "capabilities": capabilities.values.sorted { $0.id < $1.id }.map {
                ["id": $0.id, "version": $0.version, "impl": $0.impl, "permissions": $0.permissions]
            },
        ]
    }

    /// JSON-shaped results are plain Foundation values produced and consumed on the main actor.
    struct ResultBox: @unchecked Sendable { let value: [String: Any] }

    static func withDeadline(_ d: Duration, _ op: @escaping @MainActor () async throws -> ResultBox) async throws -> ResultBox {
        try await withThrowingTaskGroup(of: ResultBox.self) { group in
            group.addTask { @MainActor in try await op() }
            group.addTask {
                try await Task.sleep(for: d)
                throw IPWAError(.timeout, "native call exceeded \(d)")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw IPWAError(.nativeFailure, "no result") }
            return first
        }
    }
}
#endif
