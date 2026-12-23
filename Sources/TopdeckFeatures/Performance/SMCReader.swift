// SPDX-License-Identifier: MIT
import Foundation
import IOKit

/// What the SMC's user client is asked and answers, and how its values are read. No system calls, so it can be
/// tested. `SMCReader` makes the calls.
enum SMC {
    /// The classic `SMCKeyData`, 80 bytes. Swift lays a struct out without the padding C puts after a short
    /// tail, so `KeyInfo` spells its own: it is 12 bytes here as it is in C.
    struct KeyData {
        struct Version {
            var major: UInt8 = 0
            var minor: UInt8 = 0
            var build: UInt8 = 0
            var reserved: UInt8 = 0
            var release: UInt16 = 0
        }

        struct PLimit {
            var version: UInt16 = 0
            var length: UInt16 = 0
            var cpu: UInt32 = 0
            var gpu: UInt32 = 0
            var memory: UInt32 = 0
        }

        struct KeyInfo {
            var dataSize: UInt32 = 0
            var dataType: UInt32 = 0
            var dataAttributes: UInt8 = 0
            var padding: (UInt8, UInt8, UInt8) = (0, 0, 0)
        }

        typealias Bytes = (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8
        )

        var key: UInt32 = 0
        var version = Version()
        var limit = PLimit()
        var keyInfo = KeyInfo()
        var result: UInt8 = 0
        var status: UInt8 = 0
        var command: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
    }

    /// The `command` of a request.
    static let readBytes: UInt8 = 5
    static let readKeyInfo: UInt8 = 9

    /// A four character code as the SMC packs it, the first character in the top byte; nil unless it is four
    /// ASCII characters.
    static func code(_ name: String) -> UInt32? {
        let bytes = Array(name.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ $0 < 128 }) else { return nil }
        return bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// What a call came to.
    enum Answer {
        case data(KeyData)
        /// The SMC says this Mac has no such key.
        case missing
        /// The call didn't go through, or the SMC refused it: it may well answer the next time.
        case failed
    }

    /// The `result` of a request for a key this Mac does not have.
    static let keyNotFound: UInt8 = 0x84

    /// Reads a call's outcome: IOKit's status, then the SMC's own `result`.
    static func answer(status: kern_return_t, data: KeyData) -> Answer {
        guard status == KERN_SUCCESS else { return .failed }
        switch data.result {
        case 0: return .data(data)
        case keyNotFound: return .missing
        default: return .failed
        }
    }

    /// A key's value as a number: `flt ` (a Float32 in the machine's byte order), `sp78` (a signed 8.8 fixed
    /// point, big-endian), or `si16` and `ui16` (little-endian on Apple silicon, unlike `sp78`). Any other type
    /// is ignored.
    static func decode(type: UInt32, size: UInt32, bytes: [UInt8]) -> Double? {
        guard bytes.count >= Int(size) else { return nil }
        switch (type, size) {
        case (code("flt ")!, 4):
            let value = Float(
                bitPattern: UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
            return value.isFinite ? Double(value) : nil
        case (code("sp78")!, 2):
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256
        case (code("si16")!, 2):
            return Double(Int16(bitPattern: UInt16(bytes[0]) | UInt16(bytes[1]) << 8))
        case (code("ui16")!, 2):
            return Double(UInt16(bytes[0]) | UInt16(bytes[1]) << 8)
        default:
            return nil
        }
    }

    /// The GPU's temperature sensors across Apple silicon generations, as the Stats project (exelban/stats,
    /// MIT) lists them. A Mac answers only to its own, so the list needs no chip detection. M1, M2, M3, M4, M5;
    /// a key two generations share is listed once.
    static let gpuKeys = [
        "Tg05", "Tg0D", "Tg0L", "Tg0T",
        "Tg0f", "Tg0j",
        "Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A",
        "Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K", "Tg0d", "Tg0e", "Tg0k",
        "Tg0U", "Tg0X", "Tg0g", "Tg1Y", "Tg1c", "Tg1g",
    ]

    /// The battery's sensor, for a Mac whose registry does not name one.
    static let batteryKey = "TB0T"

    /// The power coming in from the adapter, in watts.
    static let adapterPowerKey = "PDTR"
    /// The battery pack's voltage in millivolts, and its current in milliamps, positive while it charges.
    static let packVoltageKey = "B0AV"
    static let packCurrentKey = "B0AC"
    /// The power into the chip's own regulator, and the display backlight's across Apple silicon generations: M5,
    /// earlier MacBook Pros, M4. Key names as macpow (k06a/macpow, MIT) lists them.
    static let chipPowerKey = "PSVR"
    static let displayPowerKeys = ["PBwo", "PDBR", "PBLR"]
    /// The accessory rails on the USB-C ports, `DnJV` in volts and `DnJI` in amps for channel n = 1...4: both are
    /// `flt `. An M5 MacBook Pro answers D1–D3 (D4 is absent) and reads 0 with nothing attached; key names as
    /// lingyired/status-trio lists them.
    static let portChannels = 1...4
    static func portVoltageKey(_ channel: Int) -> String { "D\(channel)JV" }
    static func portCurrentKey(_ channel: Int) -> String { "D\(channel)JI" }

    /// The mean of the readings that can be a temperature, 1 to 150°: a sleeping sensor reads 0 and a broken one
    /// something absurd.
    static func average(_ degrees: [Double]) -> Double? {
        let sane = degrees.filter { $0 >= 1 && $0 <= 150 }
        return sane.isEmpty ? nil : sane.reduce(0, +) / Double(sane.count)
    }
}

/// Something that answers the SMC's requests. The reader takes it as a parameter so its recovery can be tested.
protocol SMCConnection: AnyObject {
    func call(_ request: SMC.KeyData) -> SMC.Answer
}

/// The SMC's user client (`AppleSMC`), through IOKit's `IOConnectCallStructMethod`: private, but needing no root
/// and no entitlement outside the sandbox.
final class SMCUserClient: SMCConnection {
    /// The user client's one method.
    private static let selector: UInt32 = 2

