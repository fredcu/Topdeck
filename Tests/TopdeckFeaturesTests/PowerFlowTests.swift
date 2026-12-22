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
        #expect(PowerReading.watts(millivolts: 12_000, milliamps: -1000) == -12)
        #expect(PowerReading.watts(millivolts: 0, milliamps: 1000) == nil)
        #expect(PowerReading.watts(millivolts: 12_000, milliamps: 32_767) == nil)
        #expect(PowerReading.watts(millivolts: nil, milliamps: 1) == nil)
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
