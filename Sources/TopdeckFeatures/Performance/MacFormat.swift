// SPDX-License-Identifier: MIT
import Foundation

/// The words and numbers on the Mac page's cards, from the readings. Pure, so each is tested.
enum MacFormat {
    /// "19" for 18.6; a dash when there is no reading.
    static func whole(_ value: Double?) -> String { value.map { "\(Int($0.rounded()))" } ?? "–" }

    /// "36°", from the sensor's degrees.
    static func degrees(_ value: Double?) -> String? { value.map { "\(Int($0.rounded()))°" } }

    /// A byte count as a number and a unit, "156" "GB", with a decimal only under 100.
    static func bytes(_ count: Int64?) -> (value: String, unit: String) {
        guard let count else { return ("–", "") }
        let text = NetworkFeature.bytes(count)
        let parts = text.split(separator: " ")
        return (String(parts.first ?? "–"), parts.count > 1 ? String(parts[1]) : "")
    }

    /// The speed of both directions as one figure in one unit, and each direction in that unit:
    /// ("3.1", "KB/s", "↓ 2.8  ↑ 0.3").
    static func traffic(_ rate: Rate?) -> (value: String, unit: String, detail: String) {
        guard let rate else { return ("–", "KB/s", "") }
        let total = NetworkFeature.speed(rate.down + rate.up)
        let divisor: Double =
            switch total.unit {
            case "GB/s": 1_000_000_000
            case "MB/s": 1_000_000
            default: 1000
            }
        func figure(_ bytes: Double) -> String {
            let value = bytes / divisor
            return String(format: value < 9.95 ? "%.1f" : "%.0f", value)
        }
        return (total.value, total.unit, "↓ \(figure(rate.down))  ↑ \(figure(rate.up))")
    }

    /// "3:42" for 222 minutes.
    static func clock(minutes: Int) -> String { String(format: "%d:%02d", minutes / 60, minutes % 60) }

    /// The battery card's line: the time left on battery ("3:42 left"), the time to full or "Charging" while
    /// charging, and the state when plugged in and not charging. Empty while the system works the time out.
    static func battery(_ report: BatteryReport) -> String {
        if report.isCharging { return report.minutesToFull.map { "\(clock(minutes: $0)) to full" } ?? "Charging" }
        if report.isPluggedIn { return report.percent >= 100 ? "Charged" : "Not charging" }
        return report.minutesToEmpty.map { "\(clock(minutes: $0)) left" } ?? ""
    }

    /// The battery card's power, "+26 W" while it charges and "−12 W" while it drains, with a decimal under ten
    /// watts; nil when it rests or isn't known.
    static func watts(_ flow: PowerFlow?) -> String? {
        guard let flow, flow.battery != 0 else { return nil }
        return "\(flow.battery > 0 ? "+" : "−")\(watts(flow.battery)) W"
    }

    /// The same in words, for VoiceOver and the tooltip.
    static func spokenWatts(_ flow: PowerFlow?) -> String? {
        guard let flow, flow.battery != 0 else { return nil }
        let watts = "\(watts(flow.battery)) watts"
        switch flow.state {
        case .charging: return "charging at \(watts)"
        case .assisting where flow.fallsShort: return "the adapter falls short, draining at \(watts)"
        default: return "draining at \(watts)"
        }
    }

    /// "61.4": the Power screen's figures keep their decimal, so that they add up.
    static func tenths(_ watts: Double) -> String { String(format: "%.1f", abs(watts)) }

    /// "+26.2" or "−16.9".
    static func signedTenths(_ watts: Double) -> String { "\(watts < 0 ? "−" : "+")\(tenths(watts))" }

    /// "12.9 V, 2.03 A"; the current is negative while the battery drains.
    static func pack(_ pack: BatteryPack) -> String {
        let sign = pack.amps < 0 ? "−" : ""
        return String(format: "%.1f V, ", pack.volts) + sign + String(format: "%.2f A", abs(pack.amps))
    }

    /// The Mac's parts by name, in the order they are drawn, each lighter than the one before.
    static func parts(_ breakdown: PowerBreakdown) -> [(name: String, watts: Double, strength: Double)] {
        var parts: [(name: String, watts: Double, strength: Double)] = []
        if let cpu = breakdown.cpu { parts.append(("CPU", cpu, 1)) }
        if let gpu = breakdown.gpu { parts.append(("GPU", gpu, 0.8)) }
        if let memory = breakdown.memory { parts.append(("Memory", memory, 0.65)) }
        if let neuralEngine = breakdown.neuralEngine { parts.append(("Neural Engine", neuralEngine, 0.5)) }
        parts.append(("Other", breakdown.other, 0.3))
        return parts
    }

    /// The whole diagram in words: "Adapter 61.4 watts. Mac 35.2 watts. Battery charging at 26.2 watts, 42 percent."
    /// Each device the Mac powers comes after the battery: "iPhone 8.9 watts."
    static func spokenFlow(_ flow: PowerFlow, percent: Int?) -> String {
        var parts: [String] = []
        if flow.isPluggedIn, let adapter = flow.adapter { parts.append("Adapter \(tenths(adapter)) watts") }
        if let mac = flow.mac { parts.append("Mac \(tenths(mac)) watts") }
        let state =
            switch flow.state {
            case .charging: "charging at \(tenths(flow.battery)) watts"
            case .idle: "at rest"
            case .assisting, .onBattery: "draining at \(tenths(flow.battery)) watts"
            }
        parts.append("Battery \(state)" + (percent.map { ", \($0) percent" } ?? ""))
        for device in flow.devices { parts.append("\(device.name) \(tenths(device.watts)) watts") }
        if flow.fallsShort { parts.append("The adapter falls short") }
        return parts.joined(separator: ". ") + "."
    }

    private static func watts(_ value: Double) -> String {
        let size = abs(value)
        return String(format: size < 9.95 ? "%.1f" : "%.0f", size)
    }

    /// "R 81  W 1014 KB/s": the disk's reads and writes in KB/s, below a hundred MB/s.
    static func disk(read: Double?, written: Double?) -> String {
        guard let read, let written else { return "" }
        func kilobytes(_ bytes: Double) -> String { "\(Int((bytes / 1000).rounded()))" }
        return "R \(kilobytes(read))  W \(kilobytes(written)) KB/s"
    }

    /// "19.4 GB", memory counted the way Activity Monitor does.
    static func gigabytes(_ bytes: Double) -> String { String(format: "%.1f GB", bytes / 1_073_741_824) }

    /// "32 GB", the installed memory or the disk's size.
    static func capacity(_ bytes: Int64, memory: Bool) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: memory ? .memory : .file)
    }

    /// "3d 4h", "5h 12m" or "12m".
    static func uptime(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes >= 24 * 60 { return "\(minutes / (24 * 60))d \(minutes / 60 % 24)h" }
        if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(max(minutes, 1))m"
    }

    /// "1.4%".
    static func processCPU(_ percent: Double) -> String { String(format: "%.1f%%", percent) }

    /// "2.5 GB" or "980 MB".
    static func processMemory(_ bytes: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }
}
