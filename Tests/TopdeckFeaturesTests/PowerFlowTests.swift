// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import TopdeckFeatures

/// Where the power goes, from readings made up here: nothing opens the SMC.
struct PowerFlowTests {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func plugged(_ adapter: Double?, _ battery: Double?, gauge: Double? = nil) -> PowerReading {
        PowerReading(isPluggedIn: true, adapter: adapter, battery: battery, gauge: gauge)
    }

    private func unplugged(_ battery: Double?, adapter: Double? = 0, gauge: Double? = nil) -> PowerReading {
        PowerReading(isPluggedIn: false, adapter: adapter, battery: battery, gauge: gauge)
    }

    @Test func theAdaptersPowerIsSplitBetweenTheMacAndTheBattery() throws {
        let charging = try #require(PowerFlow(isPluggedIn: true, adapter: 61.42, battery: 26.19))
        #expect(charging.state == .charging)
        #expect(charging.adapter == 61.4 && charging.battery == 26.2 && charging.mac == 35.2)
        let idle = try #require(PowerFlow(isPluggedIn: true, adapter: 19, battery: 0.13))
        #expect(idle.state == .idle && idle.battery == 0 && idle.mac == 19)
        let assisting = try #require(PowerFlow(isPluggedIn: true, adapter: 87.77, battery: -16.92))
        #expect(assisting.state == .assisting && assisting.battery == -16.9 && assisting.mac == 104.7)
    }

    @Test func onBatteryTheMacUsesWhatTheBatteryGives() throws {
        let flow = try #require(PowerFlow(isPluggedIn: false, adapter: 61.4, battery: -14.32))
        #expect(flow.state == .onBattery && flow.adapter == 0, "the SMC's last adapter figure is left out")
        #expect(flow.battery == -14.3 && flow.mac == 14.3)
        #expect(PowerFlow(isPluggedIn: false, adapter: nil, battery: -0.3)?.battery == -0.3, "a Mac at rest")
    }

    @Test func figuresThatCannotBeOfOneMomentGiveNoFlow() {
        #expect(PowerFlow(isPluggedIn: true, adapter: 20, battery: 26) == nil, "more than comes in")
        #expect(PowerFlow(isPluggedIn: false, adapter: 0, battery: 12) == nil, "charging with no cable")
        #expect(PowerFlow(isPluggedIn: true, adapter: 20, battery: nil) == nil)
        #expect(PowerFlow(isPluggedIn: true, adapter: 20, battery: .nan) == nil)
    }

    @Test func anAdapterThatIsNotKnownLeavesTheMacsShareOut() throws {
        for adapter in [nil, 900, -1] as [Double?] {
            let flow = try #require(PowerFlow(isPluggedIn: true, adapter: adapter, battery: 20))
            #expect(flow.adapter == nil && flow.mac == nil && flow.battery == 20)
        }
    }

    @Test func aBatterysPowerNeedsAVoltageAndACurrentItCanHave() throws {
        #expect(BatteryPack(millivolts: 12_000, milliamps: -1000)?.watts == -12)
        #expect(BatteryPack(millivolts: 0, milliamps: 1000) == nil)
        #expect(BatteryPack(millivolts: 12_000, milliamps: 32_767) == nil)
        #expect(BatteryPack(millivolts: nil, milliamps: 1) == nil)
        var report = BatteryReport()
        report.apply(registry: ["Voltage": 12_000, "Amperage": -500, "InstantAmperage": -1000])
        #expect(report.gaugeWatts == -12, "the current now, not its average")
        report.apply(registry: ["Voltage": 12_000, "Amperage": -500])
        #expect(report.gaugeWatts == -6)
        report.apply(registry: [:])
        #expect(report.gaugeWatts == nil)
    }

