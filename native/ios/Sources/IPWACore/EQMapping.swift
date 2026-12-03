// Mapping ISyMusic's Web Audio EQ (web/app.js) to AVAudioUnitEQ band parameters.
//
// ISyMusic: 10 BiquadFilterNodes at 31…16000 Hz, Q = 1.1, first band "lowshelf", last
// "highshelf", the rest "peaking"; gains in dB; a preamp GainNode.
// AVAudioUnitEQ: per band filterType (.parametric/.lowShelf/.highShelf), frequency (Hz),
// gain (dB), bandwidth (OCTAVES), plus globalGain (dB).
//
// Peaking Q → bandwidth in octaves (RBJ cookbook relation, digital-domain approximation):
//     1/Q = 2 sinh( ln(2)/2 · BW )   ⇒   BW = (2/ln 2) · asinh( 1/(2Q) )
// For Q = 1.1: BW ≈ 1.2701 octaves (1.27012342…, checked by tools/ipwa/test/dsp.test.mjs). Shelves in Web Audio ignore Q (slope S = 1);
// AVAudioUnitEQ shelves ignore bandwidth. Whether Apple's parametric filter matches the
// RBJ peaking response exactly is NOT documented; fixtures/dsp defines the on-device
// measurement that would decide it (status: NOT_DEMONSTRATED).
import Foundation

public enum EQFilterKind: String, Sendable { case parametric, lowShelf, highShelf }

public struct EQBandSpec: Equatable, Sendable {
    public var kind: EQFilterKind
    public var frequency: Double
    public var gainDb: Double
    public var bandwidthOct: Double
    public init(kind: EQFilterKind, frequency: Double, gainDb: Double, bandwidthOct: Double) {
        self.kind = kind; self.frequency = frequency; self.gainDb = gainDb; self.bandwidthOct = bandwidthOct
    }
}

public enum EQMapping {
    public static let isymusicBands: [Double] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public static let isymusicQ = 1.1

    public static func bandwidthOctaves(fromQ q: Double) -> Double {
        precondition(q > 0)
        return (2.0 / log(2.0)) * asinh(1.0 / (2.0 * q))
    }

    public static func q(fromBandwidthOctaves bw: Double) -> Double {
        1.0 / (2.0 * sinh(log(2.0) / 2.0 * bw))
    }

    /// ISyMusic gains (10 values, dB) → AVAudioUnitEQ band specs.
    public static func isymusicToBands(gains: [Double]) throws -> [EQBandSpec] {
        guard gains.count == isymusicBands.count else { throw IPWAError(.invalidArgs, "expected \(isymusicBands.count) gains") }
        let bw = bandwidthOctaves(fromQ: isymusicQ)
        return isymusicBands.enumerated().map { i, f in
            let kind: EQFilterKind = i == 0 ? .lowShelf : (i == isymusicBands.count - 1 ? .highShelf : .parametric)
            return EQBandSpec(kind: kind, frequency: f, gainDb: max(-12, min(12, gains[i])), bandwidthOct: bw)
        }
    }
}
