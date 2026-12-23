// SPDX-License-Identifier: MIT
import Foundation

/// What the Mac's own power goes to, in tenths of a watt that add up to it. A part the Mac doesn't
/// measure is nil and counted in `other`.
struct PowerBreakdown: Equatable, Sendable {
    let cpu: Double?
    let gpu: Double?
    let memory: Double?
    /// The Neural Engine is only its own part while it uses at least 0.1 W; below that it is in Other.
    let neuralEngine: Double?
    let other: Double

    init?(mac: Double, parts: IOReportPowerParts) {
        guard mac > 0, mac.isFinite else { return nil }
        func valid(_ watts: Double?) -> Double? {
            guard let watts, watts.isFinite, watts >= 0 else { return nil }
            return watts
        }
        let cpu = valid(parts.cpu)
        let gpu = valid(parts.gpu)
        let memory = valid(parts.memory)
        let neuralEngine = valid(parts.neuralEngine).flatMap { $0 >= 0.1 ? $0 : nil }
        let measured = [cpu, gpu, memory, neuralEngine].compactMap { $0 }
        guard !measured.isEmpty else { return nil }
        let rounded = [cpu, gpu, memory, neuralEngine].map { watts in
            watts.map(Self.tenths)
        }
        let sum = rounded.compactMap { $0 }.reduce(0, +)
        let total = Self.tenths(mac)
        guard sum <= total else { return nil }
        self.cpu = rounded[0]
        self.gpu = rounded[1]
        self.memory = rounded[2]
        self.neuralEngine = rounded[3]
        other = Self.tenths(total - sum)
    }

    private static func tenths(_ watts: Double) -> Double { (watts * 10).rounded() / 10 }
}

/// Keeps the last good split. A sample whose parts are more than the Mac's own use is not right;
/// it leaves the last split in place rather than showing a negative Other.
struct BreakdownTracker {
    private var lastGood: PowerBreakdown?

    mutating func update(mac: Double?, parts: IOReportPowerParts?) -> PowerBreakdown? {
        guard let mac, mac.isFinite, mac > 0, let parts else {
            lastGood = nil
            return nil
        }
        if let breakdown = PowerBreakdown(mac: mac, parts: parts) {
            lastGood = breakdown
            return breakdown
        }
        let hasMeasuredPart =
            [parts.cpu, parts.gpu, parts.memory].contains {
                $0.map { $0.isFinite && $0 >= 0 } ?? false
            } || (parts.neuralEngine.map { $0.isFinite && $0 >= 0.1 } ?? false)
        guard hasMeasuredPart else {
            lastGood = nil
            return nil
        }
        // The only remaining failure is a part sum ahead of the Mac figure; ride out that sample.
        return lastGood
    }
}