    @Test func aReadingThatMakesNoSenseIsRiddenOutAFewTimes() {
        var tracker = PowerTracker()
        let good = tracker.update(plugged(60, 25), at: start)
        #expect(good?.mac == 35)
        #expect(tracker.update(plugged(20, 25), at: start + 1) == good)
        #expect(tracker.update(plugged(nil, nil), at: start + 2) == good)
        #expect(tracker.update(plugged(nil, nil), at: start + 3) == nil, "the third in a row")
        #expect(tracker.update(plugged(50, 25), at: start + 4)?.mac == 25)
        #expect(tracker.update(plugged(20, 25), at: start + 5)?.mac == 25, "the count starts over")
    }

    @Test func theLastFlowIsNotKeptAcrossTheCable() {
        var tracker = PowerTracker()
        _ = tracker.update(plugged(60, 25), at: start)
        #expect(tracker.update(unplugged(25, adapter: 60), at: start + 1) == nil, "still the current from before")
        #expect(tracker.update(unplugged(-12, adapter: 60), at: start + 2)?.state == .onBattery)
    }

    @Test func withoutTheSMCTheRegistrysFigureStandsInAlone() {
        var tracker = PowerTracker()
        let flow = tracker.update(plugged(60, nil, gauge: 20), at: start)
        #expect(flow?.battery == 20 && flow?.adapter == nil && flow?.mac == nil)
        #expect(tracker.update(unplugged(nil, gauge: -9), at: start + 1)?.battery == -9)
    }

    @Test func theAdapterFallsShortOnlyOnceTheBatteryHasHelpedForAWhile() {
        var tracker = PowerTracker()
        for second in 0..<10 {
            #expect(tracker.update(plugged(60, -8), at: start + Double(second))?.fallsShort == false)
        }
        #expect(tracker.update(plugged(60, -8), at: start + 10)?.fallsShort == true)
        #expect(tracker.update(plugged(60, 5), at: start + 11)?.fallsShort == false)
        #expect(tracker.update(plugged(60, -8), at: start + 12)?.fallsShort == false, "the wait starts over")
    }

    @Test func theCardSaysThePowerWithItsSignAndNothingAtRest() throws {
        func flow(_ isPluggedIn: Bool, _ battery: Double) -> PowerFlow? {
            PowerFlow(isPluggedIn: isPluggedIn, adapter: 60, battery: battery)
        }
        #expect(MacFormat.watts(flow(true, 26.2)) == "+26 W" && MacFormat.watts(flow(false, -12.3)) == "−12 W")
        #expect(MacFormat.watts(flow(false, -4.26)) == "−4.3 W")
        #expect(MacFormat.watts(flow(true, 0.2)) == nil && MacFormat.watts(nil) == nil)
        #expect(MacFormat.spokenWatts(flow(true, 26.2)) == "charging at 26 watts")
        #expect(MacFormat.spokenWatts(flow(false, -12.3)) == "draining at 12 watts")
        #expect(MacFormat.spokenWatts(flow(true, 0)) == nil)
        var short = try #require(flow(true, -17))
        #expect(MacFormat.spokenWatts(short) == "draining at 17 watts")
        short.fallsShort = true
        #expect(MacFormat.spokenWatts(short) == "the adapter falls short, draining at 17 watts")
    }
}

/// The Power screen's geometry and words. The layout's checks follow those of the project it comes from.
struct PowerScreenTests {
    private func layout(_ isPluggedIn: Bool, _ adapter: Double?, _ battery: Double) throws -> PowerFlowLayout {
        let flow = try #require(PowerFlow(isPluggedIn: isPluggedIn, adapter: adapter, battery: battery))
        return PowerFlowLayout(flow, height: 124, gap: 24)
    }

    private func thickness(_ span: ClosedRange<CGFloat>) -> CGFloat { span.upperBound - span.lowerBound }

    /// Whether two ribbons swap places between the two sides: the order they leave their sources in has to be the
    /// order they arrive at their sinks in.
    private func crosses(_ layout: PowerFlowLayout) -> Bool {
        let links = layout.links
        return !zip(links, links.dropFirst()).allSatisfy {
            $0.start.upperBound <= $1.start.lowerBound && $0.end.upperBound <= $1.end.lowerBound
        }
    }

