// DEBUG-only self-test, run when the app is launched with `-IPWASelfTest` (CI does this in
// the iOS Simulator, see .github/workflows/ios.yml). It drives the REAL host: the bundled,
// verified package served by IPWASchemeHandler into WKWebView, the real IPWABridge, the real
// AVAudioEngine capability. Nothing here is mocked. The page-side checks run in the .page
// content world, i.e. with exactly the access the package's own scripts have.
//
// Output: <app data>/Documents/ipwa-selftest.json (schema ipwa.ios.selftest.v1). Each check
// is `required` or observational; CI fails the job if a required check fails. A simulator run
// is not a physical-device run: background audio, lock screen, routes and interruptions are
// NOT exercised here.
#if DEBUG && canImport(UIKit) && canImport(WebKit)
import AVFoundation
import CryptoKit
import Foundation
import IPWACore
import IPWAHostKit
import UIKit
import WebKit

@MainActor
enum SelfTest {
    private static var checks: [[String: Any]] = []
    private static var info: [String: Any] = [:]

    static func check(_ name: String, _ ok: Bool, _ detail: String = "", required: Bool = true) {
        checks.append(["name": name, "ok": ok, "required": required, "detail": String(detail.prefix(400))])
        print("[ipwa-selftest] \(ok ? "PASS" : (required ? "FAIL" : "WARN")) \(name) \(detail.prefix(200))")
    }

    static func reportLaunchFailure(_ message: String) {
        check("bundled package accepted at launch", false, message)
        write(done: true)
    }

    static func start(controller: IPWAWebViewController, packageRoot: URL, pin: String?) {
        write(done: false)
        Task { @MainActor in
            await run(controller: controller, packageRoot: packageRoot, pin: pin)
            write(done: true)
        }
    }

    // MARK: runner

