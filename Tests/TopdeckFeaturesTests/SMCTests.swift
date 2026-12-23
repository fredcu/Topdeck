// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import TopdeckFeatures

/// The SMC's request and its values, as pure logic: nothing here opens the SMC.
struct SMCTests {
    @Test func theRequestIsTheEightyBytesTheSMCExpects() {
        #expect(MemoryLayout<SMC.KeyData>.size == 80 && MemoryLayout<SMC.KeyData>.stride == 80)
        #expect(MemoryLayout<SMC.KeyData.KeyInfo>.stride == 12)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.key) == 0)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.version) == 4)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.limit) == 12)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.keyInfo) == 28)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.result) == 40)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.command) == 42)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.data32) == 44)
        #expect(MemoryLayout<SMC.KeyData>.offset(of: \.bytes) == 48)
    }

    @Test func aFourCharacterCodeIsPackedFirstCharacterHighest() {
        #expect(SMC.code("flt ") == 0x666C_7420)
        #expect(SMC.code("Tg0U") == 0x5467_3055)
        #expect(SMC.code("Tg0") == nil && SMC.code("Tg0UU") == nil && SMC.code("Tg0é") == nil)
    }

    @Test func aFloatIsReadInTheMachinesByteOrder() {
        let float = SMC.code("flt ")!
        #expect(SMC.decode(type: float, size: 4, bytes: [0x00, 0x00, 0x0E, 0x42]) == 35.5)
        #expect(SMC.decode(type: float, size: 4, bytes: [0x00, 0x00, 0xC0, 0x7F]) == nil, "not a number")
        #expect(SMC.decode(type: float, size: 4, bytes: [0x00, 0x00]) == nil, "short")
        #expect(SMC.decode(type: float, size: 2, bytes: [0x00, 0x00]) == nil, "not a Float32")
    }

    @Test func aFixedPointValueIsBigEndianInEightBitFractions() {
        let fixed = SMC.code("sp78")!
        #expect(SMC.decode(type: fixed, size: 2, bytes: [0x23, 0x80]) == 35.5)
        #expect(SMC.decode(type: fixed, size: 2, bytes: [0xFF, 0x00]) == -1)
    }

    /// The pack's voltage as a Mac's SMC gave it while the registry said 13228 mV (dylansantwani/powerflow at
    /// 83af44c, MIT): the integers are little-endian, unlike the fixed point.
    @Test func theBatterysIntegersAreLittleEndianAndItsCurrentIsSigned() {
        let (signed, unsigned) = (SMC.code("si16")!, SMC.code("ui16")!)
        #expect(SMC.decode(type: unsigned, size: 2, bytes: [0xAB, 0x33]) == 13_227)
        #expect(SMC.decode(type: unsigned, size: 2, bytes: [0xFF, 0xFF]) == 65_535)
        #expect(SMC.decode(type: signed, size: 2, bytes: [0x24, 0xFA]) == -1500)
        #expect(SMC.decode(type: signed, size: 2, bytes: [0xDC, 0x05]) == 1500)
        #expect(SMC.decode(type: signed, size: 2, bytes: [0x24]) == nil, "short")
    }

    @Test func onlyTheSMCsOwnWordMeansAKeyIsMissing() {
        func outcome(_ status: kern_return_t, _ result: UInt8) -> String {
            var data = SMC.KeyData()
            data.result = result
            switch SMC.answer(status: status, data: data) {
            case .data: return "data"
            case .missing: return "missing"
            case .failed: return "failed"
            }
        }
        #expect(outcome(KERN_SUCCESS, 0) == "data")
        #expect(outcome(KERN_SUCCESS, 0x84) == "missing")
        #expect(outcome(KERN_SUCCESS, 0x89) == "failed" && outcome(KERN_FAILURE, 0) == "failed")
    }

