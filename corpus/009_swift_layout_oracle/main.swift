// ORACLE-01 — oráculo Swift ejecutable y independiente del artefacto Darwin.
//
// Usa el swiftc nativo de Linux para imprimir MemoryLayout. NO es el binario
// del artefacto: es el compilador el que define el contrato de layout, y aquí
// se fija de forma reproducible para los casos que el artefacto afirma tener.
//
// Diferencia declarada: target Linux x86_64 vs arm64-apple-ios. Tamaños de
// puntero y de Int coinciden (8), y las reglas de layout de structs son las
// mismas del mismo compilador; aun así, la comparación es de CONTRATO, no de
// binario.
import Foundation

struct Empty {}

struct OneField { var a: Int }
struct TwoFields { var a: Int; var b: Bool }
struct Padded { var a: Bool; var b: Int64 }
struct ThreeWords { var a: Int; var b: Int; var c: Bool }

// Réplica del tipo real de ISyWebKitCore (Metadata/TrackMetadata.swift).
struct TrackMetadataLikeness {
    var id: String?
    var title: String?
    var artist: String?
    var album: String?
    var artworkURL: URL?
    var canonicalURL: URL?
    var durationMS: Int?
}

// Réplica de ProviderSnapshot (Bridge/ProviderBridge.swift): 5 campos.
struct ProviderSnapshotLikeness {
    var schema: String
    var provider: String
    var track: TrackMetadataLikeness
    var playback: PlaybackLikeness
    var capabilities: CapabilitiesLikeness
}
struct PlaybackLikeness { var state: Int; var positionMS: Int; var durationMS: Int }
struct CapabilitiesLikeness { var canSeek: Bool; var canSkip: Bool; var canAutoplay: Bool }

func report<T>(_ t: T.Type, _ name: String) {
    print("\(name)\tsize=\(MemoryLayout<T>.size)\tstride=\(MemoryLayout<T>.stride)\talign=\(MemoryLayout<T>.alignment)")
}

report(Empty.self, "Empty")
report(OneField.self, "OneField")
report(TwoFields.self, "TwoFields")
report(Padded.self, "Padded")
report(ThreeWords.self, "ThreeWords")
report(TrackMetadataLikeness.self, "TrackMetadataLikeness")
report(ProviderSnapshotLikeness.self, "ProviderSnapshotLikeness")
