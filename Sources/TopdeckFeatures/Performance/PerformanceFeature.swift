// SPDX-License-Identifier: MIT
import Foundation
import Observation
import SwiftUI
import TopdeckCore

/// How the Mac is doing: per-core CPU, GPU, memory, disk, network, the busiest apps, temperature, and
/// the battery's health. It reads once a second while the tab is on screen and not at all otherwise:
/// no timer in the background, no alerts, and a minute of history only while it is on screen. Rates
/// start with two readings from the same visit; the last reading is retained briefly between visits.
/// Each probe runs on its own queue so a slow system call never holds up the others or the main actor.
@MainActor
@Observable
public final class PerformanceFeature: NotchFeature {
    /// One look at the Mac. Rates are nil until there are two readings to subtract.
    struct Snapshot: Equatable, Sendable {
        var efficiencyCores: [Double] = []
        var performanceCores: [Double] = []
        var gpu: Double?
        var memory: MemorySample?
        var pressure = MemoryPressure.normal
        var diskRead: Double?
        var diskWritten: Double?
        var diskFree: Int64?
        var diskTotal: Int64?
        var network: Rate?
        var topCPU: [ProcessUsage] = []
        var topMemory: [ProcessUsage] = []
        var temperatures: Temperatures?
        var battery: BatteryReport?
        /// Where the power goes; nil on a Mac without a battery, or while it isn't known.
        var power: PowerFlow?
        /// The battery's voltage and current, from the SMC alone.
        var pack: BatteryPack?
        /// What the Mac's own share of the power goes to; nil while it is turned off or not known.
        var breakdown: PowerBreakdown?
        var loadAverage: Double?
        var chipName: String?
        var thermal = ThermalLevel.normal
        /// "Wi-Fi", "Ethernet", or the interface's name.
        var networkInterface: String?

        var cpu: Double? {
            let cores = efficiencyCores + performanceCores
            return cores.isEmpty ? nil : cores.reduce(0, +) / Double(cores.count)
        }
    }

    public let id = FeatureID.performance
    public var phase: FeaturePhase = .stopped {
        didSet { if phase != oldValue { update() } }
    }
    private(set) var snapshot = Snapshot()
    /// The last minute of each reading, for the sparklines.
    private(set) var history = PerformanceHistory()
    /// How many processes each top list keeps: as many as the largest deck has rows for.
    nonisolated static let listedProcesses = 12

    /// A probe never overlaps itself, and the first readings run at user-initiated priority.
    @ObservationIgnored let queues: [SamplingProbe: DispatchQueue] = [
        .quick: DispatchQueue(label: "net.icuai.topdeck.performance.quick", qos: .userInitiated),
        .diskSpace: DispatchQueue(label: "net.icuai.topdeck.performance.disk-space", qos: .userInitiated),
        .networkInterface: DispatchQueue(label: "net.icuai.topdeck.performance.network-interface", qos: .userInitiated),
        .temperatures: DispatchQueue(label: "net.icuai.topdeck.performance.temperatures", qos: .userInitiated),
    ]
    @ObservationIgnored private let makeSource: () -> any SnapshotSource
    @ObservationIgnored private let interval: TimeInterval
    @ObservationIgnored private let firstRateDelay: TimeInterval
    @ObservationIgnored private var timer: DispatchSourceTimer?
    /// Reused between visits, but never read while the tab is out of sight.
    @ObservationIgnored private var source: (any SnapshotSource)?
    /// Quick and temperature readings from an old visit are thrown away; slow disk and network-name readings are retained.
    @ObservationIgnored private var visit = 0
    @ObservationIgnored private var reading: [SamplingProbe: Bool] = [:]
    @ObservationIgnored private var readingVisit: [SamplingProbe: Int] = [:]
    @ObservationIgnored private var pending: [SamplingProbe: Bool] = [:]
    @ObservationIgnored private var firstTick = false
    @ObservationIgnored private var lastQuickUpdate: Date?
    @ObservationIgnored private var lastRatesUpdate: Date?
    @ObservationIgnored private var lastDiskSpaceUpdate: Date?
    @ObservationIgnored private var lastNetworkInterfaceUpdate: Date?
    @ObservationIgnored private var lastTemperaturesUpdate: Date?

    /// Two 15-second disk and network-name intervals, so one delayed refresh cannot blank the last value.
    static let retainedValueLifetime: TimeInterval = 30

    public convenience init() { self.init(source: { Sampler() }) }

    /// `interval` is how often to read; `firstRateDelay` starts the second reading before the steady interval.
    init(source: @escaping () -> any SnapshotSource, interval: TimeInterval = 1, firstRateDelay: TimeInterval = 0.3) {
        makeSource = source
        self.interval = interval
        self.firstRateDelay = firstRateDelay
    }

    public var view: some View { PerformanceView(performance: self) }

    /// Shows `readings` as the history, the last of them as now, with no reader: for screenshots and tests.
    func preview(_ readings: [Snapshot]) {
        history = PerformanceHistory()
        for reading in readings { history.record(reading) }
        snapshot = readings.last ?? Snapshot()
    }

    /// "Wi-Fi", "Ethernet" or the interface's name, for the Mac page's Network row.
    public var networkName: String? { snapshot.networkInterface }

