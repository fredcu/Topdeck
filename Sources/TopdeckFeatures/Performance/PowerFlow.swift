// SPDX-License-Identifier: MIT
import Foundation

// Where the power goes, with no system calls, so it can be tested. The SMC and the battery's registry entry
// give the numbers it works on.

/// One look at the power, in watts. The battery's is positive while it charges and negative while it drains.
struct PowerReading: Equatable, Sendable {
    var isPluggedIn: Bool
    /// What comes in from the adapter, nil when the SMC doesn't say.
    var adapter: Double?
    /// The battery's power from the SMC, about a second old.
    var battery: Double?
    /// The same from the battery's registry entry, up to a minute old: it only stands in for `battery`.
    var gauge: Double?
    /// The devices the Mac powers over USB-C, named and with the port it charges from left out; empty when
    /// nothing is being powered or the Mac doesn't say.
    var devices: [PoweredDevice] = []
}

/// The battery pack's voltage and its current, which is positive while it charges.
struct BatteryPack: Equatable, Sendable {
    let volts: Double
    let amps: Double

    var watts: Double { volts * amps }

    /// Nil unless both can be a Mac battery's.
    init?(millivolts: Double?, milliamps: Double?) {
        guard let millivolts, let milliamps, (1000...30_000).contains(millivolts), abs(milliamps) <= 20_000
        else { return nil }
        volts = millivolts / 1000
        amps = milliamps / 1000
    }
}

/// How the power splits: the adapter's between the Mac, the battery and the devices on the ports, or the battery's
/// own. In tenths of a watt, so the figures shown always add up.
struct PowerFlow: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case charging
        /// Plugged in with the battery at rest: full, or held.
        case idle
        /// Plugged in, but the Mac uses more than the adapter gives, so the battery drains as well.
        case assisting
        case onBattery
    }

    let state: State
    /// Nil when the SMC doesn't say; 0 on battery.
    let adapter: Double?
    /// Positive into the battery, negative out of it.
    let battery: Double
    /// The devices the Mac powers over USB-C, in tenths of a watt: what the adapter gives them, or the battery's
    /// own when it is the only source. Empty when nothing is being powered.
    let devices: [PoweredDevice]
    /// Whether the battery has been assisting long enough to be worth a warning.
    var fallsShort = false

    /// What the Mac gives the devices over USB-C.
    var portOutput: Double { devices.reduce(0) { $0 + $1.watts } }

    /// What the Mac itself uses: the adapter's total in, less what goes into the battery and to the devices. Worked
    /// out rather than read: the SMC's own total runs a second behind the adapter's, so the figures would not add
    /// up.
    var mac: Double? { adapter.map { Self.tenths($0 - battery - portOutput) } }

    var isPluggedIn: Bool { state != .onBattery }

    /// Plugged in, a battery moving less than this is at rest.
    static let atRest = 0.5
    private static let plausibleAdapter = 0.0...500

    /// Nil when the battery's power isn't known, or when the figures can't belong to one moment, as in the
    /// second after the cable, the load or an accessory changes. `devices` under the idle floor or that cannot be
    /// a port's output are left out, and the rest rounded to tenths, so that the figures add up.
    init?(isPluggedIn: Bool, adapter: Double?, battery: Double?, devices: [PoweredDevice] = []) {
        guard let battery, battery.isFinite else { return nil }
        let powered = devices.compactMap { device -> PoweredDevice? in
            guard device.watts.isFinite, device.watts >= PortOutput.floor, device.watts <= PortOutput.ceiling
            else { return nil }
            return PoweredDevice(channel: device.channel, name: device.name, watts: Self.tenths(device.watts))
        }
        let output = powered.reduce(0) { $0 + $1.watts }
        guard isPluggedIn else {
            // The SMC can hold the adapter's last figure for a moment after the cable goes. The battery gives the
            // Mac its own use and the devices theirs, so it has to give at least what they take.
            let drain = Self.tenths(battery)
            guard drain < 0, -drain >= output else { return nil }
            state = .onBattery
            self.adapter = 0
            self.battery = drain
            self.devices = powered
            return
        }
        let flow = abs(battery) < Self.atRest ? 0 : Self.tenths(battery)
        let input = adapter.flatMap { Self.plausibleAdapter.contains($0) ? Self.tenths($0) : nil }
        // What comes in covers the devices and, while charging, the battery too; what is left is the Mac's own.
        // More going out than comes in cannot be of one moment.
        if let input, input < max(flow, 0) + output { return nil }
        state = flow > 0 ? .charging : flow < 0 ? .assisting : .idle
        self.adapter = input
        self.battery = flow
        self.devices = powered
    }

    private static func tenths(_ watts: Double) -> Double { (watts * 10).rounded() / 10 }
}

/// Follows the power from one reading to the next: it rides out a reading that makes no sense, and tells a
/// moment's help from the battery from an adapter that is too small.
struct PowerTracker {
    /// Readings in a row that can fail before the last good flow is given up.
    static let patience = 3
    /// Seconds the battery has to assist before the adapter counts as falling short.
    static let shortAfter: TimeInterval = 10

    private(set) var flow: PowerFlow?
    private var misses = 0
    private var assistingSince: Date?

    mutating func update(_ reading: PowerReading, at now: Date) -> PowerFlow? {
        var next = PowerFlow(
            isPluggedIn: reading.isPluggedIn, adapter: reading.adapter, battery: reading.battery,
            devices: reading.devices)
        if next == nil {
            misses += 1
            if misses < Self.patience, let flow, flow.isPluggedIn == reading.isPluggedIn {
                next = flow
            } else {
                // The battery alone: next to a figure that may be a minute old the adapter's would mislead, and
                // the devices' stay where they were, inside the Mac's own use.
                next = PowerFlow(
                    isPluggedIn: reading.isPluggedIn, adapter: nil, battery: reading.battery ?? reading.gauge)
            }
        } else {
            misses = 0
        }
        if next?.state == .assisting {
            let since = assistingSince ?? now
            assistingSince = since
            next?.fallsShort = now.timeIntervalSince(since) >= Self.shortAfter
        } else {
            assistingSince = nil
        }
        flow = next
        return next
    }
}
