// Unit tests for the Foundation-only core. Run by CI job ios-host with `swift test` (macOS)
// and `xcodebuild test` (iOS Simulator).
// Vectors mirror tools/ipwa/test/*.test.mjs so both sides can be compared once compiled.
import XCTest
@testable import IPWACore

final class IPWACoreTests: XCTestCase {
    func testPathRules() throws {
        XCTAssertNoThrow(try PackageRules.segments(of: "web/index.html"))
        for bad in ["../x", "web/../../etc/passwd", "/abs", "web//a", "web/./a", "C:/x", "web\\a", "top.txt", "web/a:b", "web/"] {
            XCTAssertThrowsError(try PackageRules.segments(of: bad), bad)
        }
    }

    func testIntegrityParsing() throws {
        let h = String(repeating: "a", count: 64)
        XCTAssertEqual(try PackageRules.parseIntegrity("\(h)  manifest.json\n\(h)  web/index.html\n").count, 2)
        XCTAssertThrowsError(try PackageRules.parseIntegrity("\(h)  web/index.html\n\(h)  manifest.json\n")) // unsorted
        XCTAssertThrowsError(try PackageRules.parseIntegrity("\(h)  manifest.json\n\(h)  manifest.json\n")) // duplicate
        XCTAssertThrowsError(try PackageRules.parseIntegrity("\(h)  manifest.json")) // no trailing LF
        XCTAssertThrowsError(try PackageRules.parseIntegrity("\(h) manifest.json\n")) // one space
    }

    func testEQMapping() throws {
        // Q = 1.1 ↔ 1.2701 octaves (same constant as fixtures/dsp/eq-reference.mjs)
        XCTAssertEqual(EQMapping.bandwidthOctaves(fromQ: 1.1), 1.270_123_4, accuracy: 1e-6)
        XCTAssertEqual(EQMapping.q(fromBandwidthOctaves: EQMapping.bandwidthOctaves(fromQ: 1.1)), 1.1, accuracy: 1e-9)
        let bands = try EQMapping.isymusicToBands(gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(bands.first?.kind, .lowShelf)
        XCTAssertEqual(bands.last?.kind, .highShelf)
        XCTAssertThrowsError(try EQMapping.isymusicToBands(gains: [0]))
    }

    func testEnvelope() throws {
        let r = try BridgeEnvelope.decode(#"{"v":1,"id":3,"cap":"audio.playback","method":"seek","args":{"position":12.5}}"#)
        XCTAssertEqual(r.id, 3)
        XCTAssertEqual(try Args(r.args).double("position", min: 0, max: 86400), 12.5)
        XCTAssertThrowsError(try BridgeEnvelope.decode(#"{"v":2,"id":1,"cap":"x","method":"y","args":{}}"#))
        XCTAssertThrowsError(try BridgeEnvelope.decode(#"{"v":1,"id":1,"cap":"x","method":"y","args":{},"eval":"x"}"#))
        XCTAssertThrowsError(try Args(["position": .number(-1)]).double("position", min: 0, max: 1))
        XCTAssertThrowsError(try Args(["volume": .number(0.5), "extra": .bool(true)]).only(["volume"]))
        XCTAssertNil(BridgeContractV1.methods["webkit.evaluateJavaScript"])
    }
}
