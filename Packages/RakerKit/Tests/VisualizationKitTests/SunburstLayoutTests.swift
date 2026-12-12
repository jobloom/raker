import CoreGraphics
import Foundation
import Testing
@testable import VisualizationKit

/// root 100: a 50 (a1 30, a2 20), b 30, c 19.9, d 0.1
private let values: [String: Double] = ["root": 100, "a": 50, "a1": 30, "a2": 20, "b": 30, "c": 19.9, "d": 0.1]
private let tree: [String: [String]] = ["root": ["a", "b", "c", "d"], "a": ["a1", "a2"]]

private func layout(maxDepth: Int = 5) -> [SunburstSegment<String>] {
    SunburstLayout.segments(root: "root", value: { values[$0] ?? 0 }, children: { tree[$0] ?? [] }, maxDepth: maxDepth)
}

@Suite("SunburstLayout")
struct SunburstLayoutTests {
    @Test("Gives each item a share of its parent's arc, one ring further out")
    func rings() throws {
        let segments = layout()
        let byKey = Dictionary(uniqueKeysWithValues: segments.map { ($0.key, $0) })

        let a = try #require(byKey[.item("a")])
        #expect(a.depth == 1 && a.start == 0 && abs(a.end - 0.5) < 1e-9)
        let b = try #require(byKey[.item("b")])
        #expect(abs(b.start - 0.5) < 1e-9 && abs(b.end - 0.8) < 1e-9)
        let a2 = try #require(byKey[.item("a2")])
        #expect(a2.depth == 2 && abs(a2.start - 0.3) < 1e-9 && abs(a2.end - 0.5) < 1e-9)
        // Children share their first-ring ancestor's branch.
        #expect(a2.branch == a.branch)
        #expect(b.branch != a.branch)
    }

    @Test("Merges items too narrow to see into one segment per parent")
    func smallerItems() throws {
        let segments = layout()
        #expect(!segments.contains { $0.key == .item("d") })
        let smaller = try #require(segments.first { $0.key == .smaller(parent: "root") })
        #expect(smaller.depth == 1)
        #expect(abs(smaller.value - 0.1) < 1e-9)
        #expect(abs(smaller.end - 1) < 1e-9)
    }

    @Test("Finds the segment under a point by its ring and its angle, clockwise from 12 o'clock")
    func hitTesting() {
        let segments = layout()
        // 100 × 100 points: a radius of 50, the center's 15, then rings 7 points wide.
        func key(at x: Double, _ y: Double) -> SunburstSegment<String>.Key? {
            SunburstLayout.segment(at: CGPoint(x: x, y: y), in: CGSize(width: 100, height: 100), hole: 0.3, rings: 5,
                                   among: segments)?.key
        }
        func point(turn: Double, distance: Double) -> (Double, Double) {
            (50 + distance * sin(turn * 2 * .pi), 50 - distance * cos(turn * 2 * .pi))
        }
        let firstRing = 18.0
        let secondRing = 25.0
        #expect(key(at: point(turn: 0.01, distance: firstRing).0, point(turn: 0.01, distance: firstRing).1) == .item("a"))
        #expect(key(at: 50, 50 + firstRing) == .item("b"))
        #expect(key(at: 50 - firstRing, 50) == .item("b"))
        let a2 = point(turn: 0.4, distance: secondRing)
        #expect(key(at: a2.0, a2.1) == .item("a2"))
        // b has nothing in the second ring; the center, and outside the circle, are no segment.
        #expect(key(at: 50, 50 + secondRing) == nil)
        #expect(key(at: 50, 50) == nil)
        #expect(key(at: 1, 1) == nil)
        // A wider area keeps the rings in its centered square.
        #expect(SunburstLayout.segment(at: CGPoint(x: 100, y: 50 + firstRing), in: CGSize(width: 200, height: 100), hole: 0.3,
                                       rings: 5, among: segments)?.key == .item("b"))
    }

    @Test("Stops at the outermost ring, and draws nothing for an empty tree")
    func limits() {
        #expect(layout(maxDepth: 1).allSatisfy { $0.depth == 1 })
        #expect(layout(maxDepth: 1).count == 4)
        #expect(SunburstLayout.segments(root: "x", value: { _ in 0 }, children: { _ in [] }).isEmpty)
    }
}
