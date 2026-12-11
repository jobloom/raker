import CoreGraphics

/// One tile of a treemap: an item of a tree, drawn as a rectangle inside its parent's.
public struct TreemapTile<ID: Hashable & Sendable>: Identifiable, Hashable, Sendable {
    /// The sunburst's keys, so a lens can switch layouts and keep what's hovered: an item, or
    /// the items of a parent too small to draw on their own.
    public typealias Key = SunburstSegment<ID>.Key

    public let key: Key
    /// How far down the tree: 1 for the items of the root, which fills the whole area.
    public let depth: Int
    /// Where the tile is, in points from the top left of the area laid out.
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let value: Double
    /// Which first-level tile this one is inside, so a branch can share a color.
    public let branch: Int
    /// Whether the tile's own items are laid out inside it, below a strip for its name.
    public fileprivate(set) var showsItems: Bool

    public var id: Key { key }
    public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    public func contains(_ point: CGPoint) -> Bool {
        Double(point.x) >= x && Double(point.x) < x + width && Double(point.y) >= y && Double(point.y) < y + height
    }
}

/// What a parent's area is shared among.
private enum TreemapEntry<ID> {
    case item(ID)
    /// Its items too small to draw on their own, together.
    case smaller
    /// What it holds beyond its items, such as a folder's own entries: left empty.
    case rest
}

/// Pure treemap geometry, kept apart from drawing so it can be tested.
public enum TreemapLayout {
    /// Lays out a tree as nested rectangles in a `width` × `height` area that stands for `root`.
    ///
    /// Each item gets an area in proportion to its value. An item's own items are laid out inside
    /// its tile, below a strip for its name, while there's room and levels to go. What a parent
    /// holds beyond its items, such as a folder's own entries, keeps its share as empty space.
    ///
    /// - Parameters:
    ///   - children: An item's children, largest first.
    ///   - maxDepth: How many levels to draw.
    ///   - minimumArea: Items whose tile would be smaller than this, in square points, merge into
    ///     one "smaller items" tile per parent, which keeps the number of tiles small for any tree.
    ///   - header: The height of the strip for the name at the top of a tile whose items show.
    ///   - padding: The space between such a tile's sides and bottom and its items.
    public static func tiles<ID: Hashable & Sendable>(
        root: ID,
        value: (ID) -> Double,
        children: (ID) -> [ID],
        width: Double,
        height: Double,
        maxDepth: Int = 3,
        minimumArea: Double = 100,
        header: Double = 16,
        padding: Double = 2
    ) -> [TreemapTile<ID>] {
        var tiles: [TreemapTile<ID>] = []
        var branches = 0

        func layOut(_ parent: ID, in rect: CGRect, depth: Int, branch: Int?) {
            guard depth <= maxDepth, rect.width > 0, rect.height > 0 else { return }
            let total = value(parent)
            guard total > 0 else { return }
            let area = Double(rect.width * rect.height)
            var entries: [(entry: TreemapEntry<ID>, value: Double)] = []
            var smaller = 0.0
            var listed = 0.0
            for child in children(parent) {
                let childValue = value(child)
                guard childValue > 0 else { continue }
                listed += childValue
                if childValue / total * area < minimumArea {
                    smaller += childValue
                } else {
                    entries.append((.item(child), childValue))
                }
            }
            // Items largest first, as squarifying expects, and equal ones in the children's order;
            // then the smaller items and the parent's own share, so the items start at the top left.
            var ordered = entries.enumerated().sorted { a, b in
                a.element.value != b.element.value ? a.element.value > b.element.value : a.offset < b.offset
            }.map(\.element)
            if smaller > 0 { ordered.append((.smaller, smaller)) }
            if total > listed { ordered.append((.rest, total - listed)) }
            let rects = squarify(ordered.map(\.value), in: rect)
            for (index, (entry, entryValue)) in ordered.enumerated() {
                let tileRect = rects[index]
                switch entry {
                case .item(let child):
                    let childBranch = branch ?? { defer { branches += 1 }; return branches }()
                    tiles.append(TreemapTile(key: .item(child), depth: depth, x: Double(tileRect.minX), y: Double(tileRect.minY),
                                             width: Double(tileRect.width), height: Double(tileRect.height),
                                             value: entryValue, branch: childBranch, showsItems: false))
                    let position = tiles.count - 1
                    // Measured before making a rectangle, which would turn a negative size positive.
                    let innerWidth = Double(tileRect.width) - 2 * padding
                    let innerHeight = Double(tileRect.height) - header - padding
                    guard depth < maxDepth, innerWidth > 0, innerHeight > 0, innerWidth * innerHeight >= minimumArea
                    else { continue }
                    let inner = CGRect(x: Double(tileRect.minX) + padding, y: Double(tileRect.minY) + header,
                                       width: innerWidth, height: innerHeight)
                    layOut(child, in: inner, depth: depth + 1, branch: childBranch)
                    tiles[position].showsItems = tiles.count > position + 1
                case .smaller:
                    tiles.append(TreemapTile(key: .smaller(parent: parent), depth: depth, x: Double(tileRect.minX),
                                             y: Double(tileRect.minY), width: Double(tileRect.width),
                                             height: Double(tileRect.height), value: entryValue, branch: branch ?? -1,
                                             showsItems: false))
                case .rest:
                    break
                }
            }
        }

        guard width > 0, height > 0 else { return [] }
        layOut(root, in: CGRect(x: 0, y: 0, width: width, height: height), depth: 1, branch: nil)
        return tiles
    }

