// SPDX-License-Identifier: MIT
import SwiftUI
import TopdeckSurface

/// The Mac page's Power screen, which its Battery card opens: how the adapter's power is split between the Mac
/// and the battery, or what the battery gives, as a diagram; and under it what the Mac's share goes to, where that
/// is known, and the battery's power over the last minute.
public struct PowerScreen: View {
    let performance: PerformanceFeature

    public init(performance: PerformanceFeature) { self.performance = performance }

    /// Under this body height the figures are smaller and lose their line of detail.
    static let compactBelow: CGFloat = 300

    public var body: some View {
        let snapshot = performance.snapshot
        if let flow = snapshot.power, flow.mac != nil {
            GeometryReader { space in
                let compact = space.size.height < Self.compactBelow
                VStack(spacing: Deck.Metric.gap) {
                    FlowDiagram(flow: flow, battery: snapshot.battery, compact: compact)
                        .padding(Deck.Metric.cardPadding)
                        .modifier(PowerCard())
                        .frame(height: max((space.size.height - Deck.Metric.gap) * 0.58, 0))
                    HStack(spacing: Deck.Metric.gap) {
                        if let breakdown = snapshot.breakdown, let mac = flow.mac {
                            parts(breakdown, mac: mac, compact: compact)
                        }
                        curve(snapshot)
                    }
                }
            }
            .monospacedDigit()
        } else {
            DeckEmptyLine("Unavailable")
        }
    }

    private func parts(_ breakdown: PowerBreakdown, mac: Double, compact: Bool) -> some View {
        let parts = MacFormat.parts(breakdown)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Mac").font(.system(size: 12, weight: .semibold)).foregroundStyle(Deck.secondary)
                Spacer(minLength: 0)
                Text("\(MacFormat.tenths(mac)) W").font(.system(size: 12)).foregroundStyle(Deck.tertiary)
            }
            Spacer(minLength: 4)
            MetricBar(
                parts: parts.map { (fraction: $0.watts / max(mac, 0.1), strength: $0.strength) },
                tint: Deck.Tint.yellow)
            HStack(spacing: 6) {
                ForEach(parts, id: \.name) { part in
                    VStack(alignment: .leading, spacing: compact ? 1 : 3) {
                        HStack(spacing: 5) {
                            Circle().fill(Deck.Tint.yellow.opacity(part.strength)).frame(width: 7, height: 7)
                            Text(part.name).font(.system(size: 11.5)).foregroundStyle(Deck.tertiary)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(MacFormat.tenths(part.watts))
                                .font(.system(size: compact ? 15 : 17, weight: .semibold, design: .rounded))
                            Text("W").font(.system(size: 12, weight: .semibold)).foregroundStyle(Deck.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .minimumScaleFactor(0.7)
            .padding(.top, compact ? 6 : 10)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .modifier(PowerCard())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mac")
        .accessibilityValue(parts.map { "\($0.name) \(MacFormat.tenths($0.watts)) watts" }.joined(separator: ", "))
    }

    private func curve(_ snapshot: PerformanceFeature.Snapshot) -> some View {
        let detail = snapshot.pack.map(MacFormat.pack) ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Battery").font(.system(size: 12, weight: .semibold)).foregroundStyle(Deck.secondary)
                Spacer(minLength: 0)
                Text(detail).font(.system(size: 12)).foregroundStyle(Deck.tertiary)
            }
            .lineLimit(1)
            PowerCurve(values: performance.history.power.values, color: Deck.Accent.mac)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .modifier(PowerCard())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue(detail)
    }
}

/// A card of the screen, as the page's tiles are.
private struct PowerCard: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Deck.Radius.tile + 2, style: .continuous)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.fill(Deck.card))
            .overlay(shape.strokeBorder(Deck.hairline, lineWidth: 1))
    }
}

// MARK: The diagram

private struct FlowDiagram: View {
    let flow: PowerFlow
    let battery: BatteryReport?
    let compact: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A node's bar, the space between it and its ribbon, and between it and its label.
    private static let bar: CGFloat = 5
    private static let ribbonGap: CGFloat = 3
    private static let labelGap: CGFloat = 12

