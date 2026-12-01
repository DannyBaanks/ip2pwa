// Native audio owner for ISyMusic inside the IPWA host.
//
//   AVAudioPlayerNode → AVAudioUnitEQ (10 bands) → mainMixerNode → output
//                                       └─ tap (2048 frames) → SpectrumAnalyzer (vDSP FFT)
//
// Why native: upstream ISyMusic disabled its Web Audio EQ (FEATURES.dsp=false) because
// WebKit suspends the AudioContext in background and playback stuttered/repeated on
// return. AVAudioEngine under an active `.playback` session keeps rendering in background
// and on the lock screen (with UIBackgroundModes=audio), so EQ no longer depends on the
// page being alive.
//
// Single owner: while this capability owns playback, the page's <audio> is paused by the
// JS facade (ipwa/runtime/audio.js). The page never reads files: playback uses tokens
// issued by FilesImportCapability (Swift cannot read OPFS).
//
// STATUS: compiled and run in the iOS Simulator by CI (App/SelfTest.swift): load, play,
// pause, seek, stop, EQ enable, spectrum, malformed-file rejection, plus an offline render
// of AVAudioUnitEQ. Background audio, lock screen, interruptions and route changes need a
// physical device and are NOT_DEMONSTRATED (docs/ipwa/CAPABILITY-MATRIX.md).
#if canImport(AVFoundation) && canImport(MediaPlayer) && canImport(UIKit)
import AVFoundation
import Foundation
import IPWACore
import MediaPlayer

@MainActor
public final class AudioEngineCapability: IPWACapability {
    public let id = "audio.playback"
    public let version = 1
    public let impl = "swift-adapted"
    public var permissions: [String: String] { [:] }

    enum State: String { case idle, loading, ready, playing, paused, stopped, interrupted, error }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    let eq = AVAudioUnitEQ(numberOfBands: 10)
    let analyzer = SpectrumAnalyzer(fftSize: 2048)
    private let files: FilesImportCapability
    private let emit: (String, String, [String: Any]) -> Void

    private var file: AVAudioFile?
    private var token: String?
    private var meta: (title: String?, artist: String?) = (nil, nil)
    private var segmentStart: AVAudioFramePosition = 0
    private var pausedPosition: Double = 0
    private var state: State = .idle
    private var lastError: String?
    private var generation = 0 // invalidates completion handlers of superseded schedules
    private var wasPlayingBeforeInterruption = false
    private var observers: [NSObjectProtocol] = []

    public init(files: FilesImportCapability, emit: @escaping (String, String, [String: Any]) -> Void) {
        self.files = files
        self.emit = emit
        engine.attach(player)
        engine.attach(eq)
        engine.connect(player, to: eq, format: nil)
        engine.connect(eq, to: engine.mainMixerNode, format: nil)
        eq.bypass = true
        installTapIfPossible()
        observe()
        configureRemoteCommands()
    }

    private var tapInstalled = false

    /// player → EQ → mixer in ONE format. AVAudioUnitEQ is an effect: it cannot convert, so
    /// its input and output formats must match; the mixer converts to the hardware format.
    /// (Found by the simulator self-test: reconnecting only player → EQ made engine.start()
    /// fail with kAudioUnitErr_FormatNotSupported, -10868.)
    private func route(format: AVAudioFormat) {
        let wasRunning = engine.isRunning
        if wasRunning { engine.pause() }
        engine.disconnectNodeOutput(player)
        engine.disconnectNodeOutput(eq)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        if wasRunning { try? engine.start() }
    }

