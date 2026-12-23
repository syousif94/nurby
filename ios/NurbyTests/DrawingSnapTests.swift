import Foundation
import simd
import Testing
@testable import Nurby

/// What a measurement's points catch, and the red crosses shown around the pointer.
@MainActor struct DrawingSnapTests {
    /// A long line crossed by hatching close to its middle (never at it), and half an ellipse (a sampled path).
    private func crowded() async throws -> DrawingDocument {
        var o = ["0", "SECTION", "2", "HEADER", "9", "$INSUNITS", "70", "4", "0", "ENDSEC", "0", "SECTION", "2", "ENTITIES"]
        func line(_ v: Double...) { o += ["0", "LINE", "8", "0", "10", "\(v[0])", "20", "\(v[1])", "11", "\(v[2])", "21", "\(v[3])"] }
        line(-80, 0, 80, 0)
        for i in -10...10 {
            let x = Double(i) * 4 + 1.5
            line(x - 10, -14, x + 10, 14)
            line(x + 10, -14, x - 10, 14)
        }
        o += ["0", "ELLIPSE", "8", "0", "10", "0", "20", "60", "11", "60", "21", "0", "40", "0.4", "41", "0", "42", "\(Double.pi)"]
        o += ["0", "ENDSEC", "0", "EOF"]
        let url = FileManager.default.temporaryDirectory.appending(path: "snap-\(UUID().uuidString).dxf")
        try (o.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let doc = try await DrawingDocument.open(url)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: doc.url)
        doc.size = CGSize(width: 800, height: 800)
        doc.ppm = 4
        doc.choose(.distance)
        return doc
    }

    @Test func aMiddleAmongCrossingsIsCaught() async throws {
        let doc = try await crowded()
        let s = doc.screen(P2(0, 0))
        // Hatching crosses the line 6 pt to the right: a point a little that way still catches the middle; a plain crossing still catches.
        #expect(doc.snap(CGPoint(x: s.x + 3, y: s.y + 2)).kind == .middle)
        #expect(doc.snap(doc.screen(P2(23.5, 2.8))).kind == .intersection)
    }

    @Test func onlyAFewCrossesAndNoCrossings() async throws {
        let doc = try await crowded()
        doc.pointer = doc.snap(doc.screen(P2(0, 0)))
        #expect(doc.marks.contains { $0.kind == .middle && simd_distance($0.at, .zero) < 1e-6 })
        #expect(doc.marks.count <= 6)
        #expect(!doc.marks.contains { $0.kind == .intersection })
    }

    @Test func aSampledPathsJointsAreNotCrossings() async throws {
        let doc = try await crowded()
        doc.center = P2(0, 84)
        #expect(!doc.places(near: P2(0, 84), reach: 90).contains { $0.kind == .intersection })
        let s = doc.screen(P2(0, 84))
        #expect(doc.snap(CGPoint(x: s.x + 5, y: s.y)).kind == .middle)
    }
}