    @Test func chargingSplitsTheAdapterBetweenTheMacAndTheBattery() throws {
        let charging = try layout(true, 60, 15)
        #expect(charging.links.map(\.id) == ["adapter-mac", "adapter-battery"])
        #expect(charging.links.map { thickness($0.start) } == [75, 25], "as thick as their watts")
        #expect(charging.nodes.filter(\.isSource).map(\.kind) == [.adapter])
        #expect(charging.nodes.filter { !$0.isSource }.map(\.kind) == [.mac, .battery])
        #expect(charging.nodes.filter { !$0.isSource }.map(\.span) == [0...75, 99...124], "over the whole height")
        #expect(charging.nodes.first { $0.isSource }?.span == 12...112, "centred beside them")
    }

    @Test func anAssistingBatteryJoinsTheAdapterUnderIt() throws {
        let assisting = try layout(true, 60, -20)
        #expect(assisting.links.map(\.id) == ["adapter-mac", "battery-mac"])
        #expect(assisting.links.map { thickness($0.end) } == [75, 25])
        #expect(assisting.links[0].start.upperBound < assisting.links[1].start.lowerBound, "they do not cross")
        #expect(assisting.links[0].end.upperBound == assisting.links[1].end.lowerBound)
    }

    @Test func oneWayIsOneRibbonOverTheHeight() throws {
        #expect(try layout(true, 19, 0).links.map(\.id) == ["adapter-mac"])
        let battery = try layout(false, nil, -14)
        #expect(battery.links.map(\.id) == ["battery-mac"] && battery.links[0].start == 0...124)
        #expect(battery.nodes.map(\.kind) == [.battery, .mac])
    }

