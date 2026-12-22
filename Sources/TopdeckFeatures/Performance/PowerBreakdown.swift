// SPDX-License-Identifier: MIT
import Foundation

/// What the Mac's own power goes to, in tenths of a watt that add up to it. A part the Mac doesn't measure is
/// nil and counted in `other`.
struct PowerBreakdown: Equatable, Sendable {
    /// The whole chip with its regulator's loss: CPU, GPU, memory controller and the rest.
    let chip: Double?
    /// The built-in display's backlight alone.
    let display: Double?
    let other: Double

    /// Off until the readings have been checked on a real Mac. To turn it on:
    /// `defaults write net.icuai.topdeck powerBreakdown -bool YES`, then open the Mac page again.
    static let defaultsKey = "powerBreakdown"

    /// Nil when there is nothing to tell apart. The sensors are not read at one moment, so a part that is more
    /// than what is left of `mac` gets what is left.
    init?(mac: Double, chip: Double?, display: Double?) {
        let chip = chip.flatMap { $0 > 0 ? $0 : nil }
        let display = display.flatMap { $0 > 0 ? $0 : nil }
        guard mac > 0, chip != nil || display != nil else { return nil }
        var left = Self.tenths(mac)
        func take(_ watts: Double) -> Double {
            let part = min(Self.tenths(watts), left)
            left = Self.tenths(left - part)
            return part
        }
        self.chip = chip.map(take)
        self.display = display.map(take)
        other = left
    }

    private static func tenths(_ watts: Double) -> Double { (watts * 10).rounded() / 10 }
}

/// Averages the last few seconds of the parts, which jump about, and leaves them out when they can't be right.
struct BreakdownTracker {
    static let window = 5

    private var chips: [Double?] = []
    private var displays: [Double?] = []
    private var macs: [Double?] = []

    mutating func update(mac: Double?, chip: Double?, display: Double?) -> PowerBreakdown? {
        Self.push(mac, to: &macs)
        Self.push(chip, to: &chips)
        Self.push(display, to: &displays)
        guard let mac, let average = Self.mean(macs) else { return nil }
        let (chipMean, displayMean) = (Self.mean(chips), Self.mean(displays))
        // Parts that stay well over the whole are not what their keys are taken for.
        guard (chipMean ?? 0) + (displayMean ?? 0) <= average * 1.25 + 1 else { return nil }
        return PowerBreakdown(mac: mac, chip: chipMean, display: displayMean)
    }

    private static func push(_ value: Double?, to values: inout [Double?]) {
        values.append(value.flatMap { (0...500).contains($0) ? $0 : nil })
        if values.count > window { values.removeFirst() }
    }

    private static func mean(_ values: [Double?]) -> Double? {
        let known = values.compactMap { $0 }
        return known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
    }
}