    /// Rectangles for `values`, in the order given, that fill `rect` with areas in proportion to
    /// the values. Squarified (Bruls, Huizing and van Wijk, 2000): each row along the shorter side
    /// takes items while that keeps its tiles closer to square, so they're easy to compare and to
    /// point at. Give the values largest first for the squarest tiles.
    public static func squarify(_ values: [Double], in rect: CGRect) -> [CGRect] {
        var result = [CGRect](repeating: .zero, count: values.count)
        let total = values.reduce(0) { $0 + max($1, 0) }
        guard total > 0, rect.width > 0, rect.height > 0 else { return result }
        let scale = Double(rect.width * rect.height) / total
        let areas = values.map { max($0, 0) * scale }
        var x = Double(rect.minX)
        var y = Double(rect.minY)
        var width = Double(rect.width)
        var height = Double(rect.height)
        var start = 0
        while start < areas.count {
            let side = min(width, height)
            var end = start + 1
            var sum = areas[start]
            var largest = areas[start]
            var smallest = areas[start]
            var worst = worstRatio(sum: sum, largest: largest, smallest: smallest, side: side)
            while end < areas.count {
                let next = areas[end]
                let candidate = worstRatio(sum: sum + next, largest: max(largest, next), smallest: min(smallest, next),
                                           side: side)
                guard candidate <= worst else { break }
                sum += next
                largest = max(largest, next)
                smallest = min(smallest, next)
                worst = candidate
                end += 1
            }
            // The last row takes what's left, so rounding never leaves a gap at the edge.
            let isLast = end == areas.count
            if width >= height {
                // A column at the left, as wide as its items need.
                let columnWidth = isLast ? width : sum / height
                var top = y
                for index in start ..< end {
                    let tileHeight = index == end - 1 ? y + height - top : areas[index] / columnWidth
                    result[index] = CGRect(x: x, y: top, width: columnWidth, height: tileHeight)
                    top += tileHeight
                }
                x += columnWidth
                width -= columnWidth
            } else {
                // A row at the top, as tall as its items need.
                let rowHeight = isLast ? height : sum / width
                var left = x
                for index in start ..< end {
                    let tileWidth = index == end - 1 ? x + width - left : areas[index] / rowHeight
                    result[index] = CGRect(x: left, y: y, width: tileWidth, height: rowHeight)
                    left += tileWidth
                }
                y += rowHeight
                height -= rowHeight
            }
            start = end
        }
        return result
    }

    /// The most elongated tile, as long side over short side, if items with these areas share a
    /// row along a side this long.
    private static func worstRatio(sum: Double, largest: Double, smallest: Double, side: Double) -> Double {
        guard sum > 0, smallest > 0, side > 0 else { return .infinity }
        let sideSquared = side * side
        let sumSquared = sum * sum
        return max(sideSquared * largest / sumSquared, sumSquared / (sideSquared * smallest))
    }
}