    @Test func aThinRibbonStaysVisibleAndTheOtherGivesItTheRoom() throws {
        let trickle = try layout(true, 100, 0.5)
        let sizes = trickle.links.map { thickness($0.start) }
        #expect(sizes[1] == 3 && sizes[0] == 97)
        #expect(try layout(true, nil, 20).links.isEmpty, "the adapter's power is not known")
        #expect(try layout(true, 0, 0).nodes.isEmpty, "nothing flows")
        let tiny = PowerFlowLayout(
            try #require(PowerFlow(isPluggedIn: true, adapter: 60, battery: 15)), height: 0, gap: 24)
        #expect(tiny.links.allSatisfy { thickness($0.start) >= 0 && thickness($0.end) >= 0 })
    }

    @Test func labelsStayInsideAndApart() throws {
        let nodes = try layout(true, 100, 0.5).nodes.filter { !$0.isSource }
        let centers = PowerFlowLayout.labelCenters(nodes, label: 50, height: 124)
        #expect(centers.count == 2 && centers[1] - centers[0] >= 50)
        #expect(centers[0] >= 25 && centers[1] <= 99)
    }

    @Test func aRibbonsOutlineRunsFromEdgeToEdge() {
        let box = PowerFlowLayout.ribbon(from: 10...30, to: 40...60, width: 200).boundingBoxOfPath
        #expect(box.minX == 0 && box.maxX == 200 && box.minY == 10 && box.maxY == 60)
    }

    @Test func theCurveKeepsZeroInViewAndABatteryAtRestLevel() {
        let size = CGSize(width: 100, height: 52)
        let both = PowerCurve.curve([-10, 0, 40], in: size)
        #expect(both.points.map(\.x) == [0, 50, 100])
        #expect(both.points[0].y == 51 && both.points[1].y == both.zero && both.points[2].y == 1)
        let rest = PowerCurve.curve([0, 0], in: size)
        #expect(rest.zero == 51 && rest.points.allSatisfy { $0.y == rest.zero })
        #expect(PowerCurve.curve([-1, -1], in: size).zero == 1, "draining hangs from the top")
        #expect(PowerCurve.curve([3], in: size).points.isEmpty, "one value is no line")
    }

    @Test func aDeviceTheMacPowersIsABranchOfTheDiagramBesideTheMac() throws {
        let phone = PoweredDevice(channel: 1, name: "iPhone", watts: 8.9)
        let charging = try #require(PowerFlow(isPluggedIn: true, adapter: 61.4, battery: 26.2, devices: [phone]))
        let layout = PowerFlowLayout(charging, height: 124, gap: 24)
        #expect(layout.links.map(\.id) == ["adapter-mac", "adapter-battery", "adapter-device(1)"])
        #expect(layout.nodes.filter(\.isSource).map(\.kind) == [.adapter])
        #expect(layout.nodes.filter { !$0.isSource }.map(\.kind) == [.mac, .battery, .device(1)])
        // Each ribbon is as thick as its watts: 26.3, 26.2 and 8.9 of 61.4, in 76 points.
        #expect(layout.links.map { (thickness($0.start) * 100).rounded() / 100 } == [32.55, 32.43, 11.02])
        #expect(layout.nodes.first { $0.isSource }?.span == 24...100, "centred beside them")
        let sinks = layout.nodes.filter { !$0.isSource }
        #expect(sinks.map { ($0.span.lowerBound * 100).rounded() / 100 } == [0, 56.55, 112.98])
    }

    @Test func twoDevicesAreTwoBranchesAndNoneOfTheRibbonsCross() throws {
        let phone = PoweredDevice(channel: 1, name: "iPhone", watts: 8.9)
        let watch = PoweredDevice(channel: 3, name: "USB-C", watts: 2.5)
        let charging = try #require(
            PowerFlow(isPluggedIn: true, adapter: 61.4, battery: 26.2, devices: [phone, watch]))
        let layout = PowerFlowLayout(charging, height: 124, gap: 16)
        #expect(
            layout.links.map(\.id) == ["adapter-mac", "adapter-battery", "adapter-device(1)", "adapter-device(3)"])
        #expect(layout.nodes.filter { !$0.isSource }.map(\.kind) == [.mac, .battery, .device(1), .device(3)])
        #expect(!crosses(layout))
        #expect(charging.mac == 23.8 && charging.portOutput == 11.4, "the adapter's adds up")

        let battery = try #require(PowerFlow(isPluggedIn: false, adapter: nil, battery: -20, devices: [phone]))
        let onBattery = PowerFlowLayout(battery, height: 124, gap: 24)
        #expect(onBattery.links.map(\.id) == ["battery-mac", "battery-device(1)"])
        #expect(onBattery.nodes.map(\.kind) == [.battery, .mac, .device(1)])
        #expect(!crosses(onBattery))

