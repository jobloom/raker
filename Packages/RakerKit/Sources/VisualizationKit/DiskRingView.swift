import DesignSystem
import SwiftUI

/// One colored segment of a `DiskRingView`.
public struct RingSegment: Identifiable, Hashable {
    public let id: String
    public let value: Double
    public let color: Color
    /// Spoken by VoiceOver, for example "Installers, 14.6 GB".
    public let label: String
    /// Drawn striped: a part whose size isn't known, such as folders that couldn't be read.
    public let isHatched: Bool

    public init(id: String, value: Double, color: Color, label: String, isHatched: Bool = false) {
        self.id = id
        self.value = value
        self.color = color
        self.label = label
        self.isHatched = isHatched
    }
}

/// A ring of colored segments with content in its center. Segments animate with springs
/// when their values change, so the ring grows as scan results stream in. Given `onHover` or
/// `onSelect`, a segment answers the pointer: the one under it stands out, and a click chooses
/// it, as VoiceOver's action does.
public struct DiskRingView<Center: View>: View {
    private let segments: [RingSegment]
    private let lineWidth: CGFloat
    private let highlighted: String?
    private let onHover: ((String?) -> Void)?
    private let onSelect: ((String) -> Void)?
    private let center: Center

    /// - Parameters:
    ///   - highlighted: The segment to bring forward, such as the one under the pointer; the
    ///     others dim.
    ///   - onHover: The segment under the pointer, or nil once it's over none.
    ///   - onSelect: The segment clicked.
    public init(segments: [RingSegment], lineWidth: CGFloat = 26, highlighted: String? = nil,
                onHover: ((String?) -> Void)? = nil, onSelect: ((String) -> Void)? = nil,
                @ViewBuilder center: () -> Center) {
        self.segments = segments
        self.lineWidth = lineWidth
        self.highlighted = highlighted
        self.onHover = onHover
        self.onSelect = onSelect
        self.center = center()
    }

    public var body: some View {
        let slices = RingLayout.slices(for: segments.map { RingValue(id: $0.id, value: $0.value) })
        if onHover == nil, onSelect == nil {
            ring(slices)
        } else {
            GeometryReader { proxy in
                ring(slices)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            onHover?(RingLayout.slice(at: point, in: proxy.size, lineWidth: lineWidth, among: slices))
                        case .ended:
                            onHover?(nil)
                        }
                    }
                    .onTapGesture { point in
                        if let id = RingLayout.slice(at: point, in: proxy.size, lineWidth: lineWidth, among: slices) {
                            onSelect?(id)
                        }
                    }
            }
        }
    }

    private func ring(_ slices: [RingSlice]) -> some View {
        let byID = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        return ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: lineWidth)
            ForEach(slices) { slice in
                let segment = byID[slice.id]
                let width = lineWidth + (slice.id == highlighted ? 6 : 0)
                arc(slice, color: segment?.color ?? .gray, width: width, hatched: segment?.isHatched == true)
                    .opacity(highlighted == nil || highlighted == slice.id ? 1 : 0.45)
                    .accessibilityElement()
                    .accessibilityLabel(segment?.label ?? "")
                    .modifier(SelectableSegment(id: slice.id, onSelect: onSelect))
            }
            center
        }
        .padding(lineWidth / 2)
        .animation(Motion.smooth, value: slices)
        .animation(Motion.snappy, value: highlighted)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func arc(_ slice: RingSlice, color: Color, width: CGFloat, hatched: Bool) -> some View {
        let shape = RingArc(start: slice.start, end: slice.end)
        let style = StrokeStyle(lineWidth: width, lineCap: .butt)
        if hatched {
            shape.stroke(color.opacity(0.22), style: style)
                .overlay {
                    Hatching()
                        .stroke(color, lineWidth: 1.5)
                        .mask(shape.stroke(style: style))
                }
        } else {
            shape.stroke(color.gradient, style: style)
        }
    }
}

/// A segment VoiceOver can choose, when the ring takes clicks.
private struct SelectableSegment: ViewModifier {
    let id: String
    let onSelect: ((String) -> Void)?

    func body(content: Content) -> some View {
        if let onSelect {
            content
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onSelect(id) }
        } else {
            content
        }
    }
}

/// Diagonal stripes across a frame, for parts whose size is unknown.
public struct Hatching: Shape {
    public var spacing: CGFloat

    public init(spacing: CGFloat = 5) {
        self.spacing = spacing
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

/// An animatable arc between two fractions of a turn, starting at 12 o'clock.
struct RingArc: Shape {
    var start: Double
    var end: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(start, end) }
        set {
            start = newValue.first
            end = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(
            center: CGPoint(x: rect.midX, y: rect.midY),
            radius: min(rect.width, rect.height) / 2,
            startAngle: .degrees(start * 360 - 90),
            endAngle: .degrees(end * 360 - 90),
            clockwise: false
        )
        return path
    }
}

/// An indeterminate ring shown while a scan has no totals yet.
public struct ScanningRingView<Center: View>: View {
    private let lineWidth: CGFloat
    private let center: Center
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(lineWidth: CGFloat = 26, @ViewBuilder center: () -> Center) {
        self.lineWidth = lineWidth
        self.center = center()
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            ZStack {
                Circle().stroke(.quaternary, lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(
                        AngularGradient(colors: [Palette.accent.opacity(0), Palette.accent], center: .center,
                                        startAngle: .degrees(0), endAngle: .degrees(108)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(reduceMotion ? 0 : turn * 360 - 90))
                center
            }
            .padding(lineWidth / 2)
        }
        .accessibilityLabel("Scanning")
    }
}
