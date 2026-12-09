import CoreGraphics
import Testing
@testable import VisualizationKit

@Suite("RingLayout")
struct RingLayoutTests {
    @Test("Slices are proportional, ordered and separated by gaps")
    func proportionalSlices() throws {
        let slices = RingLayout.slices(
            for: [RingValue(id: "a", value: 3), RingValue(id: "b", value: 1)],
            gap: 0.01, minimumSpan: 0
        )
        try #require(slices.count == 2)
        #expect(slices.map(\.id) == ["a", "b"])
        #expect(abs(slices[0].span / slices[1].span - 3) < 1e-9)
        #expect(abs(slices[1].start - slices[0].end - 0.01) < 1e-9)
        // Slices plus gaps make exactly one turn.
        #expect(abs(slices.reduce(0) { $0 + $1.span } + 0.02 - 1) < 1e-9)
    }

    @Test("Tiny values stay visible")
    func minimumSpan() {
        let slices = RingLayout.slices(
            for: [RingValue(id: "big", value: 1_000_000), RingValue(id: "tiny", value: 1)],
            gap: 0, minimumSpan: 0.02
        )
        #expect(slices.last.map { $0.span >= 0.019 } == true)
    }

    @Test("Zero, negative and non-finite values are skipped")
    func invalidValues() {
        let slices = RingLayout.slices(for: [
            RingValue(id: "zero", value: 0),
            RingValue(id: "negative", value: -5),
            RingValue(id: "nan", value: .nan),
            RingValue(id: "only", value: 2),
        ])
        #expect(slices.map(\.id) == ["only"])
        #expect(slices.first.map { abs($0.span - 1) < 1e-9 } == true)
        #expect(RingLayout.slices(for: []).isEmpty)
    }

    @Test("Finds the slice under the pointer on the band, clockwise from 12 o'clock")
    func hitTesting() {
        let slices = RingLayout.slices(
            for: [RingValue(id: "a", value: 1), RingValue(id: "b", value: 1), RingValue(id: "c", value: 2)],
            gap: 0.02, minimumSpan: 0
        )
        let size = CGSize(width: 200, height: 200)
        // The band runs from 74 to 100 points out from the center at (100, 100).
        func hit(_ x: Double, _ y: Double) -> String? {
            RingLayout.slice(at: CGPoint(x: x, y: y), in: size, lineWidth: 26, tolerance: 0, among: slices)
        }
        // a runs from 0.01 to 0.245 of a turn, b from 0.265 to 0.5, c from 0.52 to 0.99.
        #expect(hit(100 + 87 * 0.7071, 100 - 87 * 0.7071) == "a") // half past one
        #expect(hit(100 + 87 * 0.866, 100 + 87 * 0.5) == "b") // 4 o'clock
        #expect(hit(100 - 87 * 0.5, 100 + 87 * 0.866) == "c") // 7 o'clock
        #expect(hit(100 - 87, 100) == "c") // 9 o'clock
        #expect(hit(187, 100) == nil) // 3 o'clock is the gap between a and b
        #expect(hit(100, 13) == nil) // 12 o'clock is the gap before a
        #expect(hit(100, 100) == nil) // the hole
        #expect(hit(100, 140) == nil) // inside the band's inner edge
        #expect(hit(199.9, 199.9) == nil) // outside the ring
        // A frame wider than tall keeps the ring centered, sized by the shorter side.
        let wide = CGSize(width: 400, height: 200)
        #expect(RingLayout.slice(at: CGPoint(x: 200 + 87 * 0.866, y: 100 + 87 * 0.5), in: wide, lineWidth: 26,
                                 tolerance: 0, among: slices) == "b")
        #expect(RingLayout.slice(at: CGPoint(x: 187, y: 100), in: wide, lineWidth: 26, tolerance: 0, among: slices) == nil)
        // The tolerance takes a pointer just off the band.
        #expect(RingLayout.slice(at: CGPoint(x: 100 - 102, y: 100), in: size, lineWidth: 26, tolerance: 4,
                                 among: slices) == "c")
    }
}
