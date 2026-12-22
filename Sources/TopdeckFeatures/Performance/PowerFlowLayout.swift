// SPDX-License-Identifier: MIT
// Adapted from powerflow (dylansantwani/powerflow) at 83af44c: SankeyLayout.swift. MIT, Copyright (c) 2026
// Dylan; changed for Topdeck. See THIRD_PARTY_NOTICES.md.
import CoreGraphics

/// The Power screen's diagram: where the power comes from at the left, where it goes at the right, and a ribbon
/// for each way it takes, as thick as its watts. Only the geometry, so it can be tested.
struct PowerFlowLayout: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case adapter, battery, mac }

    /// An end of the diagram, as tall as the ribbons that meet it.
    struct Node: Equatable, Identifiable, Sendable {
        let kind: Kind
        let isSource: Bool
        let span: ClosedRange<CGFloat>

        var id: String { "\(kind)-\(isSource)" }
        var center: CGFloat { (span.lowerBound + span.upperBound) / 2 }
    }

    struct Link: Equatable, Identifiable, Sendable {
        let from: Kind
        let to: Kind
        /// Where the ribbon leaves its source and enters its sink.
        let start: ClosedRange<CGFloat>
        let end: ClosedRange<CGFloat>

        var id: String { "\(from)-\(to)" }
    }

    /// At most two at each side, from the top down.
    private(set) var nodes: [Node] = []
    /// The adapter's first, so that ribbons never cross.
    private(set) var links: [Link] = []

    /// Lays `flow` out in `height` points, with `gap` between two nodes at one side. The thinner of two ribbons
    /// is at least `thinnest`, and the other gives it the room. Empty when the adapter's power isn't known.
    init(_ flow: PowerFlow, height: CGFloat, gap: CGFloat, thinnest: CGFloat = 3) {
        guard let adapter = flow.adapter, let mac = flow.mac else { return }
        let ways: [(from: Kind, to: Kind, watts: Double)] =
            switch flow.state {
            case .charging: [(.adapter, .mac, mac), (.adapter, .battery, flow.battery)]
            case .idle: [(.adapter, .mac, mac)]
            case .assisting: [(.adapter, .mac, adapter), (.battery, .mac, -flow.battery)]
            case .onBattery: [(.battery, .mac, -flow.battery)]
            }
        let shown = ways.filter { $0.watts > 0 }
        let total = shown.reduce(0) { $0 + $1.watts }
        guard total > 0 else { return }
        let usable = max(height - gap * CGFloat(shown.count - 1), 1)
        var sizes = shown.map { usable * CGFloat($0.watts / total) }
        if sizes.count == 2 {
            let thin = sizes[0] < sizes[1] ? 0 : 1
            sizes[thin] = min(max(sizes[thin], thinnest), usable / 2)
            sizes[1 - thin] = usable - sizes[thin]
        }

        // The side with one node is joined and centred; the side with two is spread over the height.
        var joined = (height - usable) / 2
        var spread: CGFloat = 0
        let splits = flow.state == .charging
        for (way, size) in zip(shown, sizes) {
            let together = joined...(joined + size)
            let apart = spread...(spread + size)
            links.append(
                Link(from: way.from, to: way.to, start: splits ? together : apart, end: splits ? apart : together))
            nodes.append(Node(kind: splits ? way.to : way.from, isSource: !splits, span: apart))
            joined += size
            spread += size + gap
        }
        nodes.append(
            Node(
                kind: splits ? .adapter : .mac, isSource: splits,
                span: ((height - usable) / 2)...((height + usable) / 2)))
    }

    /// The middles of labels `label` points tall beside `nodes` of one side, from the top down: each at its
    /// node's middle, but inside `height` and clear of the one above.
    static func labelCenters(_ nodes: [Node], label: CGFloat, height: CGFloat) -> [CGFloat] {
        let lowest = max(height - label / 2, label / 2)
        var centers = nodes.map { min(max($0.center, label / 2), lowest) }
        if centers.count == 2, centers[1] - centers[0] < label {
            centers[1] = min(centers[0] + label, lowest)
            centers[0] = max(centers[1] - label, label / 2)
        }
        return centers
    }

    /// A ribbon's outline over `width`: along the top, down the far side and back, each edge a curve that leaves
    /// and arrives level.
    static func ribbon(from start: ClosedRange<CGFloat>, to end: ClosedRange<CGFloat>, width: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let middle = width / 2
        path.move(to: CGPoint(x: 0, y: start.lowerBound))
        path.addCurve(
            to: CGPoint(x: width, y: end.lowerBound), control1: CGPoint(x: middle, y: start.lowerBound),
            control2: CGPoint(x: middle, y: end.lowerBound))
        path.addLine(to: CGPoint(x: width, y: end.upperBound))
        path.addCurve(
            to: CGPoint(x: 0, y: start.upperBound), control1: CGPoint(x: middle, y: end.upperBound),
            control2: CGPoint(x: middle, y: start.upperBound))
        path.closeSubpath()
        return path
    }
}
