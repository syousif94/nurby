import PencilKit
import Testing
@testable import Nurby

struct DrawModeTests {
    private func stroke(_ points: [CGPoint]) -> PKStroke {
        let path = PKStrokePath(controlPoints: points.enumerated().map { i, p in
            PKStrokePoint(location: p, timeOffset: Double(i) * 0.01, size: CGSize(width: 5, height: 5), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }, creationDate: .now)
        return PKStroke(ink: PKInk(.pen, color: .orange), path: path)
    }

    @Test func samplesKeepTheEnds() throws {
        let line = stroke((0...40).map { CGPoint(x: 100 + CGFloat($0) * 10, y: 50) })
        let s = try #require(DrawController.samples(PKDrawing(strokes: [line])).first)
        #expect(s.count == 12)
        #expect(abs(s[0].x - 100) < 8 && abs(s[11].x - 500) < 8)
        #expect(zip(s, s.dropFirst()).allSatisfy { $0.x < $1.x })
    }

    @Test func uprightStrokes() throws {
        let up = try #require(DrawController.upright([CGPoint(x: 50, y: 200), CGPoint(x: 53, y: 150), CGPoint(x: 51, y: 100)]))
        #expect(up.low.y == 200 && up.high.y == 100)
        #expect(DrawController.upright([CGPoint(x: 0, y: 100), CGPoint(x: 100, y: 0)]) == nil)   // slanted
        #expect(DrawController.upright([CGPoint(x: 0, y: 10), CGPoint(x: 0, y: 0)]) == nil)      // a dot
    }

    @Test func strokesStayOnTheModelWhenTheViewResizes() {
        let t = DrawCanvasView.fit(from: CGSize(width: 1000, height: 800), to: CGSize(width: 600, height: 400))
        #expect(CGPoint(x: 500, y: 400).applying(t) == CGPoint(x: 300, y: 200))   // the middle stays the middle
        #expect(CGPoint(x: 700, y: 400).applying(t) == CGPoint(x: 400, y: 200))   // scaled with the height
    }

    @MainActor @Test func contextOnlyForDrawings() {
        #expect(AgentSession.drawingContext([]).isEmpty)
        let c = AgentSession.drawingContext(["Stroke 1: (0.0, 0.0, 0.0)"])
        #expect(c.contains("orange") && c.contains("Stroke 1"))
    }
}
