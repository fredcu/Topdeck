// SPDX-License-Identifier: MIT
import Foundation

// What the Mac gives to the devices on its USB-C ports, and which device sits on which port: no system calls, so
// it can be tested. `SMCReader` reads the rails and `Probes` the registry.
//
// What was learned from lingyired/status-trio (Apache-2.0, pull requests #206 and #306; no code copied): the rail
// keys `DnJV` × `DnJI` for channels 1...4, the 0.20 W idle floor, the channel-to-port order by `PortNumber`, the
// registry properties that name a port's device and the charging port, and that `PowerOutDetails.Watts` is the
// only measured fallback. k06a/macpow (MIT) lists the same rails and reads `PowerOutDetails` the same way.

/// One USB-C port's output to the device on it, in watts. `channel` is the SMC rail `Dn` (`DnJV` × `DnJI`), or
/// the battery's `PowerOutDetails` `PortIndex`: both number the Mac's USB-C ports in `PortNumber` order.
struct PortOutput: Equatable, Sendable {
    let channel: Int
    let watts: Double

    /// Under this a port is idle, not powering a device: a Mac's idle rails read 0.05–0.14 W.
    static let floor = 0.2
    /// More than one port gives.
    static let ceiling = 150.0

    /// `volts × amps` from a rail's two keys: nil unless both answer and their product is a port's output.
    init?(channel: Int, volts: Double?, amps: Double?) {
        guard let volts, let amps, volts.isFinite, amps.isFinite else { return nil }
        self.init(channel: channel, watts: volts * amps)
    }

    /// Raw watts: nil unless they are finite and more than an idle rail and no more than one port gives.
    init?(channel: Int, watts: Double) {
        guard watts.isFinite, watts >= Self.floor, watts <= Self.ceiling else { return nil }
        self.channel = channel
        self.watts = watts
    }

    /// The battery's own `PowerOutDetails`, from its registry entry: a list of ports, each with a measured `Watts`
    /// in milliwatts, refreshed about once a minute. Its `PDPowermW` is the power the port negotiated, not what the
    /// device draws, and is never read. A port without a measured `Watts`, an idle one and a value that cannot be
    /// one port's output are left out.
    static func details(from property: Any?) -> [PortOutput] {
        guard let ports = property as? [[String: Any]] else { return [] }
        return ports.enumerated().compactMap { offset, port in
            guard let milliwatts = (port["Watts"] as? NSNumber)?.doubleValue else { return nil }
            let channel = (port["PortIndex"] as? NSNumber)?.intValue ?? offset + 1
            return PortOutput(channel: channel, watts: milliwatts / 1_000)
        }
    }
}

/// A device the Mac powers over USB-C, as the flow diagram draws it.
struct PoweredDevice: Equatable, Sendable, Identifiable {
    /// Its port's channel: `Dn` of the SMC rail, or `PortIndex` from the registry.
    let channel: Int
    /// Its USB product name ("iPhone"), or `USBOutput.genericName` when the port cannot be matched to a device.
    let name: String
    /// What it draws, in tenths of a watt, as shown.
    let watts: Double

    var id: Int { channel }
}

enum USBOutput {
    /// What a powered port is called when its device cannot be matched to it.
    static let genericName = "USB-C"

    /// The devices `outputs` power, one per port, in channel order: each named after the USB device on its port
    /// where the port can be matched to one, else `genericName`, and the port the Mac itself charges from left
    /// out, since its rail is not power given to a device.
    static func devices(_ outputs: [PortOutput], topology: USBPortTopology) -> [PoweredDevice] {
        outputs
            .filter { $0.channel != topology.inputChannel }
            .sorted { $0.channel < $1.channel }
            .map {
                PoweredDevice(
                    channel: $0.channel, name: topology.deviceName(forChannel: $0.channel) ?? genericName,
                    watts: $0.watts)
            }
    }
}

/// Which device sits behind each output channel, and which USB-C port the Mac itself charges from: the read-only
/// registry facts a powered port is named and filtered by.
struct USBPortTopology: Equatable, Sendable {
    /// One of the Mac's USB-C ports: its `PortDescription` ("Port-USB-C@1"), its output channel and the USB product
    /// names of the devices on it, hubs and billboards left out.
    struct Port: Equatable, Sendable {
        let description: String
        /// Its output channel: the port's place in `PortNumber` order, counting from 1.
        let channel: Int
        let devices: [String]
    }

    /// A `Port-USB-C@n` service and what its properties say.
    struct PortNode: Equatable, Sendable {
        let description: String
        let number: Int
    }

    /// A USB device: its USB product name, the port it hangs off and its class and location.
    struct DeviceNode: Equatable, Sendable {
        let port: String
        let name: String
        let deviceClass: Int?
        let locationID: Int
    }

    /// The USB-C ports in `PortNumber` order, which take channels 1...n.
    let ports: [Port]
    /// The channel of the USB-C port the Mac is charging from; nil when it charges from MagSafe or from none.
    let inputChannel: Int?

    static let empty = USBPortTopology(ports: [], inputChannel: nil)

    /// USB class codes that name plumbing rather than the device itself: a hub and a billboard.
    private static let hubClass = 0x09
    private static let billboardClass = 0x11

    /// From the registry's ports, devices and charging port. MagSafe, HDMI and the card slot carry no channel, so
    /// the USB-C ports sorted by `PortNumber` own channels 1...n; a port with more than one device is named for the
    /// first and counted ("iPhone +1").
    static func make(usbCPorts: [PortNode], devices: [DeviceNode], inputPort: PortNode?) -> USBPortTopology {
        let ordered = usbCPorts.sorted { $0.number < $1.number }
        let sortedDevices = devices.sorted { $0.locationID < $1.locationID }
        let ports = ordered.enumerated().map { offset, node -> Port in
            var names: [String] = []
            for device in sortedDevices where device.port == node.description {
                if let deviceClass = device.deviceClass, deviceClass == hubClass || deviceClass == billboardClass {
                    continue
                }
                let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, !names.contains(name) { names.append(name) }
            }
            return Port(description: node.description, channel: offset + 1, devices: names)
        }
        let inputChannel = inputPort.flatMap { input in
            ports.first { $0.description == input.description }?.channel
        }
        return USBPortTopology(ports: ports, inputChannel: inputChannel)
    }

    /// The devices' name for `channel`: "iPhone", or "iPhone +1" when the port carries more; nil when the channel
    /// cannot be matched to a port or its port to a device.
    func deviceName(forChannel channel: Int) -> String? {
        guard let names = ports.first(where: { $0.channel == channel })?.devices, let first = names.first
        else { return nil }
        return names.count > 1 ? "\(first) +\(names.count - 1)" : first
    }
}