    @Test func theBatterysPowerIsItsVoltageTimesItsSignedCurrent() throws {
        let smc = FakeSMC()
        let reader = try #require(SMCReader(open: { smc }))
        reader.startRound()
        let pack = try #require(reader.batteryPack())
        #expect(pack.volts == 13.227 && pack.amps == -1.5)
        #expect(abs(pack.watts - -19.8405) < 0.0001)
        #expect(reader.adapterPower() == 35.5)
        smc.values["B0AC"] = nil
        #expect(try #require(SMCReader(open: { smc })).batteryPack() == nil, "no current, no power")
    }

    /// The USB-C rails, `DnJV` in volts and `DnJI` in amps, `flt ` each as the SMC answers them. No rail key answering
    /// is what lets the battery's own `PowerOutDetails` stand in; answering and idling is not.
    @Test func thePortRailsAreVoltsTimesAmpsPerChannel() throws {
        let smc = FakeSMC()
        func rails() throws -> [PortOutput]? { try #require(SMCReader(open: { smc })).portOutputs() }
        #expect(try rails() == nil, "no Dn keys: no rails")

        smc.values["D1JV"] = ("flt ", [0x00, 0x00, 0xA0, 0x40])
        smc.values["D1JI"] = ("flt ", [0x66, 0x66, 0xE6, 0x3F])
        let one = try #require(try rails())
        #expect(one.map(\.channel) == [1] && abs(one[0].watts - 9) < 0.001, "5.0 V × 1.8 A")

        smc.values["D2JV"] = ("flt ", [0x00, 0x00, 0xA0, 0x40])
        smc.values["D2JI"] = ("flt ", [0, 0, 0, 0])
        smc.values["D3JV"] = ("flt ", [0xA0, 0x1A, 0xA7, 0x40])
        smc.values["D3JI"] = ("flt ", [0x04, 0x56, 0x4E, 0x3F])
        let three = try #require(try rails())
        #expect(three.map(\.channel) == [1, 3], "D2 idles and D4 is absent")
        #expect(abs(three[1].watts - 4.21) < 0.01, "5.222 V × 0.806 A")

        smc.values = ["D1JV": ("flt ", [0, 0, 0, 0]), "D1JI": ("flt ", [0, 0, 0, 0])]
        #expect(try #require(try rails()).isEmpty, "answered and idle: no fallback")
    }

    @Test func theBacklightIsTheFirstKeyThatSaysMoreThanNothing() throws {
        let smc = FakeSMC()
        let reader = try #require(SMCReader(open: { smc }))
        #expect(reader.displayPower() == nil && reader.chipPower() == nil)
        smc.values["PDBR"] = ("flt ", [0, 0, 0, 0])
        smc.values["PBLR"] = ("flt ", [0x00, 0x00, 0xC0, 0x40])
        smc.values["PSVR"] = ("flt ", [0x00, 0x00, 0x90, 0x41])
        let other = try #require(SMCReader(open: { smc }))
        #expect(other.displayPower() == 6 && other.chipPower() == 18)
        #expect(reader.displayPower() == nil, "a key the Mac doesn't have is not asked for twice")
    }

    @Test func aKeyThatFailedOnceIsAskedForAgainAndAMissingOneIsNot() throws {
        let smc = FakeSMC()
        let reader = try #require(SMCReader(open: { smc }))
        smc.isDown = true
        #expect(reader.read("PDTR") == nil)
        smc.isDown = false
        #expect(reader.read("PDTR") == 35.5, "the failure was not taken for a missing key")
        #expect(reader.read("Tg0U") == nil && reader.read("Tg0U") == nil)
        #expect(smc.asked["Tg0U"] == 1)
    }

    @Test func aConnectionThatStopsAnsweringIsOpenedAgain() throws {
        let (first, second) = (FakeSMC(), FakeSMC())
        var opened = 0
        let reader = try #require(
            SMCReader(open: {
                opened += 1
                return opened == 1 ? first : second
            }))
        func round() -> Double? {
            reader.startRound()
            return reader.read("PDTR")
        }
        #expect(round() == 35.5)
        first.isDown = true
        for _ in 0..<SMCReader.patience { #expect(round() == nil) }
        #expect(opened == 1, "a few rounds can fail")
        #expect(round() == 35.5 && opened == 2)
        #expect(round() == 35.5 && opened == 2, "it stays with the new one")
    }

    @Test func aRoundWithAnyAnswerKeepsTheConnection() throws {
        let smc = FakeSMC()
        var opened = 0
        let reader = try #require(
            SMCReader(open: {
                opened += 1
                return smc
            }))
        for _ in 0..<10 {
            reader.startRound()
            smc.isDown = true
            #expect(reader.read("PDTR") == nil)
            smc.isDown = false
            #expect(reader.read("B0AV") == 13_227)
        }
        #expect(opened == 1)
        #expect(SMCReader(open: { nil }) == nil, "no SMC, no reader")
    }

