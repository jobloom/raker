import CoreGraphics
import Testing
@testable import VisualizationKit

/// root 100: a 60 (a1 40, a2 20), b 30, c 10
private let values: [String: Double] = ["root": 100, "a": 60, "a1": 40, "a2": 20, "b": 30, "c": 10]
private let tree: [String: [String]] = ["root": ["a", "b", "c"], "a": ["a1", "a2"]]

private func layout(
    values: [String: Double] = values, tree: [String: [String]] = tree, width: Double = 100, height: Double = 100,
    maxDepth: Int = 3, minimumArea: Double = 1, header: Double = 10, padding: Double = 2
) -> [TreemapTile<String>] {
    TreemapLayout.tiles(root: "root", value: { values[$0] ?? 0 }, children: { tree[$0] ?? [] }, width: width,
                        height: height, maxDepth: maxDepth, minimumArea: minimumArea, header: header, padding: padding)
}

private func area(_ rect: CGRect) -> Double { Double(rect.width * rect.height) }

/// Long side over short side: 1 for a square.
private func aspect(_ rect: CGRect) -> Double {
    Double(max(rect.width, rect.height) / min(rect.width, rect.height))
}

private func overlap(_ a: CGRect, _ b: CGRect) -> Double {
    let shared = a.intersection(b)
    return shared.isNull ? 0 : area(shared)
}

@Suite("TreemapLayout")
struct TreemapLayoutTests {
    @Test("Squarifying fills the area exactly, in proportion, without overlaps")
    func fills() {
        let values: [Double] = [6, 6, 4, 3, 2, 2, 1]
        let bounds = CGRect(x: 0, y: 0, width: 6, height: 4)
        let rects = TreemapLayout.squarify(values, in: bounds)
        #expect(rects.count == values.count)
        for (value, rect) in zip(values, rects) {
            // The values add up to the area, so each tile's area is its value.
            #expect(abs(area(rect) - value) < 1e-9)
            #expect(bounds.insetBy(dx: -1e-9, dy: -1e-9).contains(rect))
        }
        for i in rects.indices {
            for j in rects.indices where j > i {
                #expect(overlap(rects[i], rects[j]) < 1e-9)
            }
        }
        #expect(abs(rects.map(area).reduce(0, +) - area(bounds)) < 1e-9)
    }