    /// The spectrum tap needs a real output format. With no output device the mixer reports
    /// 0 Hz / 0 channels and installTap would raise an Objective-C exception, so the tap is
    /// installed lazily (here at init if possible, otherwise once the engine has started).
    private func installTapIfPossible() {
        guard !tapInstalled else { return }
        let fmt = engine.mainMixerNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return }
        let analyzer = self.analyzer
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 2048, format: fmt) { buffer, _ in
            analyzer.push(buffer) // audio thread; analyzer is lock-protected
        }
        tapInstalled = true
    }

    // MARK: IPWACapability

    public func call(method: String, args: Args) async throws -> [String: Any] {
        switch method {
        case "load":
            try args.only(["token", "startAt", "title", "artist"])
            let t = try args.string("token", maxLength: 80, pattern: BridgeContractV1.tokenPattern)!
            let start = try args.double("startAt", min: 0, max: 86_400, optional: true) ?? 0
            meta = (try args.string("title", maxLength: 256, optional: true), try args.string("artist", maxLength: 256, optional: true))
            try load(token: t, startAt: start)
        case "play": try args.only([]); try play()
        case "pause": try args.only([]); pause()
        case "stop": try args.only([]); stop()
        case "getState": try args.only([])
        case "seek":
            try args.only(["position"])
            try seek(to: try args.double("position", min: 0, max: 86_400)!)
        case "setVolume":
            try args.only(["volume"])
            player.volume = Float(try args.double("volume", min: 0, max: 1)!) // app-level gain, not the system volume
        default:
            throw IPWAError(.methodDenied, "audio.playback.\(method)")
        }
        return snapshot()
    }

    // MARK: transport

    private func load(token t: String, startAt: Double) throws {
        guard let url = files.url(for: t) else { throw IPWAError(.invalidArgs, "unknown or released import token") }
        state = .loading
        generation += 1
        player.stop()
        do {
            let f = try AVAudioFile(forReading: url)
            guard f.length > 0 else { throw IPWAError(.invalidArgs, "empty or undecodable audio file") }
            // reconnect with the file's processing format so the EQ sees the native rate
            route(format: f.processingFormat)
            file = f
            token = t
            try schedule(from: min(startAt, duration(f)))
            pausedPosition = min(startAt, duration(f))
            state = .ready
            lastError = nil
            updateNowPlaying()
        } catch let e as IPWAError {
            state = .error; lastError = e.message; throw e
        } catch {
            // malformed audio: typed error, no fake success
            state = .error; lastError = "decode failed"
            throw IPWAError(.invalidArgs, "audio file could not be decoded: \(error.localizedDescription)")
        }
    }

    private func play() throws {
        guard file != nil else { throw IPWAError(.invalidArgs, "nothing loaded") }
        try activateSession()
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch { state = .error; throw IPWAError(.nativeFailure, "AVAudioEngine failed to start: \(error.localizedDescription)") }
        }
        installTapIfPossible()
        if state == .stopped { try schedule(from: 0) }
        player.play()
        state = .playing
        updateNowPlaying()
        emitState()
    }

    private func pause() {
        pausedPosition = currentPosition()
        player.pause()
        if state == .playing { state = .paused }
        updateNowPlaying()
        emitState()
    }

    private func stop() {
        generation += 1
        player.stop()
        pausedPosition = 0
        segmentStart = 0
        state = file == nil ? .idle : .stopped
        updateNowPlaying()
        emitState()
    }

    private func seek(to position: Double) throws {
        guard let f = file else { throw IPWAError(.invalidArgs, "nothing loaded") }
        let wasPlaying = player.isPlaying
        generation += 1
        player.stop()
        let p = min(position, duration(f))
        try schedule(from: p)
        pausedPosition = p
        if wasPlaying { player.play() }
        updateNowPlaying()
        emitState()
    }

    private func schedule(from seconds: Double) throws {
        guard let f = file else { return }
        let sr = f.processingFormat.sampleRate
        let start = AVAudioFramePosition((seconds * sr).rounded(.down))
        let remaining = f.length - start
        segmentStart = start
        guard remaining > 0 else { return }
        let gen = generation
        player.scheduleSegment(f, startingFrame: start, frameCount: AVAudioFrameCount(remaining), at: nil,
                               completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, gen == self.generation else { return } // superseded by seek/stop/load
                self.state = .stopped
                self.pausedPosition = 0
                self.emit("audio.playback", "audio.ended", ["token": self.token ?? ""])
                self.emitState()
            }
        }
    }

    // MARK: state

    private func duration(_ f: AVAudioFile) -> Double { Double(f.length) / f.processingFormat.sampleRate }

    private func currentPosition() -> Double {
        guard let f = file else { return 0 }
        guard player.isPlaying, let nodeTime = player.lastRenderTime, let pt = player.playerTime(forNodeTime: nodeTime) else {
            return pausedPosition
        }
        let pos = Double(segmentStart + pt.sampleTime) / f.processingFormat.sampleRate
        return max(0, min(pos, duration(f)))
    }

    func snapshot() -> [String: Any] {
        var s: [String: Any] = [
            "owner": "native",
            "state": state.rawValue,
            "position": currentPosition(),
            "duration": file.map { duration($0) as Any } ?? NSNull(),
            "volume": Double(player.volume),
            "token": token as Any? ?? NSNull(),
            "eqEnabled": !eq.bypass,
        ]
        if let e = lastError { s["error"] = String(e.prefix(256)) }
        return s
    }

    private func emitState() { emit("audio.playback", "audio.state", snapshot()) }

    // MARK: session, interruptions, routes, engine reconfiguration

    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            // Exclusive playback (no .mixWithOthers): ISyMusic is a music player and should
            // own the lock screen / Now Playing, unlike ISyWebKit's mixing configuration.
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            throw IPWAError(.nativeFailure, "AVAudioSession activation failed: \(error.localizedDescription)")
        }
    }

    private func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.handleInterruption(n) }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.handleRouteChange(n) }
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        })
    }

    private func handleInterruption(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = state == .playing
            pausedPosition = currentPosition()
            if state == .playing { state = .interrupted }
            emit("audio.playback", "audio.interruption", ["phase": "began"])
        case .ended:
            let opts = AVAudioSession.InterruptionOptions(rawValue: n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            let shouldResume = opts.contains(.shouldResume) && wasPlayingBeforeInterruption
            emit("audio.playback", "audio.interruption", ["phase": "ended", "shouldResume": shouldResume])
            if shouldResume {
                try? seek(to: pausedPosition)
                try? play()
            } else if state == .interrupted {
                state = .paused
            }
        @unknown default: break
        }
        emitState()
    }

    private func handleRouteChange(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        let name: String
        switch reason {
        case .newDeviceAvailable: name = "newDevice"
        case .oldDeviceUnavailable:
            name = "oldDeviceUnavailable"
            if state == .playing { pause() } // headphones unplugged → pause (HIG)
        case .categoryChange: name = "categoryChange"
        case .override: name = "override"
        default: name = "other"
        }
        let output = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? ""
        emit("audio.playback", "audio.route", ["reason": name, "output": String(output.prefix(64))])
    }

    private func handleConfigurationChange() {
        // The engine stops itself when the hardware format changes; resume where we were.
        let wasPlaying = state == .playing
        let pos = currentPosition()
        generation += 1
        player.stop()
        if let f = file { route(format: f.processingFormat) }
        try? schedule(from: pos)
        pausedPosition = pos
        if wasPlaying { try? play() }
    }

    // MARK: lock screen / remote commands

    private func configureRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return .commandFailed }
                do { try self.play() } catch { return .commandFailed }
                self.emit("audio.playback", "audio.remoteCommand", ["command": "play"])
                return .success
            }
        }
        c.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pause()
                self?.emit("audio.playback", "audio.remoteCommand", ["command": "pause"])
                return .success
            }
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return .commandFailed }
                if self.state == .playing { self.pause() } else { try? self.play() }
                self.emit("audio.playback", "audio.remoteCommand", ["command": "togglePlayPause"])
                return .success
            }
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] ev in
            MainActor.assumeIsolated {
                guard let self, let e = ev as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                do { try self.seek(to: e.positionTime) } catch { return .commandFailed }
                self.emit("audio.playback", "audio.remoteCommand", ["command": "changePlaybackPosition", "position": e.positionTime])
                return .success
            }
        }
        // The queue lives in ISyMusic (JS). next/previous are forwarded; if the page is
        // suspended in background they cannot be served — see CAPABILITY-MATRIX limits.
        c.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.emit("audio.playback", "audio.remoteCommand", ["command": "nextTrack"]); return .success }
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.emit("audio.playback", "audio.remoteCommand", ["command": "previousTrack"]); return .success }
        }
    }

    private func updateNowPlaying() {
        guard let f = file else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyPlaybackDuration: duration(f),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentPosition(),
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? 1.0 : 0.0,
        ]
        if let t = meta.title { info[MPMediaItemPropertyTitle] = t }
        if let a = meta.artist { info[MPMediaItemPropertyArtist] = a }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

