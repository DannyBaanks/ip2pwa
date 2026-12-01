// Hann-windowed real FFT (vDSP) on the mixer tap; log-spaced bins normalised to [0,1]
// over -90…0 dBFS. push() runs on the audio render thread; snapshot() on the main actor.
#if canImport(Accelerate) && canImport(AVFoundation)
import Accelerate
import AVFoundation
import Foundation

public final class SpectrumAnalyzer: @unchecked Sendable {
    private let n: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private var window: [Float]
    private var magnitudesDb: [Float]
    private var sampleRate: Double = 44_100
    private var frameTime: Double = 0
    private let lock = NSLock()

    public init(fftSize: Int) {
        precondition(fftSize > 0 && fftSize & (fftSize - 1) == 0, "power of two")
        n = fftSize
        log2n = vDSP_Length(log2(Double(fftSize)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        magnitudesDb = [Float](repeating: -120, count: fftSize / 2)
        var w = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&w, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        window = w
        // Coherent gain measured from the actual window instead of assuming a formula for
        // vDSP_HANN_NORM: a full-scale sine centred on a bin then reads 0 dBFS. Mirrored and
        // executed in fixtures/dsp/eq-reference.mjs (spectrumDb / spectrumBins).
        var mean: Float = 0
        vDSP_meanv(w, 1, &mean, vDSP_Length(fftSize))
        powerScale = 1 / (Float(fftSize) * mean * Float(fftSize) * mean)
    }
    private var powerScale: Float = 0

    deinit { vDSP_destroy_fftsetup(setup) }

    public func push(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData, Int(buffer.frameLength) >= n else { return }
        var frame = [Float](repeating: 0, count: n)
        var mags = [Float](repeating: 0, count: n / 2)
        let count = vDSP_Length(n), half = vDSP_Length(n / 2)
        // In-place vDSP ops take the same pointer as input and output (one exclusive access).
        frame.withUnsafeMutableBufferPointer { fb in
            let f = fb.baseAddress!
            // mono mix of the first two channels
            if Int(buffer.format.channelCount) >= 2 {
                vDSP_vadd(ch[0], 1, ch[1], 1, f, 1, count)
                var k: Float = 0.5
                vDSP_vsmul(f, 1, &k, f, 1, count)
            } else {
                f.update(from: ch[0], count: n)
            }
            window.withUnsafeBufferPointer { wb in vDSP_vmul(f, 1, wb.baseAddress!, 1, f, 1, count) }
        }
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBufferPointer { fp in
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, half)
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                mags.withUnsafeMutableBufferPointer { mb in vDSP_zvmags(&split, 1, mb.baseAddress!, 1, half) }
            }
        }
        // power → dBFS. zrip returns 2×DFT, so a sine of amplitude A centred on bin k gives
        // |X_k| = A·N·cg (cg = window mean); powerScale = 1/(N·cg)² maps A = 1 to 0 dBFS.
        mags.withUnsafeMutableBufferPointer { mb in
            let m = mb.baseAddress!
            var scale = powerScale
            vDSP_vsmul(m, 1, &scale, m, 1, half)
            var floor: Float = 1e-12
            vDSP_vthr(m, 1, &floor, m, 1, half)
            var one: Float = 1
            vDSP_vdbcon(m, 1, &one, m, 1, half, 0)
        }

        lock.lock()
        magnitudesDb = mags
        sampleRate = buffer.format.sampleRate
        frameTime = Date().timeIntervalSince1970
        lock.unlock()
    }

    public struct Snapshot { public let bins: [Double]; public let sampleRate: Double; public let frameTime: Double }

    public func snapshot(bins: Int) -> Snapshot {
        lock.lock()
        let db = magnitudesDb, sr = sampleRate, t = frameTime
        lock.unlock()
        let nyquist = sr / 2
        let fMin = 20.0, fMax = min(20_000.0, nyquist)
        var out = [Double](repeating: 0, count: bins)
        for b in 0..<bins {
            let lo = fMin * pow(fMax / fMin, Double(b) / Double(bins))
            let hi = fMin * pow(fMax / fMin, Double(b + 1) / Double(bins))
            let i0 = max(1, Int(lo / nyquist * Double(db.count)))
            let i1 = min(db.count - 1, max(i0, Int(hi / nyquist * Double(db.count))))
            var peak: Float = -120
            for i in i0...i1 { peak = max(peak, db[i]) }
            out[b] = max(0, min(1, (Double(peak) + 90) / 90))
        }
        return Snapshot(bins: out, sampleRate: sr, frameTime: max(0, t))
    }
}
#endif