    /// The process using the most CPU now, for the Mac page's System row; nil while none is known or none is busy.
    public var busiestProcess: (name: String, cpu: Double)? {
        snapshot.topCPU.first.flatMap { $0.name.isEmpty ? nil : ($0.name, $0.cpu) }
    }

    /// Whether a reading is scheduled.
    var isSampling: Bool { timer != nil }

    private func update() {
        guard phase == .foreground else { return stop() }
        guard timer == nil else { return }
        if source == nil { source = makeSource() }
        expireCachedValues(at: .now)
        sample()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + min(interval, firstRateDelay), repeating: interval, leeway: .milliseconds(100))
        firstTick = true
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let isFirstTick = self.firstTick
                self.firstTick = false
                self.expireCachedValues(at: .now)
                self.sample(firstTick: isFirstTick)
            }
        }
        timer.resume()
        self.timer = timer
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        visit += 1
        history = PerformanceHistory()
        for probe in SamplingProbe.allCases { pending[probe] = false }
        if let source { queues[.quick]?.async { source.reset() } }
    }

    /// Starts all probes. A second tick in the same visit skips a busy probe; a new visit resumes it on completion.
    func sample() {
        sample(firstTick: false)
    }

    private func sample(firstTick: Bool) {
        for probe in SamplingProbe.allCases { sample(probe, firstTick: firstTick) }
    }

    private func sample(_ probe: SamplingProbe, firstTick: Bool = false) {
        guard phase == .foreground, let source else { return }
        if reading[probe] == true {
            if readingVisit[probe] != visit || firstTick { pending[probe] = true }
            return
        }
        reading[probe] = true
        readingVisit[probe] = visit
        let visit = visit
        queues[probe]?.async { [weak self] in
            let result = source.read(probe)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish(result, probe: probe, visit: visit) } }
        }
    }

    private func finish(_ result: ProbeReading?, probe: SamplingProbe, visit: Int) {
        reading[probe] = false
        if let result {
            switch result {
            case .diskSpace(_, _, let sampledAt), .networkInterface(_, let sampledAt):
                apply(result, at: sampledAt)
            default:
                if visit == self.visit, phase == .foreground { apply(result, at: .now) }
            }
        }
        let readAgain = pending[probe] == true
        pending[probe] = false
        if readAgain, phase == .foreground { sample(probe) }
    }

    func expireCachedValues(at now: Date) {
        if stale(lastQuickUpdate, at: now) {
            snapshot.gpu = nil
            snapshot.memory = nil
            snapshot.pressure = .normal
            snapshot.battery = nil
            snapshot.pack = nil
            snapshot.loadAverage = nil
            snapshot.chipName = nil
            snapshot.thermal = .normal
            lastQuickUpdate = nil
        }
        if stale(lastRatesUpdate, at: now) {
            snapshot.efficiencyCores = []
            snapshot.performanceCores = []
            snapshot.diskRead = nil
            snapshot.diskWritten = nil
            snapshot.network = nil
            snapshot.topCPU = []
            snapshot.topMemory = []
            snapshot.power = nil
            snapshot.breakdown = nil
            lastRatesUpdate = nil
        }
        if stale(lastDiskSpaceUpdate, at: now) {
            snapshot.diskFree = nil
            snapshot.diskTotal = nil
            lastDiskSpaceUpdate = nil
        }
        if stale(lastNetworkInterfaceUpdate, at: now) {
            snapshot.networkInterface = nil
            lastNetworkInterfaceUpdate = nil
        }
        if stale(lastTemperaturesUpdate, at: now) {
            snapshot.temperatures = nil
            lastTemperaturesUpdate = nil
        }
    }

    private func stale(_ date: Date?, at now: Date) -> Bool {
        guard let date else { return true }
        return now.timeIntervalSince(date) > Self.retainedValueLifetime
    }

    private func apply(_ result: ProbeReading, at now: Date) {
        switch result {
        case .quick(let next, let ratesReady):
            let before = snapshot
            var merged = next
            merged.diskFree = before.diskFree
            merged.diskTotal = before.diskTotal
            merged.networkInterface = before.networkInterface
            merged.temperatures = before.temperatures
            if !ratesReady {
                merged.efficiencyCores = before.efficiencyCores
                merged.performanceCores = before.performanceCores
                merged.diskRead = before.diskRead
                merged.diskWritten = before.diskWritten
                merged.network = before.network
                merged.topCPU = before.topCPU
                merged.topMemory = before.topMemory
                merged.power = before.power
                merged.breakdown = before.breakdown
            } else {
                lastRatesUpdate = now
            }
            snapshot = merged
            lastQuickUpdate = now
            if before != snapshot {
                var recent = snapshot
                if !ratesReady {
                    recent.efficiencyCores = []
                    recent.performanceCores = []
                    recent.diskRead = nil
                    recent.diskWritten = nil
                    recent.network = nil
                    recent.topCPU = []
                    recent.topMemory = []
                    recent.power = nil
                }
                history.record(recent)
            }
        case .diskSpace(let free, let total, let sampledAt):
            snapshot.diskFree = free
            snapshot.diskTotal = total
            lastDiskSpaceUpdate = sampledAt
        case .networkInterface(let name, let sampledAt):
            snapshot.networkInterface = name
            lastNetworkInterfaceUpdate = sampledAt
        case .temperatures(let temperatures):
            snapshot.temperatures = temperatures
            lastTemperaturesUpdate = now
        }
    }
}
