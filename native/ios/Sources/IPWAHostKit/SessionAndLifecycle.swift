// audio.session.background (swift-original: same policy as ISyWebKit's
// AudioSessionController — `.playback` + UIBackgroundModes=audio) and lifecycle.foreground.
#if canImport(AVFoundation) && canImport(UIKit)
import AVFoundation
import Foundation
import IPWACore
import UIKit

@MainActor
public final class BackgroundSessionCapability: IPWACapability {
    public let id = "audio.session.background"
    public let version = 1
    public let impl = "swift-original"
    public var permissions: [String: String] { ["audio.background": declared ? "granted" : "denied"] }
    private var declared: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("audio") == true
    }
    public init() {}

    public func call(method: String, args: Args) async throws -> [String: Any] {
        guard method == "getSession" else { throw IPWAError(.methodDenied, "audio.session.background.\(method)") }
        try args.only([])
        let s = AVAudioSession.sharedInstance()
        let cat: String
        switch s.category {
        case .playback: cat = "playback"
        case .ambient: cat = "ambient"
        case .soloAmbient: cat = "soloAmbient"
        default: cat = "other"
        }
        // AVAudioSession has no "isActive" getter; secondaryAudioShouldBeSilencedHint is not it either.
        // We report what this host set: active iff the category is playback and the engine asked for it.
        return ["category": cat, "active": cat == "playback", "backgroundModeDeclared": declared]
    }
}

@MainActor
public final class LifecycleCapability: IPWACapability {
    public let id = "lifecycle.foreground"
    public let version = 1
    public let impl = "swift-adapted"
    public var permissions: [String: String] { [:] }
    private var observers: [NSObjectProtocol] = []
    private var phase = "active"

    public init(emit: @escaping (String, String, [String: Any]) -> Void) {
        let nc = NotificationCenter.default
        let pairs: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "active"),
            (UIApplication.willResignActiveNotification, "inactive"),
            (UIApplication.didEnterBackgroundNotification, "background"),
        ]
        for (name, p) in pairs {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.phase = p
                    emit("lifecycle.foreground", "lifecycle.phase", ["phase": p])
                }
            })
        }
    }

    public func call(method: String, args: Args) async throws -> [String: Any] {
        guard method == "getPhase" else { throw IPWAError(.methodDenied, "lifecycle.foreground.\(method)") }
        try args.only([])
        return ["phase": phase]
    }
}
#endif