    var body: some View {
        GeometryReader { space in
            let layout = PowerFlowLayout(flow, height: space.size.height, gap: 24)
            let labels: CGFloat = compact ? 92 : 124
            // Where the bars stand: the left one's leading edge and the right one's.
            let left = labels + Self.labelGap
            let right = space.size.width - labels - Self.labelGap - Self.bar
            let ribbon = max(right - left - Self.bar - 2 * Self.ribbonGap, 0)
            ZStack(alignment: .topLeading) {
                ForEach(layout.links) { link in
                    Ribbon(start: link.start, end: link.end)
                        .fill(
                            LinearGradient(
                                colors: [Self.color(link.from), Self.color(link.to)], startPoint: .leading,
                                endPoint: .trailing)
                        )
                        .opacity(0.42)
                        .frame(width: ribbon)
                        .offset(x: left + Self.bar + Self.ribbonGap)
                }
                ForEach(layout.nodes) { node in
                    Capsule().fill(Self.color(node.kind))
                        .frame(width: Self.bar, height: node.span.upperBound - node.span.lowerBound)
                        .offset(x: node.isSource ? left : right, y: node.span.lowerBound)
                }
                side(layout.nodes.filter(\.isSource), width: labels, x: 0, height: space.size.height)
                side(
                    layout.nodes.filter { !$0.isSource }, width: labels, x: space.size.width - labels,
                    height: space.size.height)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: flow)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(MacFormat.spokenFlow(flow, percent: battery?.percent))
    }

    private static func color(_ kind: PowerFlowLayout.Kind) -> Color {
        switch kind {
        case .adapter: Deck.Accent.now
        case .battery: Deck.Accent.mac
        case .mac: Deck.secondary
        case .device: Deck.tertiary
        }
    }

    /// The labels of the nodes at one side, each level with its node. With more nodes than the height has room
    /// for, the labels share it.
    private func side(_ nodes: [PowerFlowLayout.Node], width: CGFloat, x: CGFloat, height: CGFloat) -> some View {
        let base: CGFloat = compact ? 42 : 62
        let label = nodes.isEmpty ? base : min(base, height / CGFloat(nodes.count))
        let centers = PowerFlowLayout.labelCenters(nodes, label: label, height: height)
        return ForEach(Array(zip(nodes, centers)), id: \.0.id) { node, center in
            figure(node, label: label, full: base)
                .frame(width: width, height: label, alignment: node.isSource ? .trailing : .leading)
                .offset(x: x, y: center - label / 2)
        }
    }

    /// A node's figure. Where the height leaves less than a full label (`full` points), its details are left out and
    /// its figures shrink to fit.
    private func figure(_ node: PowerFlowLayout.Node, label: CGFloat, full: CGFloat) -> some View {
        let name: String
        let value: String
        var detail = ""
        var color = Deck.text
        var isDevice = false
        switch node.kind {
        case .adapter:
            name = "Adapter"
            value = MacFormat.tenths(flow.adapter ?? 0)
            if let rated = battery?.adapterWatts, rated > 0 { detail = "of \(rated) W" }
        case .mac:
            name = "Mac"
            value = MacFormat.tenths(flow.mac ?? 0)
        case .battery:
            name = "Battery"
            value = MacFormat.signedTenths(flow.battery)
            if let battery {
                detail = ["\(battery.percent)%", MacFormat.battery(battery)].filter { !$0.isEmpty }
                    .joined(separator: ", ")
            }
            if flow.fallsShort { color = Deck.signal }
        case .device(let channel):
            // One branch per device the Mac powers over USB-C, named as USB reports it; no detail of its own.
            let device = flow.devices.first { $0.channel == channel }
            name = device?.name ?? USBOutput.genericName
            value = MacFormat.tenths(device?.watts ?? 0)
            isDevice = true
        }
        let tight = label < full - 0.5
        let size: CGFloat = isDevice ? (compact ? 16 : 22) : (compact ? 20 : 26)
        let unit: CGFloat = isDevice ? 12 : 14
        let showsDetail = !compact && !detail.isEmpty && !tight
        let needed: CGFloat = compact ? 36 : (showsDetail ? full : 46)
        let scale = min(1, label / needed)
        return VStack(alignment: node.isSource ? .trailing : .leading, spacing: 0) {
            Text(name).font(.system(size: 12 * scale, weight: .semibold)).foregroundStyle(Deck.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: size * scale, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                Text("W").font(.system(size: unit * scale, weight: .semibold)).foregroundStyle(Deck.secondary)
            }
            if showsDetail {
                Text(detail).font(.system(size: 11.5 * scale)).foregroundStyle(Deck.tertiary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

/// A ribbon of the diagram, which moves with its ends as the figures change.
private struct Ribbon: Shape {
    var start: ClosedRange<CGFloat>
    var end: ClosedRange<CGFloat>

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(start.lowerBound, start.upperBound), AnimatablePair(end.lowerBound, end.upperBound))
        }
        set {
            start = newValue.first.first...max(newValue.first.first, newValue.first.second)
            end = newValue.second.first...max(newValue.second.first, newValue.second.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        Path(PowerFlowLayout.ribbon(from: start, to: end, width: rect.width))
    }
}

// MARK: The curve

/// The battery's power as a line over and under a dashed zero, with a faint fill between: above it charges, below
/// it drains.
struct PowerCurve: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { space in
            let curve = Self.curve(values, in: space.size)
            Path { path in
                path.move(to: CGPoint(x: 0, y: curve.zero))
                path.addLine(to: CGPoint(x: space.size.width, y: curve.zero))
            }
            .stroke(Deck.tertiary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            if let first = curve.points.first, let last = curve.points.last {
                Path { path in
                    path.move(to: CGPoint(x: first.x, y: curve.zero))
                    for point in curve.points { path.addLine(to: point) }
                    path.addLine(to: CGPoint(x: last.x, y: curve.zero))
                }
                .fill(color.opacity(0.18))
                Path { path in
                    path.move(to: first)
                    for point in curve.points.dropFirst() { path.addLine(to: point) }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }

    /// The watts the scale spans at least, so a battery near rest draws a level line rather than noise.
    nonisolated private static let leastSpan = 5.0

    /// The points, the newest at the right edge, and the height of zero, which is always in view.
    nonisolated static func curve(_ values: [Double], in size: CGSize) -> (points: [CGPoint], zero: CGFloat) {
        var top = max(values.max() ?? 0, 0)
        var bottom = min(values.min() ?? 0, 0)
        if top - bottom < leastSpan {
            if top >= -bottom { top = bottom + leastSpan } else { bottom = top - leastSpan }
        }
        // A point of room at each edge for the line's own width.
        let room = max(size.height - 2, 0)
        func height(_ value: Double) -> CGFloat { 1 + room * CGFloat((top - value) / (top - bottom)) }
        guard values.count > 1 else { return ([], height(0)) }
        let step = size.width / CGFloat(values.count - 1)
        return (values.enumerated().map { CGPoint(x: CGFloat($0.offset) * step, y: height($0.element)) }, height(0))
    }
}