    @Test("Squarifying keeps tiles close to square, largest first from the top left")
    func squarish() {
        // The example of Bruls, Huizing and van Wijk: the first two share the column along the
        // short side, each 3 × 2, and no tile is more than three times as long as it's wide.
        let rects = TreemapLayout.squarify([6, 6, 4, 3, 2, 2, 1], in: CGRect(x: 0, y: 0, width: 6, height: 4))
        #expect(rects[0] == CGRect(x: 0, y: 0, width: 3, height: 2))
        #expect(rects[1] == CGRect(x: 0, y: 2, width: 3, height: 2))
        #expect(rects.allSatisfy { aspect($0) < 3 })

        // Equal values make squares, in a square and in a long strip alike.
        let square = TreemapLayout.squarify([1, 1, 1, 1], in: CGRect(x: 0, y: 0, width: 2, height: 2))
        #expect(square == [
            CGRect(x: 0, y: 0, width: 1, height: 1), CGRect(x: 0, y: 1, width: 1, height: 1),
            CGRect(x: 1, y: 0, width: 1, height: 1), CGRect(x: 1, y: 1, width: 1, height: 1),
        ])
        let strip = TreemapLayout.squarify(Array(repeating: 1, count: 10), in: CGRect(x: 5, y: 7, width: 10, height: 1))
        #expect(strip.enumerated().allSatisfy { index, rect in
            abs(Double(rect.minX) - Double(5 + index)) < 1e-9 && rect.minY == 7 && abs(aspect(rect) - 1) < 1e-9
        })
        // Nothing to share, or no room: nothing drawn.
        #expect(TreemapLayout.squarify([0, 0], in: CGRect(x: 0, y: 0, width: 1, height: 1)) == [.zero, .zero])
        #expect(TreemapLayout.squarify([1], in: .zero) == [.zero])
    }

    @Test("Lays out each item's items inside it, below the strip for its name")
    func nests() throws {
        let tiles = layout()
        let byKey = Dictionary(uniqueKeysWithValues: tiles.map { ($0.key, $0) })
        let a = try #require(byKey[.item("a")])
        let b = try #require(byKey[.item("b")])
        let c = try #require(byKey[.item("c")])
        // The first level fills the whole area, in proportion.
        #expect([a, b, c].allSatisfy { $0.depth == 1 })
        #expect(abs(area(a.rect) - 6000) < 1e-6 && abs(area(b.rect) - 3000) < 1e-6 && abs(area(c.rect) - 1000) < 1e-6)
        #expect(a.x == 0 && a.y == 0)

        // a's items share what's left of it below its name, a1 twice a2.
        #expect(a.showsItems && !b.showsItems && !c.showsItems)
        let inner = CGRect(x: a.x + 2, y: a.y + 10, width: a.width - 4, height: a.height - 12)
        let a1 = try #require(byKey[.item("a1")])
        let a2 = try #require(byKey[.item("a2")])
        for child in [a1, a2] {
            #expect(child.depth == 2)
            #expect(inner.insetBy(dx: -1e-9, dy: -1e-9).contains(child.rect))
            // Items share their first-level ancestor's branch.
            #expect(child.branch == a.branch)
        }
        #expect(abs(area(a1.rect) - area(inner) * 2 / 3) < 1e-6)
        #expect(abs(area(a2.rect) - area(inner) / 3) < 1e-6)
        #expect(b.branch != a.branch && c.branch != b.branch)

        // A parent comes before its items, so items draw on top of it.
        let order = tiles.map(\.key)
        let aPosition = try #require(order.firstIndex(of: .item("a")))
        let a1Position = try #require(order.firstIndex(of: .item("a1")))
        #expect(aPosition < a1Position)
        // The innermost tile under a point is the last one that holds it.
        let point = CGPoint(x: a1.x + a1.width / 2, y: a1.y + a1.height / 2)
        #expect(tiles.last { $0.contains(point) }?.key == .item("a1"))
    }

    @Test("Merges items too small to see into one tile per parent, and leaves a parent's own share empty")
    func smallerItems() throws {
        let values: [String: Double] = ["root": 100, "big": 49.9, "tiny": 0.1, "f": 0]
        let tree: [String: [String]] = ["root": ["big", "tiny", "f"]]
        // 10 × 10: "tiny" would take 0.1 square points, under the minimum of 1.
        let tiles = layout(values: values, tree: tree, width: 10, height: 10)
        #expect(!tiles.contains { $0.key == .item("tiny") } && !tiles.contains { $0.key == .item("f") })
        let smaller = try #require(tiles.first { $0.key == .smaller(parent: "root") })
        #expect(abs(smaller.value - 0.1) < 1e-9 && smaller.depth == 1 && !smaller.showsItems)
        // The root's own 50 isn't any item's: half the area stays empty, after the items.
        let big = try #require(tiles.first { $0.key == .item("big") })
        #expect(abs(area(big.rect) - 49.9) < 1e-6 && big.x == 0 && big.y == 0)
        #expect(abs(tiles.map { area($0.rect) }.reduce(0, +) - 50) < 1e-6)
    }

    @Test("Stops at the deepest level, at tiles with no room inside, and draws nothing for an empty tree")
    func limits() {
        let shallow = layout(maxDepth: 1)
        #expect(shallow.map(\.depth) == [1, 1, 1])
        #expect(shallow.allSatisfy { !$0.showsItems })
        // A strip as tall as the whole area leaves no room for anything inside.
        #expect(layout(header: 100).allSatisfy { $0.depth == 1 && !$0.showsItems })
        // Items under the minimum area all merge, however deep they could go.
        #expect(layout(minimumArea: 10_000).map(\.key) == [.smaller(parent: "root")])
        #expect(layout(width: 0).isEmpty && layout(height: -5).isEmpty)
        #expect(TreemapLayout.tiles(root: "x", value: { _ in 0 }, children: { _ in [] }, width: 100, height: 100).isEmpty)
    }

    @Test("Every tile of a large tree is big enough to point at, and sits inside its folder's")
    func manyItems() {
        // 40 folders of 200 files each, of every size from 1 to 200.
        var values: [String: Double] = [:]
        var tree: [String: [String]] = [:]
        var rootTotal = 0.0
        for folder in 0 ..< 40 {
            let name = "f\(folder)"
            var total = 0.0
            tree[name] = (1 ... 200).map { size in
                let file = "\(name)/\(size)"
                values[file] = Double(size)
                total += Double(size)
                return file
            }
            values[name] = total
            rootTotal += total
        }
        tree["root"] = (0 ..< 40).map { "f\($0)" }
        values["root"] = rootTotal
        let tiles = layout(values: values, tree: tree, width: 1200, height: 800, minimumArea: 100, header: 16)
        // Only the "smaller items" tiles, one per folder at most, can be smaller than the minimum.
        #expect(tiles.allSatisfy { tile in
            if case .item = tile.key { area(tile.rect) >= 100 - 1e-6 } else { true }
        })
        #expect(tiles.count <= 1200 * 800 / 100 + 41)
        let first = tiles.filter { $0.depth == 1 }
        #expect(first.count == 40)
        #expect(abs(first.map { area($0.rect) }.reduce(0, +) - 1200 * 800) < 1e-3)
        // Every second-level tile sits inside its folder's tile.
        let folders = Dictionary(uniqueKeysWithValues: first.compactMap { tile -> (String, TreemapTile<String>)? in
            guard case .item(let name) = tile.key else { return nil }
            return (name, tile)
        })
        for tile in tiles where tile.depth == 2 {
            let folder: String
            switch tile.key {
            case .item(let file): folder = String(file.split(separator: "/")[0])
            case .smaller(let parent): folder = parent
            }
            #expect(folders[folder]?.rect.insetBy(dx: -1e-6, dy: -1e-6).contains(tile.rect) == true)
        }
    }
}