        let assisting = try #require(PowerFlow(isPluggedIn: true, adapter: 87.7, battery: -16.9, devices: [phone]))
        let short = PowerFlowLayout(assisting, height: 124, gap: 24)
        #expect(short.links.map(\.id) == ["adapter-device(1)", "adapter-mac", "battery-mac"])
        #expect(short.nodes.filter(\.isSource).map(\.kind) == [.adapter, .battery])
        #expect(short.nodes.filter { !$0.isSource }.map(\.kind) == [.device(1), .mac])
        #expect(assisting.mac == 95.7 && !crosses(short))
        // The adapter gives the device its 8.9 W and the Mac 78.8, and the battery the other 16.9: 104.6 in all.
        let widths = short.links.map { thickness($0.start) }
        #expect(abs(widths[0] - (124 - 48) * 8.9 / 104.6) < 0.01)
        #expect(abs(widths[1] - (124 - 48) * 78.8 / 104.6) < 0.01)
        #expect(abs(widths[2] - (124 - 48) * 16.9 / 104.6) < 0.01)
    }

    @Test func labelsShareTheHeightWhenThereAreMoreNodesThanItHolds() {
        let nodes = (0..<4).map { index in
            PowerFlowLayout.Node(
                kind: .device(index + 1), isSource: false, span: CGFloat(index * 10)...CGFloat(index * 10 + 8))
        }
        let apart = PowerFlowLayout.labelCenters(nodes, label: 20, height: 124)
        #expect(zip(apart, apart.dropFirst()).allSatisfy { $1 - $0 >= 20 })
        let tight = PowerFlowLayout.labelCenters(nodes, label: 60, height: 124)
        #expect(tight.first == 30 && tight.last == 94, "inside the height")
        #expect(zip(tight, tight.dropFirst()).allSatisfy { abs(($1 - $0) - 64.0 / 3) < 0.001 })
    }

    @Test func theFiguresAndTheirWords() throws {
        #expect(MacFormat.tenths(35.2) == "35.2" && MacFormat.signedTenths(26.2) == "+26.2")
        #expect(MacFormat.signedTenths(-16.9) == "−16.9")
        let pack = try #require(BatteryPack(millivolts: 12_940, milliamps: -1010))
        #expect(MacFormat.pack(pack) == "12.9 V, −1.01 A")
        let charging = try #require(PowerFlow(isPluggedIn: true, adapter: 61.4, battery: 26.2))
        #expect(
            MacFormat.spokenFlow(charging, percent: 42)
                == "Adapter 61.4 watts. Mac 35.2 watts. Battery charging at 26.2 watts, 42 percent.")
        let battery = try #require(PowerFlow(isPluggedIn: false, adapter: nil, battery: -14.3))
        #expect(MacFormat.spokenFlow(battery, percent: nil) == "Mac 14.3 watts. Battery draining at 14.3 watts.")
        let idle = try #require(PowerFlow(isPluggedIn: true, adapter: 19, battery: 0))
        #expect(
            MacFormat.spokenFlow(idle, percent: 80)
                == "Adapter 19.0 watts. Mac 19.0 watts. Battery at rest, 80 percent.")
        let withPhone = try #require(
            PowerFlow(
                isPluggedIn: true, adapter: 61.4, battery: 26.2,
                devices: [PoweredDevice(channel: 1, name: "iPhone", watts: 8.9)]))
        #expect(
            MacFormat.spokenFlow(withPhone, percent: 42)
                == "Adapter 61.4 watts. Mac 26.3 watts. Battery charging at 26.2 watts, 42 percent. iPhone 8.9 watts.")
    }

    @Test func theHistoryKeepsTheBatterysPowerWithItsSign() {
        var history = PerformanceHistory()
        var snapshot = PerformanceFeature.Snapshot()
        history.record(snapshot)
        #expect(history.power.values.isEmpty)
        snapshot.power = PowerFlow(isPluggedIn: false, adapter: nil, battery: -12)
        history.record(snapshot)
        snapshot.power = PowerFlow(isPluggedIn: true, adapter: 60, battery: 25)
        history.record(snapshot)
        #expect(history.power.values == [-12, 25])
    }
}

