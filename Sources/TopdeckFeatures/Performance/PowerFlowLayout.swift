// SPDX-License-Identifier: MIT
// Adapted from powerflow (dylansantwani/powerflow) at 83af44c: SankeyLayout.swift. MIT, Copyright (c) 2026
// Dylan; changed for Topdeck. See THIRD_PARTY_NOTICES.md.
import CoreGraphics

/// The Power screen's diagram: where the power comes from at the left, where it goes at the right, and a ribbon
/// for each way it takes, as thick as its watts. Only the geometry, so it can be tested.
struct PowerFlowLayout: Equatable, Sendable {
    enum Kind: Equatable, Hashable, Sendable {
        case adapter, battery, mac
        /// A device the Mac powers over USB-C, by its port's channel.
        case device(Int)
    }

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

    /// The sources first, then the sinks, each from the top down.
    private(set) var nodes: [Node] = []
    /// In the order the diagram reads them, so that ribbons never cross.
    private(set) var links: [Link] = []

    /// Lays `flow` out in `height` points, with `gap` between two nodes at one side. The thinnest ribbon is at
    /// least `thinnest`, and the others give it the room. Empty when the adapter's power isn't known.
    init(_ flow: PowerFlow, height: CGFloat, gap: CGFloat, thinnest: CGFloat = 3) {
        guard let adapter = flow.adapter, let mac = flow.mac else { return }
        let shown = Self.ways(flow, adapter: adapter, mac: mac).filter { $0.watts > 0 }
        let total = shown.reduce(0) { $0 + $1.watts }
        guard total > 0 else { return }
        let usable = max(height - gap * CGFloat(shown.count - 1), 1)
        let sizes = Self.sizes(shown.map(\.watts), in: usable, thinnest: thinnest)
        let sources = Self.side(shown.map(\.from), sizes: sizes, height: height, gap: gap, isSource: true)
        let sinks = Self.side(shown.map(\.to), sizes: sizes, height: height, gap: gap, isSource: false)
        for (index, way) in shown.enumerated() {
            links.append(Link(from: way.from, to: way.to, start: sources.spans[index], end: sinks.spans[index]))
        }
        nodes = sources.nodes + sinks.nodes
    }

    /// The ways the power takes, in the order the diagram reads them: the adapter's first, and in assisting the
    /// devices before the Mac, so that the battery's ribbon to the Mac stays below theirs and none cross. Each
    /// source gives exactly what it has, and each sink gets exactly what it is.
    private static func ways(_ flow: PowerFlow, adapter: Double, mac: Double) -> [(from: Kind, to: Kind, watts: Double)]
    {
        let devices = flow.devices.map { (to: Kind.device($0.channel), watts: $0.watts) }
        switch flow.state {
        case .charging:
            return [(.adapter, .mac, mac), (.adapter, .battery, flow.battery)]
                + devices.map { (.adapter, $0.to, $0.watts) }
        case .idle:
            return [(.adapter, .mac, mac)] + devices.map { (.adapter, $0.to, $0.watts) }
        case .assisting:
            // The adapter feeds the devices and the Mac; the battery only helps the Mac.
            return devices.map { (.adapter, $0.to, $0.watts) }
                + [(.adapter, .mac, adapter - flow.portOutput), (.battery, .mac, -flow.battery)]
        case .onBattery:
            return [(.battery, .mac, mac)] + devices.map { (.battery, $0.to, $0.watts) }
        }
    }

    /// One ribbon's thickness for each of `watts`: in proportion, but none under `thinnest`, the others giving it
    /// the room. Where even that cannot fit, they share the room.
    private static func sizes(_ watts: [Double], in usable: CGFloat, thinnest: CGFloat) -> [CGFloat] {
        let total = watts.reduce(0, +)
        guard !watts.isEmpty, total > 0 else { return [] }
        let floor = min(thinnest, usable / CGFloat(watts.count))
        var sizes = [CGFloat?](repeating: nil, count: watts.count)
        var left = usable
        var open = Array(watts.indices)
        while !open.isEmpty {
            let openWatts = open.reduce(0) { $0 + watts[$1] }
            guard openWatts > 0 else { break }
            let thin = open.filter { left * CGFloat(watts[$0] / openWatts) < floor }
            if thin.isEmpty {
                for index in open { sizes[index] = left * CGFloat(watts[index] / openWatts) }
                left = 0
                open = []
                break
            }
            for index in thin {
                sizes[index] = floor
                left -= floor
            }
            open.removeAll { thin.contains($0) }
        }
        let filled = sizes.map { $0 ?? 0 }
        let spare = usable - filled.reduce(0, +)
        // Every ribbon is at `floor` and there is room left: it goes in proportion to their watts.
        guard spare > 0.001 else { return filled }
        return zip(filled, watts).map { $0 + spare * CGFloat($1 / total) }
    }

    /// One side of the diagram: its nodes in the order `kinds` first names them, each as tall as its ribbons, and
    /// where each ribbon meets them. A side whose ribbons meet fewer nodes than one each is centred.
    private static func side(
        _ kinds: [Kind], sizes: [CGFloat], height: CGFloat, gap: CGFloat, isSource: Bool
    ) -> (nodes: [Node], spans: [ClosedRange<CGFloat>]) {
        var order: [Kind] = []
        var widths: [Kind: CGFloat] = [:]
        for (kind, size) in zip(kinds, sizes) {
            if widths[kind] == nil { order.append(kind) }
            widths[kind, default: 0] += size
        }
        let consumed = order.reduce(0) { $0 + (widths[$1] ?? 0) } + gap * CGFloat(max(order.count - 1, 0))
        var top = (height - consumed) / 2
        var nodes: [Node] = []
        var next: [Kind: CGFloat] = [:]
        for kind in order {
            let width = widths[kind] ?? 0
            nodes.append(Node(kind: kind, isSource: isSource, span: top...(top + width)))
            next[kind] = top
            top += width + gap
        }
        let spans = zip(kinds, sizes).map { kind, size -> ClosedRange<CGFloat> in
            let start = next[kind] ?? 0
            next[kind] = start + size
            return start...(start + size)
        }
        return (nodes, spans)
    }

    /// The middles of labels `label` points tall beside `nodes` of one side, from the top down: each at its
    /// node's middle, but inside `height` and clear of the one above. Where there is no room for every label to be
    /// `label` apart, the labels share it evenly.
    static func labelCenters(_ nodes: [Node], label: CGFloat, height: CGFloat) -> [CGFloat] {
        let lowest = max(height - label / 2, label / 2)
        var centers = nodes.map { min(max($0.center, label / 2), lowest) }
        guard centers.count > 1 else { return centers }
        let room = lowest - label / 2
        if CGFloat(centers.count - 1) * label > room {
            return centers.indices.map { label / 2 + room * CGFloat($0) / CGFloat(centers.count - 1) }
        }
        for index in 1..<centers.count {
            centers[index] = max(centers[index], centers[index - 1] + label)
        }
        centers[centers.count - 1] = min(centers[centers.count - 1], lowest)
        for index in stride(from: centers.count - 2, through: 0, by: -1) {
            centers[index] = min(centers[index], centers[index + 1] - label)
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