    @Test func otherTypesAreIgnored() {
        #expect(SMC.decode(type: SMC.code("ui8 ")!, size: 1, bytes: [7]) == nil)
        #expect(SMC.decode(type: SMC.code("ch8*")!, size: 4, bytes: [1, 2, 3, 4]) == nil)
    }

    @Test func onlyReadingsThatCanBeATemperatureAreAveraged() {
        #expect(SMC.average([34, 36]) == 35)
        #expect(SMC.average([34, 0, 36, 900, -5]) == 35, "a sleeping or broken sensor is left out")
        #expect(SMC.average([0.5, 151]) == nil && SMC.average([]) == nil)
        #expect(SMC.average([1, 150]) == 75.5)
    }

    @Test func theGPUKeysAreFourCharactersEachAndListedOnce() {
        #expect(Set(SMC.gpuKeys).count == SMC.gpuKeys.count)
        #expect(SMC.gpuKeys.allSatisfy { SMC.code($0) != nil } && SMC.code(SMC.batteryKey) != nil)
        // The keys read here on an M5, and one from each earlier generation.
        for key in ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g", "Tg05", "Tf14", "Tg0G"] {
            #expect(SMC.gpuKeys.contains(key))
        }
    }

    @Test func theSMCsGPUWinsAndItsBatteryOnlyStandsIn() {
        var named = Temperatures(from: [
            (name: "GPU MTR Temp Sensor", value: 50), (name: "gas gauge battery", value: 30),
        ])
        named.apply(smcGPU: 35, smcBattery: 33)
        #expect(named.gpu == 35 && named.battery == 30)
        var bare = Temperatures(from: [(name: "PMU tdie1", value: 40)])
        #expect(bare.gpu == nil && bare.battery == nil)
        bare.apply(smcGPU: nil, smcBattery: 33)
        #expect(bare.gpu == nil && bare.battery == 33)
        bare.apply(smcGPU: 36, smcBattery: nil)
        #expect(bare.gpu == 36 && bare.battery == 33)
    }
}

/// An SMC with the three power keys, that can stop answering.
private final class FakeSMC: SMCConnection {
    var values: [String: (type: String, bytes: [UInt8])] = [
        "PDTR": ("flt ", [0x00, 0x00, 0x0E, 0x42]),
        "B0AV": ("ui16", [0xAB, 0x33]),
        "B0AC": ("si16", [0x24, 0xFA]),
    ]
    var isDown = false
    /// How often each key's size and type were asked for.
    private(set) var asked: [String: Int] = [:]

    func call(_ request: SMC.KeyData) -> SMC.Answer {
        guard !isDown else { return .failed }
        let shifts: [UInt32] = [24, 16, 8, 0]
        let name = String(decoding: shifts.map { UInt8(truncatingIfNeeded: request.key >> $0) }, as: UTF8.self)
        if request.command == SMC.readKeyInfo { asked[name, default: 0] += 1 }
        guard let value = values[name], let type = SMC.code(value.type) else { return .missing }
        var answer = SMC.KeyData()
        answer.keyInfo.dataSize = UInt32(value.bytes.count)
        answer.keyInfo.dataType = type
        if request.command == SMC.readBytes {
            withUnsafeMutableBytes(of: &answer.bytes) { $0.copyBytes(from: value.bytes) }
        }
        return .data(answer)
    }
}