/// What the Mac's share goes to.
struct PowerBreakdownTests {
    @Test func thePartsAddUpToTheMac() throws {
        let parts = try #require(
            PowerBreakdown(
                mac: 35.2,
                parts: .init(cpu: 18.42, gpu: 6.07, memory: 4.1, neuralEngine: 0.6)))
        #expect(parts.cpu == 18.4 && parts.gpu == 6.1 && parts.memory == 4.1)
        #expect(parts.neuralEngine == 0.6 && parts.other == 6)
        #expect(MacFormat.parts(parts).map(\.name) == ["CPU", "GPU", "Memory", "Neural Engine", "Other"])
    }

    @Test func aPartThatIsNotMeasuredIsInOther() throws {
        let cpu = try #require(PowerBreakdown(mac: 20, parts: .init(cpu: 12, gpu: nil, memory: nil, neuralEngine: nil)))
        #expect(cpu.gpu == nil && cpu.memory == nil && cpu.other == 8)
        let neural = try #require(
            PowerBreakdown(
                mac: 20,
                parts: .init(cpu: 12, gpu: nil, memory: nil, neuralEngine: 0.05)))
        #expect(neural.neuralEngine == nil && neural.other == 8, "a quiet Neural Engine is in Other")
        #expect(MacFormat.parts(neural).map(\.name) == ["CPU", "Other"])
        #expect(PowerBreakdown(mac: 20, parts: .init(cpu: nil, gpu: nil, memory: nil, neuralEngine: nil)) == nil)
        #expect(PowerBreakdown(mac: 0, parts: .init(cpu: 5, gpu: 5, memory: nil, neuralEngine: nil)) == nil)
    }

    @Test func thePartsNeverAddUpToMoreThanTheMac() throws {
        #expect(
            PowerBreakdown(mac: 10, parts: .init(cpu: 9, gpu: 4, memory: nil, neuralEngine: nil)) == nil)
        let parts = try #require(
            PowerBreakdown(mac: 10, parts: .init(cpu: 9, gpu: 1, memory: nil, neuralEngine: nil)))
        #expect(parts.cpu == 9 && parts.gpu == 1 && parts.other == 0)
    }

    @Test func aMissingOrFrozenCounterIsNotShown() {
        var tracker = IOReportPowerTracker()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        #expect(
            tracker.update(
                [IOReportPowerTracker.cpu: 1_000_000_000, IOReportPowerTracker.gpu: 2_000_000_000], at: start
            ).isEmpty, "the first sample is only a baseline")
        #expect(
            tracker.update(
                [
                    IOReportPowerTracker.cpu: 1_000_000_001,
                    IOReportPowerTracker.gpu: 2_000_000_002,
                ], at: start.addingTimeInterval(1)) == [
                    IOReportPowerTracker.cpu: 1e-9, IOReportPowerTracker.gpu: 2e-9,
                ])
        #expect(
            tracker.update(
                [IOReportPowerTracker.cpu: 1_000_000_002], at: start.addingTimeInterval(2)) == [
                    IOReportPowerTracker.cpu: 1e-9
                ], "a missing channel is omitted")
        #expect(
            tracker.update(
                [IOReportPowerTracker.cpu: 1_000_000_002], at: start.addingTimeInterval(3)
            ).isEmpty, "a frozen counter is not zero watts")
    }

    @Test func aCounterThatResetsStartsAgain() {
        var tracker = IOReportPowerTracker()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        _ = tracker.update([IOReportPowerTracker.cpu: 10], at: start)
        #expect(
            tracker.update([IOReportPowerTracker.cpu: 5], at: start.addingTimeInterval(1)).isEmpty, "it reset")
        #expect(
            tracker.update([IOReportPowerTracker.cpu: 6], at: start.addingTimeInterval(2))[IOReportPowerTracker.cpu]
                == 1e-9)
        #expect(IOReportPowerTracker.watts(before: 10, after: 5, seconds: 1) == nil)
        #expect(IOReportPowerTracker.watts(before: .max, after: 0, seconds: 1) == nil, "a wrapped counter resets")
    }

    @Test func theLastGoodSplitStaysWhenASampleCannotBeRight() {
        var tracker = BreakdownTracker()
        let good = tracker.update(
            mac: 30, parts: .init(cpu: 10, gpu: 5, memory: nil, neuralEngine: nil))
        #expect(good?.cpu == 10 && good?.gpu == 5 && good?.other == 15)
        #expect(
            tracker.update(mac: 30, parts: .init(cpu: 30, gpu: 5, memory: nil, neuralEngine: nil)) == good,
            "the parts cannot be more than the whole")
        #expect(
            tracker.update(mac: nil, parts: .init(cpu: 10, gpu: 5, memory: nil, neuralEngine: nil)) == nil,
            "missing readings hide the split")
        #expect(tracker.update(mac: 30, parts: nil) == nil, "a frozen set of counters hides the split")
    }
}