/// audio.equalizer — operates on the same engine's AVAudioUnitEQ.
@MainActor
public final class EqualizerCapability: IPWACapability {
    public let id = "audio.equalizer"
    public let version = 1
    public let impl = "swift-adapted"
    public var permissions: [String: String] { [:] }
    private let audio: AudioEngineCapability
    private var bands = 0
    private var preamp = 0.0

    public init(audio: AudioEngineCapability) { self.audio = audio }

    /// The single place band specs reach AVAudioUnitEQ (also used by the self-test's offline
    /// measurement, so what is measured is this code, not a copy).
    public nonisolated static func apply(_ specs: [EQBandSpec], preampDb: Double, to eq: AVAudioUnitEQ) {
        for (i, band) in eq.bands.enumerated() {
            guard i < specs.count else { band.bypass = true; continue }
            let s = specs[i]
            band.filterType = s.kind == .parametric ? .parametric : (s.kind == .lowShelf ? .lowShelf : .highShelf)
            band.frequency = Float(s.frequency)
            band.gain = Float(s.gainDb)
            band.bandwidth = Float(s.bandwidthOct)
            band.bypass = false
        }
        eq.globalGain = Float(preampDb)
    }

    public func call(method: String, args: Args) async throws -> [String: Any] {
        switch method {
        case "setEqualizer":
            try args.only(["bands", "preampDb"])
            let pre = try args.double("preampDb", min: -24, max: 6)!
            let list = try args.array("bands", maxItems: 16)
            guard !list.isEmpty, list.count <= audio.eq.bands.count else { throw IPWAError(.invalidArgs, "1…\(audio.eq.bands.count) bands") }
            var specs: [EQBandSpec] = []
            for item in list {
                guard case .object(let o) = item else { throw IPWAError(.invalidArgs, "band must be an object") }
                let a = Args(o)
                try a.only(["type", "frequency", "gainDb", "bandwidthOct"])
                guard let kind = EQFilterKind(rawValue: try a.string("type", maxLength: 16)!) else { throw IPWAError(.invalidArgs, "band type") }
                specs.append(EQBandSpec(kind: kind,
                                        frequency: try a.double("frequency", min: 20, max: 20_000)!,
                                        gainDb: try a.double("gainDb", min: -12, max: 12)!,
                                        bandwidthOct: try a.double("bandwidthOct", min: 0.05, max: 5)!))
            }
            Self.apply(specs, preampDb: pre, to: audio.eq)
            bands = specs.count
            preamp = pre
        case "enableEqualizer":
            try args.only(["enabled"])
            audio.eq.bypass = !(try args.bool("enabled"))
        default:
            throw IPWAError(.methodDenied, "audio.equalizer.\(method)")
        }
        return ["enabled": !audio.eq.bypass, "bands": bands, "preampDb": preamp]
    }
}

/// audio.spectrum — read-only; feeds the optional visualizer, never owns playback.
@MainActor
public final class SpectrumCapability: IPWACapability {
    public let id = "audio.spectrum"
    public let version = 1
    public let impl = "swift-adapted"
    public var permissions: [String: String] { [:] }
    private let audio: AudioEngineCapability
    public init(audio: AudioEngineCapability) { self.audio = audio }

    public func call(method: String, args: Args) async throws -> [String: Any] {
        guard method == "getSpectrum" else { throw IPWAError(.methodDenied, "audio.spectrum.\(method)") }
        try args.only(["bins"])
        let d = try args.double("bins", min: 16, max: 128)!
        let n = Int(d)
        guard Double(n) == d, [16, 32, 64, 128].contains(n) else { throw IPWAError(.invalidArgs, "bins must be 16, 32, 64 or 128") }
        let snap = audio.analyzer.snapshot(bins: n)
        return ["bins": snap.bins, "sampleRate": snap.sampleRate, "frameTime": snap.frameTime]
    }
}
#endif
