// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import TopdeckFeatures

/// What the Mac gives the devices on its USB-C ports, from readings made up here: nothing opens the SMC or the
/// registry.
struct USBOutputTests {
    private func topology(
        ports: [(String, Int)], devices: [(port: String, name: String, deviceClass: Int?, locationID: Int)],
        input: String? = nil
    ) -> USBPortTopology {
        USBPortTopology.make(
            usbCPorts: ports.map { USBPortTopology.PortNode(description: $0.0, number: $0.1) },
            devices: devices.map {
                USBPortTopology.DeviceNode(
                    port: $0.port, name: $0.name, deviceClass: $0.deviceClass, locationID: $0.locationID)
            },
            inputPort: input.flatMap { description in
                ports.first { $0.0 == description }.map {
                    USBPortTopology.PortNode(description: $0.0, number: $0.1)
                }
            })
    }

    @Test func aRailsOutputIsItsVoltsTimesItsAmpsAndAnIdleOneIsLeftOut() throws {
        let phone = try #require(PortOutput(channel: 1, volts: 5.222, amps: 0.806))
        #expect(phone.channel == 1 && abs(phone.watts - 4.209) < 0.001)
        #expect(PortOutput(channel: 2, volts: 5.0, amps: 0.03) == nil, "0.15 W: idle, under the floor")
        #expect(PortOutput(channel: 2, volts: 0, amps: 0) == nil, "nothing attached")
        #expect(PortOutput(channel: 2, volts: 5.0, amps: -0.5) == nil, "negative")
        #expect(
            PortOutput(channel: 2, volts: .nan, amps: 1) == nil
                && PortOutput(channel: 2, volts: 1, amps: .infinity) == nil)
        #expect(
            PortOutput(channel: 2, volts: nil, amps: 1) == nil && PortOutput(channel: 2, volts: 5, amps: nil) == nil)
        #expect(PortOutput(channel: 2, watts: 0.2) != nil, "the floor itself")
        #expect(PortOutput(channel: 2, watts: 0.19) == nil && PortOutput(channel: 2, watts: 200) == nil)
        #expect(PortOutput(channel: 2, watts: .nan) == nil)
    }

    @Test func theRegistrysPortListIsInMilliwattsAndItsNegotiatedPowerIsNeverRead() throws {
        let registry: [String: Any] = [
            "PowerOutDetails": [
                ["PortIndex": 1, "Watts": 8_900, "PDPowermW": 15_000],
                ["PortIndex": 3, "Watts": 120],
                ["Watts": 2_461],
                ["PortIndex": 2, "PDPowermW": 15_000],
                ["PortIndex": 4, "Watts": 160_000, "PDPowermW": 15_000],
            ]
        ]
        let outputs = PortOutput.details(from: registry["PowerOutDetails"])
        #expect(
            outputs.map(\.channel) == [1, 3],
            "the idle one, the one with only a negotiated figure and the port without a measurement are left out")
        #expect(outputs.map(\.watts) == [8.9, 2.461])
        #expect(outputs[0].watts == 8.9, "the measured Watts, not the 15000 mW contract")
        #expect(outputs[1].channel == 3, "a port without a PortIndex counts from 1")
        #expect(PortOutput.details(from: nil).isEmpty && PortOutput.details(from: "nope").isEmpty)
        var report = BatteryReport()
        report.apply(registry: registry)
        #expect(report.portOutputs.map(\.watts) == [8.9, 2.461])
        report.apply(registry: [:])
        #expect(report.portOutputs.isEmpty && report.gaugeWatts == nil)
    }

    @Test func theDevicesNameTheirPortsDeviceOrStayGenericWithTheChargingPortLeftOut() {
        let known = topology(
            ports: [("Port-USB-C@4", 4), ("Port-USB-C@1", 1), ("Port-USB-C@2", 2)],
            devices: [
                (port: "Port-USB-C@1", name: "iPhone", deviceClass: 0, locationID: 3),
                (port: "Port-USB-C@4", name: "USB2.0 Hub", deviceClass: 0x09, locationID: 1),
                (port: "Port-USB-C@4", name: "Billboard", deviceClass: 0x11, locationID: 2),
                (port: "Port-USB-C@2", name: "Apple Watch Magnetic Charger", deviceClass: 0, locationID: 4),
                (port: "Port-USB-C@1", name: " ", deviceClass: 0, locationID: 5),
            ],
            input: "Port-USB-C@2")
        #expect(known.ports.map(\.channel) == [1, 2, 3], "in PortNumber order, whatever the ports are named")
        #expect(known.ports.map(\.description) == ["Port-USB-C@1", "Port-USB-C@2", "Port-USB-C@4"])
        #expect(known.deviceName(forChannel: 1) == "iPhone")
        #expect(known.deviceName(forChannel: 2) == "Apple Watch Magnetic Charger")
        #expect(known.deviceName(forChannel: 3) == nil, "a hub and a billboard are not the device")
        #expect(known.deviceName(forChannel: 4) == nil)
        #expect(known.inputChannel == 2)

        #expect(topology(ports: [("Port-USB-C@1", 1)], devices: [], input: "Port-MagSafe 3@1").inputChannel == nil)
        #expect(topology(ports: [("Port-USB-C@1", 1)], devices: []).inputChannel == nil)

        let shared = topology(
            ports: [("Port-USB-C@1", 1)],
            devices: [
                (port: "Port-USB-C@1", name: "iPhone", deviceClass: 0, locationID: 1),
                (port: "Port-USB-C@1", name: "USB-C to SD Card Reader", deviceClass: 0, locationID: 2),
                (port: "Port-USB-C@1", name: "iPhone", deviceClass: 0, locationID: 3),
            ])
        #expect(shared.deviceName(forChannel: 1) == "iPhone +1", "a port's devices count, a repeat does not")

        let outputs = [
            PortOutput(channel: 3, watts: 0.6)!, PortOutput(channel: 1, watts: 8.9)!,
            PortOutput(channel: 2, watts: 2.0)!,
        ]
        let devices = USBOutput.devices(outputs, topology: known)
        #expect(devices.map(\.channel) == [1, 3], "the port the Mac charges from is left out, in channel order")
        #expect(devices.map(\.name) == ["iPhone", "USB-C"])
        #expect(devices.map(\.watts) == [8.9, 0.6])
    }

    /// The Mac's own use is what comes in, less the battery and the devices, whichever way the power goes, and the
    /// figures always add up.
    @Test func theMacsOwnUseLeavesOutTheBatteryAndTheDevicesOnTheAdapterAndOnTheBattery() throws {
        let phone = PoweredDevice(channel: 1, name: "iPhone", watts: 8.9)

        let charging = try #require(PowerFlow(isPluggedIn: true, adapter: 61.4, battery: 26.2, devices: [phone]))
        #expect(charging.state == .charging && charging.mac == 26.3)
        #expect(charging.portOutput == 8.9 && charging.devices.first?.name == "iPhone")
        #expect(addingUp(charging), "the adapter's adds up")

        let idle = try #require(PowerFlow(isPluggedIn: true, adapter: 19, battery: 0, devices: [phone]))
        #expect(idle.state == .idle && idle.mac == 10.1 && addingUp(idle))

        let assisting = try #require(PowerFlow(isPluggedIn: true, adapter: 87.7, battery: -16.9, devices: [phone]))
        #expect(assisting.state == .assisting && assisting.mac == 95.7 && addingUp(assisting))

        let battery = try #require(PowerFlow(isPluggedIn: false, adapter: nil, battery: -14.3, devices: [phone]))
        #expect(battery.state == .onBattery && battery.mac == 5.4 && addingUp(battery))

        let watch = PoweredDevice(channel: 3, name: "USB-C", watts: 0.64)
        let two = try #require(PowerFlow(isPluggedIn: false, adapter: 0, battery: -20, devices: [phone, watch]))
        #expect(two.portOutput == 9.5 && two.mac == 10.5 && addingUp(two))
    }

    /// Whether every figure the flow shows adds up: what comes in equals the Mac's own use, the battery and the
    /// devices, to the tenth of a watt, and the Mac's own use is never negative.
    private func addingUp(_ flow: PowerFlow) -> Bool {
        guard let adapter = flow.adapter, let mac = flow.mac, mac >= 0 else { return false }
        return abs(adapter - (mac + flow.battery + flow.portOutput)) < 0.001
    }

    @Test func anIdlePortIsLeftOutAndFiguresThatCannotBeOneMomentGiveNoFlow() throws {
        let live = PoweredDevice(channel: 1, name: "iPhone", watts: 8.9)
        let idle = PoweredDevice(channel: 2, name: "USB-C", watts: 0.12)
        let broken = PoweredDevice(channel: 3, name: "USB-C", watts: .nan)

        let quiet = try #require(PowerFlow(isPluggedIn: true, adapter: 60, battery: 0, devices: [idle, broken]))
        #expect(quiet.devices.isEmpty && quiet.portOutput == 0 && quiet.mac == 60)

        #expect(PowerFlow(isPluggedIn: false, adapter: nil, battery: -5, devices: [live]) == nil, "more than it gives")
        #expect(try #require(PowerFlow(isPluggedIn: false, adapter: nil, battery: -9, devices: [live])).mac == 0.1)
        #expect(PowerFlow(isPluggedIn: true, adapter: 5, battery: 0, devices: [live]) == nil, "under the device alone")
        #expect(
            PowerFlow(isPluggedIn: true, adapter: 20, battery: 15, devices: [live]) == nil, "under the battery and it")
        let tight = try #require(
            PowerFlow(
                isPluggedIn: true, adapter: 20, battery: 10,
                devices: [live, PoweredDevice(channel: 4, name: "USB-C", watts: 1.1)]))
        #expect(tight.mac == 0 && tight.portOutput == 10, "nothing left for the Mac, and nothing missing")
        #expect(
            PowerFlow(isPluggedIn: true, adapter: 5, battery: -16.9, devices: [live]) == nil,
            "the devices come from the adapter")
    }

    @Test func aDeviceThatMakesNoSenseIsRiddenOutAndThenLeftOut() throws {
        var tracker = PowerTracker()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        func reading(_ adapter: Double?, _ battery: Double, _ device: Double) -> PowerReading {
            PowerReading(
                isPluggedIn: true, adapter: adapter, battery: battery,
                devices: [PoweredDevice(channel: 1, name: "iPhone", watts: device)])
        }
        let good = tracker.update(reading(60, 25, 5), at: start)
        #expect(good?.mac == 30 && good?.devices.count == 1)
        #expect(tracker.update(reading(20, 25, 8.9), at: start + 1) == good, "the last good flow is kept")
        #expect(tracker.update(reading(20, 25, 8.9), at: start + 2) == good)
        let third = tracker.update(reading(20, 25, 8.9), at: start + 3)
        let givenUp = try #require(third)
        #expect(givenUp.adapter == nil && givenUp.mac == nil && givenUp.devices.isEmpty)
        #expect(givenUp.battery == 25)
    }
}
