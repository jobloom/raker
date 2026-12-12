import DesignSystem
import SwiftUI

/// A treemap: each item a rectangle sized by its value, its own items inside it below a strip
/// with its name. When the layout changes, such as when zooming into a folder, tiles slide and
/// grow to their new places.
public struct TreemapView<ID: Hashable & Sendable, Zoom: Hashable>: View {
    private let layout: (CGSize) -> [TreemapTile<ID>]
    private let zoom: Zoom
    private let highlighted: Set<TreemapTile<ID>.Key>
    private let color: (TreemapTile<ID>) -> Color
    private let title: (TreemapTile<ID>) -> String
    private let label: (TreemapTile<ID>) -> String
    private let drag: (TreemapTile<ID>) -> LensDrag?
    private let onHover: (TreemapTile<ID>.Key?) -> Void
    private let onSelect: (TreemapTile<ID>) -> Void

    /// - Parameters:
    ///   - layout: The tiles for an area of a size; the caller keeps them, since the view asks
    ///     again whenever it draws.
    ///   - zoom: What the tiles show, such as the folder: tiles move with an animation when it
    ///     changes, and follow the window at once when only the size does.
    ///   - highlighted: Tiles to emphasize, such as the hovered one, the ones around it and the
    ///     ones inside it; the others fade while it isn't empty.
    ///   - title: The name drawn on a tile that has room for it.
    ///   - label: Spoken by VoiceOver, for example "Movies, 128 GB, 31 percent".
    ///   - drag: What dragging a tile carries; nil for a tile that can't be dragged.
    ///   - onHover: The innermost tile under the pointer, or nil once it leaves the treemap.
    public init(
        layout: @escaping (CGSize) -> [TreemapTile<ID>],
        zoom: Zoom,
        highlighted: Set<TreemapTile<ID>.Key> = [],
        color: @escaping (TreemapTile<ID>) -> Color,
        title: @escaping (TreemapTile<ID>) -> String,
        label: @escaping (TreemapTile<ID>) -> String,
        drag: @escaping (TreemapTile<ID>) -> LensDrag? = { _ in nil },
        onHover: @escaping (TreemapTile<ID>.Key?) -> Void = { _ in },
        onSelect: @escaping (TreemapTile<ID>) -> Void
    ) {
        self.layout = layout
        self.zoom = zoom
        self.highlighted = highlighted
        self.color = color
        self.title = title
        self.label = label
        self.drag = drag
        self.onHover = onHover
        self.onSelect = onSelect
    }

    public var body: some View {
        GeometryReader { proxy in
            let tiles = layout(proxy.size)
            ZStack(alignment: .topLeading) {
                // Parents come before their items, so items draw on top and take the clicks.
                ForEach(tiles) { tile in
                    tileView(tile)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            // One tracker for the whole map: tiles nest, so the innermost one under the pointer
            // is the hovered one, which per-tile tracking can't tell.
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    onHover(tiles.last { $0.contains(point) }?.key)
                case .ended:
                    onHover(nil)
                }
            }
            .animation(Motion.smooth, value: zoom)
            .animation(Motion.snappy, value: highlighted)
        }
        .accessibilityElement(children: .contain)
    }

    private func tileView(_ tile: TreemapTile<ID>) -> some View {
        let lit = highlighted.isEmpty || highlighted.contains(tile.key)
        let shape = RoundedRectangle(cornerRadius: tile.width > 8 && tile.height > 8 ? 3 : 0, style: .continuous)
        return shape
            .fill(color(tile).opacity(lit ? 1 : 0.4))
            // Gaps between tiles in the color of the canvas the lens sits on.
            .overlay(shape.stroke(Palette.canvas, lineWidth: 1))
            .overlay(alignment: .topLeading) { name(of: tile) }
            .frame(width: max(tile.width, 0), height: max(tile.height, 0))
            // Clicks and drags hit the tile itself: set before it's placed, which makes the view
            // as large as the whole map.
            .contentShape(Rectangle())
            .onTapGesture { onSelect(tile) }
            .lensDraggable(drag(tile))
            .accessibilityElement()
            .accessibilityLabel(label(tile))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onSelect(tile) }
            .position(x: tile.x + tile.width / 2, y: tile.y + tile.height / 2)
    }

    /// The tile's name, in the strip at its top when its items show inside it, otherwise in its
    /// corner, when it has room.
    @ViewBuilder
    private func name(of tile: TreemapTile<ID>) -> some View {
        if tile.width >= 44, tile.height >= 18 {
            Text(title(tile))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.55), radius: 1, y: 0.5)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.xs)
                .padding(.top, Spacing.xxs)
                .frame(maxWidth: tile.width, alignment: .leading)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