    private static func run(controller: IPWAWebViewController, packageRoot: URL, pin: String?) async {
        #if targetEnvironment(simulator)
        info["environment"] = "ios-simulator"
        #else
        info["environment"] = "ios-device"
        #endif
        info["systemVersion"] = UIDevice.current.systemVersion
        info["model"] = UIDevice.current.model
        info["pin"] = pin ?? NSNull()
        check("bundled package accepted at launch (CryptoKit re-verification)", true, pin.map { "pinned \($0)" } ?? "no pin")
        check("launch is pinned to an expected digest", pin != nil, pin ?? "IPWAExpectedDigest empty")

        packageTamperChecks(root: packageRoot, pin: pin)

        let wv = controller.contentWebView
        // 1. page boot
        var ready: [String: Any] = [:]
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 45 {
            ready = await json(wv, "return JSON.stringify({ ready: !!window.IPWA, err: window.IPWA_ERROR || null, href: location.href, ua: navigator.userAgent, debug: !!window.ISyMusicDebug })")
            if ready["ready"] as? Bool == true || !(ready["err"] is NSNull || ready["err"] == nil) { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        info["userAgent"] = ready["ua"] ?? NSNull()
        info["bootSeconds"] = Date().timeIntervalSince(t0)
        check("page loaded from ipwa://app", (ready["href"] as? String)?.hasPrefix("ipwa://app/") == true, ready["href"].map { "\($0)" } ?? "")
        check("IPWA runtime booted in WKWebView", ready["ready"] as? Bool == true, "err=\(ready["err"] ?? "nil")")
        check("ISyMusic booted (ISyMusicDebug present)", ready["debug"] as? Bool == true)
        guard ready["ready"] as? Bool == true else { return }

        await runtimeChecks(wv, pin: pin)
        await bridgeChecks(wv)
        await audioChecks(wv, controller: controller)
        eqOfflineMeasurement()
        await isolationChecks(wv)
    }

    // MARK: package refusal (IPWAPackage on tampered copies of the bundled package)

    private static func packageTamperChecks(root: URL, pin: String?) {
        let fm = FileManager.default
        let entry = "web/index.html"
        func fresh(_ tag: String) -> URL? {
            let dst = fm.temporaryDirectory.appendingPathComponent("ipwa-tamper-\(tag)-\(UUID().uuidString)", isDirectory: true)
            do { try fm.copyItem(at: root, to: dst); return dst } catch {
                check("tamper[\(tag)]: copy package", false, "\(error)"); return nil
            }
        }
        func expect(_ tag: String, _ code: IPWAErrorCode?, pinned: String? = pin, mutate: (URL) throws -> Void) {
            guard let dir = fresh(tag) else { return }
            defer { try? fm.removeItem(at: dir) }
            do { try mutate(dir) } catch { check("tamper[\(tag)]: mutate", false, "\(error)"); return }
            do {
                _ = try IPWAPackage(root: dir, expectedDigest: pinned)
                check("tamper[\(tag)] refused", code == nil, code == nil ? "accepted (control)" : "ACCEPTED a tampered package")
            } catch let e as IPWAError {
                check(code == nil ? "tamper[\(tag)] accepted" : "tamper[\(tag)] refused with \(code!.rawValue)", code == e.code, e.description)
            } catch {
                // refused, but without a typed IPWAError: counts as a failure of the typed contract
                check("tamper[\(tag)] refused with a typed error", false, "\(error)")
            }
        }
        expect("control", nil) { _ in }
        expect("byte-flip", .integrity) { d in
            let u = d.appendingPathComponent(entry)
            var data = try Data(contentsOf: u); data[data.count / 2] ^= 0x01; try data.write(to: u)
        }
        expect("unlisted-file", .unlisted) { d in
            try Data("alert(1)".utf8).write(to: d.appendingPathComponent("web/evil.js"))
        }
        expect("symlink", .path) { d in
            let u = d.appendingPathComponent(entry)
            try fm.removeItem(at: u); try fm.createSymbolicLink(atPath: u.path, withDestinationPath: "/etc/hosts")
        }
        expect("missing-file", .missing) { d in try fm.removeItem(at: d.appendingPathComponent(entry)) }
        expect("wrong-pin", .pin, pinned: String(repeating: "0", count: 64)) { _ in }
        expect("integrity-edited", .pin) { d in
            // re-hash after editing: integrity.sha256 itself changes, so only the pin catches it
            let u = d.appendingPathComponent(entry)
            var data = try Data(contentsOf: u); data.append(contentsOf: Array("<!-- x -->".utf8)); try data.write(to: u)
            let iu = d.appendingPathComponent("integrity.sha256")
            let text = try String(contentsOf: iu, encoding: .utf8)
            let newHash = sha256hex(data)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                line.hasSuffix("  \(entry)") ? "\(newHash)  \(entry)" : String(line)
            }
            try lines.joined(separator: "\n").write(to: iu, atomically: true, encoding: .utf8)
        }
    }

    // MARK: runtime (package wasm, KATs, capability resolution)

    private static func runtimeChecks(_ wv: WKWebView, pin: String?) async {
        let r = await json(wv, """
            const I = window.IPWA;
            return JSON.stringify({ host: I.host, connected: I.native.connected, digest: I.digest, mods: I.modules(),
              caps: Object.fromEntries(I.capabilities.list().map((c) => [c.id, c.strategy])) });
            """)
        let host = r["host"] as? [String: Any] ?? [:]
        info["host"] = host
        info["capabilities"] = r["caps"] ?? NSNull()
        info["modules"] = r["mods"] ?? NSNull()
        check("IPWA.host.kind == native (bridge hello accepted)", host["kind"] as? String == "native", "\(host)")
        check("hello host: IPWAHost / ios", host["name"] as? String == "IPWAHost" && host["platform"] as? String == "ios")
        check("IPWA.native.connected", r["connected"] as? Bool == true)
        if let pin { check("runtime digest == pinned digest", r["digest"] as? String == pin, "\(r["digest"] ?? "nil")") }
        let mods = (r["mods"] as? [[String: Any]]) ?? []
        func mod(_ id: String) -> [String: Any]? { mods.first { $0["id"] as? String == id } }
        for id in ["isywebkit.should_relaunch_on_foreground", "isywebkit.ip2pwa_probe", "isywebkit.ip2pwa_fold"] {
            let m = mod(id) ?? [:]
            let kat = m["kat"] as? [String: Any] ?? [:]
            let ok = m["status"] as? String == "SEMANTICALLY_VERIFIED" && (kat["passed"] as? Int) == (kat["total"] as? Int) && (kat["total"] as? Int ?? 0) > 0
            check("\(id) SEMANTICALLY_VERIFIED in WKWebView", ok, "\(m["status"] ?? "missing") kat \(kat["passed"] ?? "?")/\(kat["total"] ?? "?")")
        }
        let legacy = mod("isymusic.legacy_ip2pwa_probe") ?? [:]
        check("legacy ISyMusic wasm detected FAILED by KAT", legacy["status"] as? String == "FAILED", "\(legacy["status"] ?? "missing")")
        let caps = r["caps"] as? [String: Any] ?? [:]
        // capabilities.js reports a native resolution as the host's declared impl kind
        let nativeKinds: Set<String> = ["swift-adapted", "swift-original", "linked-native"]
        for id in ["files.import", "audio.playback", "audio.equalizer", "audio.spectrum", "audio.session.background"] {
            check("capability \(id) resolved to the native host", nativeKinds.contains(caps[id] as? String ?? ""), "\(caps[id] ?? "nil")")
        }
        check("capability lifecycle.foreground resolved", caps["lifecycle.foreground"] as? String != nil, "\(caps["lifecycle.foreground"] ?? "nil")", required: false)

        // Open question from the README: is ipwa:// a secure context in WKWebView?
        let w = await json(wv, """
            const o = { isSecureContext: window.isSecureContext, subtle: !!(window.crypto && crypto.subtle),
              opfs: !!(navigator.storage && navigator.storage.getDirectory), serviceWorker: 'serviceWorker' in navigator,
              indexedDB: typeof indexedDB !== 'undefined', origin: location.origin };
            try { if (o.subtle) { await crypto.subtle.digest('SHA-256', new Uint8Array([1])); o.subtleWorks = true; } } catch (e) { o.subtleWorks = String(e); }
            try { if (o.opfs) { await navigator.storage.getDirectory(); o.opfsWorks = true; } } catch (e) { o.opfsWorks = String(e); }
            return JSON.stringify(o);
            """)
        info["webPlatform"] = w
        check("ipwa:// is a secure context in WKWebView", w["isSecureContext"] as? Bool == true, "\(w)", required: false)

        let c = await json(wv, """
            const I = window.IPWA; const o = {};
            o.relaunch = (await I.call('isywebkit.should_relaunch_on_foreground', ['relaunchIfPlaying', true])).value;
            o.probe = String((await I.call('isywebkit.ip2pwa_probe', ['7', '11', '13'])).raw);
            o.cneg = String((await I.call('isywebkit.ip2pwa_probe', ['0', '1', '-3'])).raw);
            o.fold = String((await I.call('isywebkit.ip2pwa_fold', ['7', '11'])).raw);
            try { await I.call('isywebkit.should_relaunch_on_foreground', ['sometimes', true]); o.enumErr = 'no error'; } catch (e) { o.enumErr = e.code; }
            return JSON.stringify(o);
            """)
        check("IPWA.call(relaunch, [relaunchIfPlaying, true]) == true", c["relaunch"] as? Bool == true, "\(c["relaunch"] ?? c["__error"] ?? "nil")")
        check("IPWA.call(probe, 7 11 13) == 868205", c["probe"] as? String == "868205", "\(c["probe"] ?? "nil")")
        check("IPWA.call(probe, 0 1 -3) == 860740 (cneg fixed)", c["cneg"] as? String == "860740", "\(c["cneg"] ?? "nil")")
        check("IPWA.call(fold, 7 11) == 6226779354184904727", c["fold"] as? String == "6226779354184904727", "\(c["fold"] ?? "nil")")
        check("enum outside domain → IPWA_E_INVALID_ARGS", c["enumErr"] as? String == "IPWA_E_INVALID_ARGS", "\(c["enumErr"] ?? "nil")")
    }

    // MARK: bridge (deny-by-default, typed errors), via the runtime and via raw messages

    private static func bridgeChecks(_ wv: WKWebView) async {
        let r = await json(wv, """
            const I = window.IPWA;
            const n = (c, m, a) => I.native.call(c, m, a || {}).then((r) => ({ ok: true, r }), (e) => ({ ok: false, code: e.code, msg: e.message }));
            const raw = async (m) => { try { return JSON.parse(await window.webkit.messageHandlers.ipwa.postMessage(typeof m === 'string' ? m : JSON.stringify(m))); } catch (e) { return { thrown: String(e) }; } };
            const o = {};
            o.phase = await n('lifecycle.foreground', 'getPhase');
            o.session = await n('audio.session.background', 'getSession');
            o.state = await n('audio.playback', 'getState');
            o.extraArg = await n('lifecycle.foreground', 'getPhase', { x: 1 });
            o.badToken = await n('audio.playback', 'load', { token: '../../etc/passwd' });
            o.unknownToken = await n('audio.playback', 'load', { token: 'imp_' + 'A'.repeat(32) });
            o.badBins = await n('audio.spectrum', 'getSpectrum', { bins: 17 });
            o.rawHello = await raw({ v: 1, id: 900, cap: '$bridge', method: 'hello', args: { protocol: 'ipwa.bridge.v1' } });
            o.rawVersion = await raw({ v: 2, id: 901, cap: '$bridge', method: 'hello', args: {} });
            o.rawUnknownCap = await raw({ v: 1, id: 902, cap: 'system.shell', method: 'run', args: { cmd: 'id' } });
            o.rawUnknownMethod = await raw({ v: 1, id: 903, cap: 'audio.playback', method: 'evalSwift', args: {} });
            o.rawExtraKey = await raw({ v: 1, id: 904, cap: '$bridge', method: 'hello', args: {}, swift: 'x' });
            o.rawNotJson = await raw('not json');
            return JSON.stringify(o);
            """)
        func res(_ k: String) -> [String: Any] { r[k] as? [String: Any] ?? [:] }
        func code(_ k: String) -> String { (res(k)["code"] as? String) ?? ((res(k)["error"] as? [String: Any])?["code"] as? String) ?? "none:\(res(k))" }
        check("native lifecycle.foreground.getPhase", res("phase")["ok"] as? Bool == true, "\(res("phase")["r"] ?? res("phase"))")
        check("native audio.session.background.getSession", res("session")["ok"] as? Bool == true, "\(res("session")["r"] ?? res("session"))")
        let st = res("state")["r"] as? [String: Any] ?? [:]
        check("native audio.playback.getState → owner native, idle", st["owner"] as? String == "native" && st["state"] as? String == "idle", "\(st)")
        check("unexpected argument → IPWA_E_INVALID_ARGS", code("extraArg") == "IPWA_E_INVALID_ARGS", code("extraArg"))
        check("path as token → IPWA_E_INVALID_ARGS", code("badToken") == "IPWA_E_INVALID_ARGS", code("badToken"))
        check("unknown import token → IPWA_E_INVALID_ARGS", code("unknownToken") == "IPWA_E_INVALID_ARGS", code("unknownToken"))
        check("spectrum bins 17 → IPWA_E_INVALID_ARGS", code("badBins") == "IPWA_E_INVALID_ARGS", code("badBins"))
        check("raw hello accepted by native handler", res("rawHello")["ok"] as? Bool == true, "\(res("rawHello"))".prefix(200).description)
        check("raw v:2 → IPWA_E_VERSION", code("rawVersion") == "IPWA_E_VERSION", code("rawVersion"))
        check("raw unknown capability → IPWA_E_METHOD_DENIED", code("rawUnknownCap") == "IPWA_E_METHOD_DENIED", code("rawUnknownCap"))
        check("raw method outside contract → IPWA_E_METHOD_DENIED", code("rawUnknownMethod") == "IPWA_E_METHOD_DENIED", code("rawUnknownMethod"))
        check("raw extra envelope key → IPWA_E_PROTOCOL", code("rawExtraKey") == "IPWA_E_PROTOCOL", code("rawExtraKey"))
        check("raw non-JSON → IPWA_E_PROTOCOL", code("rawNotJson") == "IPWA_E_PROTOCOL", code("rawNotJson"))
    }

    // MARK: native audio (AVAudioEngine) with a host-imported file

    private static func audioChecks(_ wv: WKWebView, controller: IPWAWebViewController) async {
        let fm = FileManager.default
        let tone = fm.temporaryDirectory.appendingPathComponent("ipwa-selftest-1k.wav")
        let junk = fm.temporaryDirectory.appendingPathComponent("ipwa-selftest-junk.mp3")
        do {
            try writeSineWav(to: tone, hz: 1000, seconds: 4, rate: 44_100)
            try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 2654435761) }).write(to: junk)
        } catch { check("audio fixtures written", false, "\(error)"); return }
        let toneRec: [String: Any], junkRec: [String: Any]
        do {
            toneRec = try controller.importUserFile(at: tone)
            junkRec = try controller.importUserFile(at: junk)
        } catch { check("host import (files.import adopt path)", false, "\(error)"); return }
        let tok = toneRec["token"] as? String ?? ""
        check("host import → opaque token + sha256, no path", tok.hasPrefix("imp_") && (toneRec["sha256"] as? String)?.count == 64 && !"\(toneRec)".contains("/"), "\(toneRec)")

        let r = await json(wv, """
            const I = window.IPWA;
            const n = (c, m, a) => I.native.call(c, m, a || {}).then((r) => ({ ok: true, r }), (e) => ({ ok: false, code: e.code, msg: e.message }));
            const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
            const o = {};
            o.junk = await n('audio.playback', 'load', { token: junk });
            o.junkState = await n('audio.playback', 'getState');
            o.load = await n('audio.playback', 'load', { token: tone, title: 'IPWA self-test 1 kHz' });
            o.eq = await n('audio.equalizer', 'enableEqualizer', { enabled: true });
            o.play = await n('audio.playback', 'play');
            await sleep(1500);
            o.playing = await n('audio.playback', 'getState');
            o.spec = await n('audio.spectrum', 'getSpectrum', { bins: 64 });
            o.seek = await n('audio.playback', 'seek', { position: 3.0 });
            o.pause = await n('audio.playback', 'pause');
            const p1 = o.pause.ok ? o.pause.r.position : null; await sleep(600);
            o.paused = await n('audio.playback', 'getState');
            o.pausedDrift = o.paused.ok && p1 != null ? Math.abs(o.paused.r.position - p1) : null;
            o.stop = await n('audio.playback', 'stop');
            o.release = await n('files.import', 'release', { token: tone });
            o.afterRelease = await n('audio.playback', 'load', { token: tone });
            return JSON.stringify(o);
            """, args: ["tone": tok, "junk": junkRec["token"] as? String ?? ""])
        func res(_ k: String) -> [String: Any] { r[k] as? [String: Any] ?? [:] }
        func st(_ k: String) -> [String: Any] { res(k)["r"] as? [String: Any] ?? [:] }
        check("malformed audio → IPWA_E_INVALID_ARGS", res("junk")["code"] as? String == "IPWA_E_INVALID_ARGS", "\(res("junk"))")
        check("malformed audio → state error, not playing", st("junkState")["state"] as? String == "error", "\(st("junkState"))")
        check("load host-imported WAV → ready, duration 4 s", st("load")["state"] as? String == "ready" && abs((st("load")["duration"] as? Double ?? 0) - 4) < 0.05, "\(res("load"))")
        check("audio.equalizer.enableEqualizer", res("eq")["ok"] as? Bool == true, "\(res("eq"))")
        // Output-dependent: AVAudioEngine needs an output device. Observational in the simulator.
        let session = AVAudioSession.sharedInstance()
        info["audioRoute"] = session.currentRoute.outputs.map { $0.portType.rawValue }
        info["audioSampleRate"] = session.sampleRate
        info["audioOutputChannels"] = session.outputNumberOfChannels
        let pos = st("playing")["position"] as? Double ?? 0
        let played = st("playing")["state"] as? String == "playing" && pos > 0.5
        check("AVAudioEngine plays: state playing, position advancing", played,
              "play: \(res("play")["code"] ?? "ok") \(res("play")["msg"] ?? "") · route \(info["audioRoute"] ?? "?") · \(st("playing"))", required: false)
        var peakInfo = "\(res("spec"))"
        var peakOK = false
        if let bins = st("spec")["bins"] as? [Double], let sr = st("spec")["sampleRate"] as? Double, !bins.isEmpty {
            // bins are log-spaced 20 Hz…min(20 kHz, sr/2), normalised over -90…0 dBFS
            let i = bins.indices.max { bins[$0] < bins[$1] }!
            let fMax = min(20_000, sr / 2)
            let want = Int(Double(bins.count) * log(1000 / 20) / log(fMax / 20))
            peakInfo = "peak bin \(i) (1 kHz ≈ bin \(want)) of \(bins.count), sr \(sr), max \(bins[i]), median \(bins.sorted()[bins.count / 2])"
            peakOK = abs(i - want) <= 1 && bins[i] - bins.sorted()[bins.count / 2] > 0.25
        }
        check("vDSP spectrum shows a tone peak while playing", peakOK, peakInfo, required: false)
        check("pause after playback holds position", played && st("paused")["state"] as? String == "paused" && ((r["pausedDrift"] as? Double).map { $0 < 0.05 } ?? false),
              "drift \(r["pausedDrift"] ?? "nil") \(st("paused"))", required: false)
        check("stop → state stopped", st("stop")["state"] as? String == "stopped", "\(res("stop"))")
        check("files.import.release → released", st("release")["released"] as? Bool == true, "\(res("release"))")
        check("released token can no longer be loaded", res("afterRelease")["code"] as? String == "IPWA_E_INVALID_ARGS", "\(res("afterRelease"))")
    }

    // MARK: AVAudioUnitEQ response, measured offline (no audio hardware needed)
    //
    // AVAudioEngine manual rendering (offline) pulls sines through AVAudioUnitEQ configured by
    // EQMapping + EqualizerCapability.apply — the production path — and records the gain at
    // each ISyMusic band centre. The comparison with ISyMusic's Web Audio chain is done by CI
    // (native/ios/ci/compare-eq.mjs) against fixtures/dsp/eq-reference.mjs, so the reference
    // stays single-sourced. Gains are echoed so the comparator can check they equal PRESETS.

    private static let eqPresets: [(String, [Double])] = [
        ("Plano", [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]), ("Bajos", [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
        ("Vocal", [-2, -1, 0, 2, 4, 4, 3, 1, 0, -1]), ("Rock", [4, 3, 1, -1, -2, 0, 2, 3, 4, 4]),
        ("Electrónica", [5, 4, 2, 0, -1, 1, 0, 2, 4, 3]), ("Psytrance", [5, 6, 3, -1, -2, 0, 1, 3, 4, 2]),
        ("Acústica", [2, 2, 1, 0, 1, 1, 2, 3, 2, 1]),
    ]

    private static func eqOfflineMeasurement() {
        let fs = 48_000.0
        var presets: [String: Any] = [:]
        do {
            for (name, gains) in eqPresets {
                presets[name] = ["gains": gains, "measuredDb": try renderEQ(gains: gains, fs: fs)]
            }
        } catch {
            check("AVAudioUnitEQ offline render", false, "\(error)")
            return
        }
        info["eq"] = ["fs": fs, "bands": EQMapping.isymusicBands, "bandwidthOct": EQMapping.bandwidthOctaves(fromQ: EQMapping.isymusicQ), "presets": presets]
        let flat = ((presets["Plano"] as? [String: Any])?["measuredDb"] as? [Double]) ?? []
        let worst = flat.map(abs).max() ?? .infinity
        // sanity of the method itself: all bands enabled at 0 dB must be transparent
        check("AVAudioUnitEQ offline render: flat preset is transparent (|gain| < 0.05 dB)", flat.count == 10 && worst < 0.05, "max |gain| \(worst) dB")
        let bajos = ((presets["Bajos"] as? [String: Any])?["measuredDb"] as? [Double]) ?? []
        check("AVAudioUnitEQ offline render: Bajos boosts lows, leaves highs", bajos.count == 10 && bajos[1] > 3 && abs(bajos[8]) < 0.5, bajos.map { String(format: "%.2f", $0) }.joined(separator: " "))
    }

    private static func renderEQ(gains: [Double], fs: Double) throws -> [Double] {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: fs, channels: 1) else { throw IPWAError(.nativeFailure, "format") }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 10)
        engine.attach(player)
        engine.attach(eq)
        engine.connect(player, to: eq, format: fmt)
        engine.connect(eq, to: engine.mainMixerNode, format: fmt)
        try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 4096)
        EqualizerCapability.apply(try EQMapping.isymusicToBands(gains: gains), preampDb: 0, to: eq)
        eq.bypass = false
        try engine.start()
        defer { engine.stop() }
        var result: [Double] = []
        for f in EQMapping.isymusicBands {
            let total = AVAudioFrameCount(fs * 1.2)
            guard let src = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total),
                  let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: total),
                  let chunk = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else { throw IPWAError(.nativeFailure, "buffer") }
            src.frameLength = total
            let sp = src.floatChannelData![0]
            for i in 0..<Int(total) { sp[i] = Float(0.25 * sin(2 * Double.pi * f * Double(i) / fs)) }
            player.stop()
            eq.reset()
            player.scheduleBuffer(src, at: nil)
            player.play()
            var done: AVAudioFrameCount = 0
            while done < total {
                let n = min(4096, total - done)
                let status = try engine.renderOffline(n, to: chunk)
                guard status == .success else { throw IPWAError(.nativeFailure, "renderOffline status \(status.rawValue)") }
                memcpy(out.floatChannelData![0] + Int(done), chunk.floatChannelData![0], Int(chunk.frameLength) * MemoryLayout<Float>.size)
                done += chunk.frameLength
            }
            // RMS over an integer number of cycles after a 0.4 s settling time
            let start = Int(0.4 * fs)
            let cycles = (0.75 * f).rounded(.down)
            let count = Int((cycles * fs / f).rounded())
            var e_in = 0.0, e_out = 0.0
            let op = out.floatChannelData![0]
            for i in start..<(start + count) { e_in += Double(sp[i]) * Double(sp[i]); e_out += Double(op[i]) * Double(op[i]) }
            result.append(10 * log10(e_out / e_in))
        }
        return result
    }

    // MARK: isolation (remote content, scheme handler)

    private static func isolationChecks(_ wv: WKWebView) async {
        _ = await json(wv, "setTimeout(() => { location.href = 'https://example.com/'; }, 0); return JSON.stringify({})")
        try? await Task.sleep(for: .seconds(2))
        let after = await json(wv, "return JSON.stringify({ href: location.href, still: !!window.IPWA })")
        check("main-frame navigation to https is cancelled", (after["href"] as? String)?.hasPrefix("ipwa://app/") == true && after["still"] as? Bool == true && wv.url?.scheme == "ipwa", "\(after) webView.url=\(wv.url?.absoluteString ?? "nil")")

        let r = await json(wv, """
            const v = []; document.addEventListener('securitypolicyviolation', (e) => v.push(e.effectiveDirective + ' ' + e.blockedURI));
            const o = {};
            const f = document.createElement('iframe'); f.src = 'https://example.com/'; document.body.appendChild(f);
            const s = document.createElement('script'); s.src = 'https://example.com/x.js'; document.head.appendChild(s);
            const st = async (u) => { try { return (await fetch(u, { cache: 'no-store' })).status; } catch (e) { return 'error'; } };
            o.unlisted = await st('ipwa://app/not-in-package.txt');
            o.traversal = await st('ipwa://app/%2e%2e/%2e%2e/etc/hosts');
            o.listed = await st('ipwa://app/manifest.json');
            o.csp = (await fetch('ipwa://app/manifest.json')).headers.get('content-security-policy') || '';
            await new Promise((r) => setTimeout(r, 800));
            f.remove(); s.remove();
            o.violations = v;
            return JSON.stringify(o);
            """)
        let v = (r["violations"] as? [String]) ?? []
        check("remote iframe blocked by CSP (frame-src)", v.contains { $0.hasPrefix("frame-src") }, v.joined(separator: ", "))
        check("remote <script> blocked by CSP (script-src)", v.contains { $0.hasPrefix("script-src") }, v.joined(separator: ", "))
        // connect-src allows https: by manifest (MusicBrainz / discovery data); that is data, not code.
        check("CSP keeps script-src local while connect-src follows manifest.web.network", (r["csp"] as? String).map { $0.contains("script-src 'self' 'wasm-unsafe-eval';") && $0.contains("connect-src 'self' https:") } ?? false, "\(r["csp"] ?? "nil")")
        check("scheme handler: unlisted path → 404", "\(r["unlisted"] ?? "")" == "404", "\(r["unlisted"] ?? "nil")")
        check("scheme handler: encoded traversal not served", "\(r["traversal"] ?? "")" != "200", "\(r["traversal"] ?? "nil")")
        check("scheme handler: listed file → 200 with CSP header", "\(r["listed"] ?? "")" == "200" && (r["csp"] as? String)?.contains("default-src 'self'") == true, "\(r["listed"] ?? "nil")")
    }

    // MARK: helpers

    /// Runs an async function body in the page world; the body must return a JSON string.
    private static func json(_ wv: WKWebView, _ body: String, args: [String: Any] = [:]) async -> [String: Any] {
        do {
            let v: Any? = try await wv.callAsyncJavaScript(body, arguments: args, in: nil, contentWorld: .page)
            guard let s = v as? String, let d = s.data(using: .utf8),
                  let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { return ["__error": "non-JSON result: \(String(describing: v))"] }
            return o
        } catch {
            return ["__error": "\(error)"]
        }
    }

    private static func writeSineWav(to url: URL, hz: Double, seconds: Double, rate: Double) throws {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { throw IPWAError(.nativeFailure, "format") }
        let frames = AVAudioFrameCount(seconds * rate)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { throw IPWAError(.nativeFailure, "buffer") }
        buf.frameLength = frames
        let p = buf.floatChannelData![0]
        for i in 0..<Int(frames) { p[i] = Float(0.5 * sin(2 * Double.pi * hz * Double(i) / rate)) }
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try f.write(from: buf)
    }

    private static func sha256hex(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    private static func write(done: Bool) {
        let failedRequired = checks.filter { ($0["required"] as? Bool) == true && ($0["ok"] as? Bool) != true }.count
        let out: [String: Any] = [
            "schema": "ipwa.ios.selftest.v1",
            "done": done,
            "info": info,
            "passed": checks.filter { ($0["ok"] as? Bool) == true }.count,
            "failedRequired": failedRequired,
            "total": checks.count,
            "checks": checks,
        ]
        guard let docs = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true),
              let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: docs.appendingPathComponent("ipwa-selftest.json"), options: .atomic)
    }
}
#endif
