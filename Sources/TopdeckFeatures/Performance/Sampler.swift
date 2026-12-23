// SPDX-License-Identifier: MIT
import Foundation

enum SamplingProbe: CaseIterable, Hashable, Sendable {
    case quick, diskSpace, networkInterface, temperatures
}

enum ProbeReading: Sendable {
    case quick(PerformanceFeature.Snapshot, ratesReady: Bool)
    case diskSpace(free: Int64, total: Int64, sampledAt: Date)
    case networkInterface(String?, sampledAt: Date)
    case temperatures(Temperatures?)
}

/// Each probe has its own serial queue, so a slow reading never holds up another one.
protocol SnapshotSource: AnyObject, Sendable {
    func read(_ probe: SamplingProbe) -> ProbeReading?
    func reset()
}

/// The quick readings, and the disk, network-name and temperature probes that can take longer. Each probe is
/// touched only from its own queue; `reset()` runs on the quick queue between visits.
final class Sampler: SnapshotSource, @unchecked Sendable {
    private struct Previous {
        var at: Date
        var cores: [CPUTicks]
        var disk: (read: UInt64, written: UInt64)?
        var traffic: [String: Traffic]
        var processes: [ProcessSample]
    }

    /// Set up by the first quick reading, so none of it happens on the main actor.
    private var layout = CoreLayout(efficiency: 0, performance: 0)
    private var smc: SMCReader?
    private var ioReport: IOReportPowerReader?
    private var isSetUp = false
    private var snapshot = PerformanceFeature.Snapshot()
    private var last: Previous?
    private var power = PowerTracker()
    private var parts = BreakdownTracker()

    /// Only the temperature queue touches these.
    private var temperatureSensors: TemperatureSensors?
    private var temperatureSMC: SMCReader?
    private var isTemperatureSetUp = false

    /// Only their own queues touch these; a failed disk-space read is tried again after the same 15-second interval.
    private var diskSpaceReadAt: Date?
    private var networkInterfaceReadAt: Date?

    func read(_ probe: SamplingProbe) -> ProbeReading? {
        switch probe {
        case .quick: return quick()
        case .diskSpace: return diskSpace()
        case .networkInterface: return networkInterface()
        case .temperatures: return temperatures()
        }
    }

    func reset() {
        last = nil
        power = PowerTracker()
        parts = BreakdownTracker()
        snapshot.efficiencyCores = []
        snapshot.performanceCores = []
        snapshot.diskRead = nil
        snapshot.diskWritten = nil
        snapshot.network = nil
        snapshot.topCPU = []
        snapshot.topMemory = []
        snapshot.power = nil
        snapshot.breakdown = nil
    }

    private func quick() -> ProbeReading {
        if !isSetUp {
            isSetUp = true
            layout = Probes.coreLayout()
            smc = SMCReader()
            ioReport = IOReportPowerReader()
            snapshot.chipName = Probes.chipName()
        }
        smc?.startRound()
        let now = Date.now
        let hadPrevious = last != nil
        let current = Previous(
            at: now, cores: Probes.coreTicks(), disk: Probes.diskTotals(), traffic: InterfaceCounters.read(),
            processes: Probes.processes())
        var next = snapshot
        if let last {
            let seconds = now.timeIntervalSince(last.at)
            let loads = CPUTicks.loads(from: last.cores, to: current.cores)
            (next.efficiencyCores, next.performanceCores) = layout.split(loads)
            if let before = last.disk, let after = current.disk {
                next.diskRead = perSecond(from: before.read, to: after.read, seconds: seconds)
                next.diskWritten = perSecond(from: before.written, to: after.written, seconds: seconds)
            }
            if seconds > 0 {
                let moved = InterfaceCounters.moved(from: last.traffic, to: current.traffic)
                next.network = Rate(down: Double(moved.down) / seconds, up: Double(moved.up) / seconds)
            }
            let usage = ProcessUsage.cpu(from: last.processes, to: current.processes, seconds: seconds)
            next.topCPU = Self.named(ProcessUsage.topByCPU(usage, limit: PerformanceFeature.listedProcesses))
            next.topMemory = Self.named(ProcessUsage.topByMemory(usage, limit: PerformanceFeature.listedProcesses))
        }
        next.gpu = Probes.gpuUsage()
        next.memory = Probes.memory()
        next.pressure = Probes.memoryPressure()
        next.loadAverage = Probes.loadAverage()
        next.thermal = ThermalLevel(ProcessInfo.processInfo.thermalState)
        next.battery = Probes.battery()
        next.pack = next.battery == nil ? nil : smc?.batteryPack()
        next.power = next.battery.flatMap { battery in
            let devices = Self.poweredDevices(rails: smc?.portOutputs(), registry: battery.portOutputs)
            return power.update(
                PowerReading(
                    isPluggedIn: battery.isPluggedIn, adapter: smc?.adapterPower(), battery: next.pack?.watts,
                    gauge: battery.gaugeWatts, devices: devices), at: now)
        }
        if next.battery != nil {
            next.breakdown = parts.update(mac: next.power?.mac, parts: ioReport?.read())
        } else {
            next.breakdown = nil
        }
        last = current
        snapshot = next
        return .quick(next, ratesReady: hadPrevious)
    }

    private func diskSpace() -> ProbeReading? {
        let now = Date.now
        if let diskSpaceReadAt, now.timeIntervalSince(diskSpaceReadAt) < 15 { return nil }
        let space = Probes.diskSpace()
        let sampledAt = Date.now
        diskSpaceReadAt = sampledAt
        guard let space else { return nil }
        return .diskSpace(free: space.free, total: space.total, sampledAt: sampledAt)
    }

    private func networkInterface() -> ProbeReading? {
        let now = Date.now
        if let networkInterfaceReadAt, now.timeIntervalSince(networkInterfaceReadAt) < 15 { return nil }
        let name = Probes.primaryInterface()
        let sampledAt = Date.now
        networkInterfaceReadAt = sampledAt
        return .networkInterface(name, sampledAt: sampledAt)
    }

    private func temperatures() -> ProbeReading {
        if !isTemperatureSetUp {
            isTemperatureSetUp = true
            temperatureSensors = TemperatureSensors()
            temperatureSMC = SMCReader()
        }
        temperatureSMC?.startRound()
        var temperatures = Temperatures(from: temperatureSensors?.read() ?? [])
        temperatures.apply(
            smcGPU: temperatureSMC?.gpuTemperature(),
            smcBattery: temperatures.battery == nil ? temperatureSMC?.batteryTemperature() : nil)
        return .temperatures(temperatures.isEmpty ? nil : temperatures)
    }

    /// The devices the Mac powers over USB-C: the SMC's live rails where they answer, else the battery's registry
    /// entry, each named from the registry and with the port the Mac charges from left out.
    private static func poweredDevices(rails: [PortOutput]?, registry: [PortOutput]) -> [PoweredDevice] {
        let outputs = rails ?? registry
        guard !outputs.isEmpty else { return [] }
        return USBOutput.devices(outputs, topology: Probes.usbPortTopology())
    }

    private static func named(_ usage: [ProcessUsage]) -> [ProcessUsage] {
        usage.map {
            var usage = $0
            usage.name = Probes.name(of: usage.pid)
            return usage
        }
    }
}