    private let connection: io_connect_t

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        self.connection = connection
    }

    deinit { IOServiceClose(connection) }

    func call(_ request: SMC.KeyData) -> SMC.Answer {
        var request = request
        var answer = SMC.KeyData()
        var size = MemoryLayout<SMC.KeyData>.stride
        let status = IOConnectCallStructMethod(
            connection, Self.selector, &request, MemoryLayout<SMC.KeyData>.stride, &answer, &size)
        return SMC.answer(status: status, data: answer)
    }
}

/// Reads keys from the SMC. Only reads; nothing is ever written. If the service can't be opened `init` returns
/// nil, and the temperatures come from the sensors alone. Touched only from the Performance queue.
final class SMCReader: @unchecked Sendable {
    /// Rounds in a row without a single answer before the connection is opened again.
    static let patience = 3

    private let open: () -> (any SMCConnection)?
    private var connection: any SMCConnection
    /// Each key's size and type, asked once; a size of 0 is a key this Mac does not have.
    private var infos: [UInt32: SMC.KeyData.KeyInfo] = [:]
    /// Whether this round's calls were answered, and whether any failed.
    private var answered = false
    private var failed = false
    private var silentRounds = 0

    init?(open: @escaping () -> (any SMCConnection)? = { SMCUserClient() }) {
        guard let connection = open() else { return nil }
        self.open = open
        self.connection = connection
    }

    /// Starts a round of reads, once a second. After a few rounds that got no answer at all, as can happen when
    /// the Mac wakes, it opens a new connection.
    func startRound() {
        silentRounds = failed && !answered ? silentRounds + 1 : 0
        (answered, failed) = (false, false)
        guard silentRounds >= Self.patience else { return }
        silentRounds = 0
        guard let fresh = open() else { return }
        connection = fresh
        infos = [:]
    }

    /// A key's number, nil when this Mac has no such key or its type is not one that is read.
    func read(_ name: String) -> Double? {
        guard let key = SMC.code(name), let info = keyInfo(key) else { return nil }
        guard info.dataSize > 0, info.dataSize <= 32 else { return nil }
        var request = SMC.KeyData()
        request.key = key
        request.keyInfo.dataSize = info.dataSize
        request.command = SMC.readBytes
        guard case .data(let answer) = call(request) else { return nil }
        let bytes = withUnsafeBytes(of: answer.bytes) { Array($0) }
        return SMC.decode(type: info.dataType, size: info.dataSize, bytes: bytes)
    }

    /// The GPU's temperature, averaged over the sensors this Mac answers for.
    func gpuTemperature() -> Double? { SMC.average(SMC.gpuKeys.compactMap(read)) }

    func batteryTemperature() -> Double? { SMC.average(read(SMC.batteryKey).map { [$0] } ?? []) }

    /// Watts coming in from the adapter.
    func adapterPower() -> Double? { read(SMC.adapterPowerKey) }

    /// Watts the chip draws.
    func chipPower() -> Double? { read(SMC.chipPowerKey) }

    /// Watts the display's backlight draws, from the first key that says more than nothing: some Macs have one
    /// that always reads 0.
    func displayPower() -> Double? {
        for key in SMC.displayPowerKeys {
            if let watts = read(key), watts > 0 { return watts }
        }
        return nil
    }

    /// The battery's voltage and current.
    func batteryPack() -> BatteryPack? {
        BatteryPack(millivolts: read(SMC.packVoltageKey), milliamps: read(SMC.packCurrentKey))
    }

    /// Watts each USB-C port gives the device on it: `DnJV` × `DnJI` for channel n = 1...4. Nil when none of those
    /// keys answer, as on a Mac that has no rails, so that the battery's own `PowerOutDetails` stands in; empty
    /// when they answer and every port idles. A channel whose two keys do not both answer, or whose product
    /// cannot be one port's output, is left out.
    func portOutputs() -> [PortOutput]? {
        var answered = false
        var outputs: [PortOutput] = []
        for channel in SMC.portChannels {
            let volts = read(SMC.portVoltageKey(channel))
            let amps = read(SMC.portCurrentKey(channel))
            if volts != nil || amps != nil { answered = true }
            if let output = PortOutput(channel: channel, volts: volts, amps: amps) { outputs.append(output) }
        }
        return answered ? outputs : nil
    }

    /// The key's size and type. That the Mac has no such key is remembered; a call that failed is not, so the key
    /// is asked for again.
    private func keyInfo(_ key: UInt32) -> SMC.KeyData.KeyInfo? {
        if let known = infos[key] { return known }
        var request = SMC.KeyData()
        request.key = key
        request.command = SMC.readKeyInfo
        switch call(request) {
        case .data(let answer): infos[key] = answer.keyInfo
        case .missing: infos[key] = SMC.KeyData.KeyInfo()
        case .failed: return nil
        }
        return infos[key]
    }

    private func call(_ request: SMC.KeyData) -> SMC.Answer {
        let answer = connection.call(request)
        if case .failed = answer { failed = true } else { answered = true }
        return answer
    }
}
