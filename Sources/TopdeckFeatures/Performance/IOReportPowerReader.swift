// SPDX-License-Identifier: MIT
// Adapted from macmon (https://github.com/vladkens/macmon) at ee660bb486d97f2b7a7a304a827223ebbc4a0227, MIT.
// Copyright (c) 2024 vladkens; changed for Topdeck.
// The IOReport subscription and AppleCLPC report descriptors come from there; changed for Swift,
// for Topdeck's known-chip table and fail-soft behaviour. See THIRD_PARTY_NOTICES.md.
import CoreFoundation
import Foundation
import IOKit

/// What the AppleCLPC energy counters read, in watts. A nil is a counter that did not answer, stayed still
/// or reset; it is not shown and its share is left in Other.
struct IOReportPowerParts: Equatable, Sendable {
    var cpu: Double?
    var gpu: Double?
    var memory: Double?
    var neuralEngine: Double?
}

/// The energy-counter differences between samples. Kept apart from IOReport so its behaviour can be tested
/// without opening the private library.
struct IOReportPowerTracker {
    static let cpu = "CPU Energy"
    static let gpu = "GPU Energy"
    static let memory = "DRAM"
    static let neuralEngine = "ANE"

    private var previous: [String: Int64]?
    private var previousAt: Date?

    /// The watts for each counter that advanced. A counter that stayed still is left out rather than shown as
    /// zero: a frozen counter and a part that really uses no power cannot be told apart here, and neither is
    /// useful in the split. A counter that went backwards reset; it starts again from the next sample.
    mutating func update(_ current: [String: Int64], at: Date) -> [String: Double] {
        defer {
            previous = current
            previousAt = at
        }
        guard let previous, let previousAt else { return [:] }
        let seconds = at.timeIntervalSince(previousAt)
        guard seconds > 0, seconds < 10 else { return [:] }

        var result: [String: Double] = [:]
        for name in [Self.cpu, Self.gpu, Self.memory, Self.neuralEngine] {
            guard let before = previous[name], let after = current[name], after > before else { continue }
            guard let watts = Self.watts(before: before, after: after, seconds: seconds) else { continue }
            result[name] = watts
        }
        return result
    }

    /// The watts in one energy-counter difference. A counter that went backwards reset and has no reading until
    /// the next sample.
    static func watts(before: Int64, after: Int64, seconds: TimeInterval) -> Double? {
        guard before >= 0, after >= before, seconds > 0, seconds < 10 else { return nil }
        let energy = after - before
        let value = Double(energy) / seconds / 1_000_000_000
        return value.isFinite ? value : nil
    }
}

/// Reads the Mac's own CPU, GPU, memory and Neural Engine energy from IOReport. The private library
/// is loaded dynamically: when it or one of the calls is missing, this reader is nil and the rest of
/// Topdeck keeps working. It subscribes only to report IDs for a known chip and OS.
final class IOReportPowerReader: @unchecked Sendable {
    /// The AppleCLPC driver and macOS 27 report IDs verified for it. The IDs changed from macOS 26;
    /// guessing them on another chip or OS could read an unrelated counter.
    private struct KnownChip {
        let bundle: String
        let cpu: UInt64
        let gpu: UInt64
        let neuralEngine: UInt64
        let memory: UInt64
    }

    private static let knownChips: [KnownChip] = [
        KnownChip(
            bundle: "com.apple.driver.AppleT8142CLPC",
            cpu: 0x0000_0010_4370_8744,
            gpu: 0x0000_0019_6a01_0933,
            neuralEngine: 0x0000_0018_bc5e_fdf0,
            memory: 0x0000_001a_e136_33aa)
    ]

    private let subscription: UnsafeRawPointer
    private let subscribed: CFDictionary
    private var tracker = IOReportPowerTracker()

    init?() {
        guard let driver = Self.activeDriver(), let chip = Self.knownChips.first(where: { $0.bundle == driver.bundle }),
            let api = IOReportAPI.available
        else { return nil }

        let reports = [
            (id: chip.cpu, name: IOReportPowerTracker.cpu),
            (id: chip.gpu, name: IOReportPowerTracker.gpu),
            (id: chip.neuralEngine, name: IOReportPowerTracker.neuralEngine),
            (id: chip.memory, name: IOReportPowerTracker.memory),
        ]
        let channels = NSMutableArray()
        for report in reports {
            channels.add(Self.channelDescription(driver: driver.id, id: report.id, name: report.name))
        }
        let definitions = NSMutableDictionary()
        definitions["IOReportChannels"] = channels

        var subscribed: CFDictionary?
        guard
            let subscription = api.createSubscription(
                nil, definitions as CFDictionary, &subscribed, 0, nil), let subscribed
        else { return nil }
        self.subscription = subscription
        // The call returns the channel dictionary retained. Keep our own reference for the subscription's life.
        self.subscribed = subscribed
    }

    deinit {
        Unmanaged<AnyObject>.fromOpaque(subscription).release()
    }

    /// The current power of each counter that answered and advanced.
    func read() -> IOReportPowerParts? {
        guard let api = IOReportAPI.available else { return nil }
        let now = Date()
        guard let sample = api.createSamples(subscription, channelDictionary, nil)?.takeRetainedValue() else {
            return nil
        }
        let values = tracker.update(Self.values(in: sample, api: api), at: now)
        guard !values.isEmpty else { return nil }
        return IOReportPowerParts(
            cpu: values[IOReportPowerTracker.cpu], gpu: values[IOReportPowerTracker.gpu],
            memory: values[IOReportPowerTracker.memory], neuralEngine: values[IOReportPowerTracker.neuralEngine])
    }

    /// The channel dictionary IOReport gave back after accepting the subscription.
    private var channelDictionary: CFDictionary {
        subscribed
    }

    private static func activeDriver() -> (id: UInt64, bundle: String)? {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else { return nil }
        guard let matching = IOServiceMatching("AppleCLPC") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { return nil }
        guard
            let property = IORegistryEntryCreateCFProperty(
                service, "CFBundleIdentifier" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue(), let bundle = property as? String
        else { return nil }
        return (id, bundle)
    }

    /// IOReport's description for one hidden AppleCLPC energy counter.
    private static func channelDescription(driver: UInt64, id: UInt64, name: String) -> CFDictionary {
        // IOReportChannelType: simple integer, power category, one element. The unit is nJ.
        let type: Int64 = 1 | (2 << 16) | (1 << 32)
        let unit: Int64 = (3 << 56) | (118 << 32)
        let legend = NSMutableArray()
        legend.add(NSNumber(value: Int64(bitPattern: id)))
        legend.add(NSNumber(value: type))
        legend.add(name)
        let info = NSMutableDictionary()
        info["IOReportChannelUnit"] = NSNumber(value: unit)
        let description = NSMutableDictionary()
        description["DriverID"] = NSNumber(value: Int64(bitPattern: driver))
        description["DriverName"] = "AppleCLPC"
        description["IOReportGroupName"] = "CLPC"
        description["IOReportSubGroupName"] = "Energy Counters"
        description["IOReportChannelInfo"] = info
        description["LegendChannel"] = legend
        return description as CFDictionary
    }

    private static func values(in sample: CFDictionary, api: IOReportAPI) -> [String: Int64] {
        guard let items = (sample as NSDictionary)["IOReportChannels"] as? NSArray else { return [:] }
        var values: [String: Int64] = [:]
        for case let item as NSDictionary in items {
            guard let pointer = api.channelName(item) else { continue }
            let name = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
            values[name] = api.integerValue(item, 0)
        }
        return values
    }
}

/// The private IOReport calls, loaded only when they are all present.
private struct IOReportAPI {
    typealias CreateSubscription =
        @convention(c) (
            CFTypeRef?, CFDictionary, UnsafeMutablePointer<CFDictionary?>, UInt64, CFTypeRef?
        ) -> UnsafeRawPointer?
    typealias CreateSamples =
        @convention(c) (
            UnsafeRawPointer?, CFDictionary, CFTypeRef?
        ) -> Unmanaged<CFDictionary>?
    typealias ChannelName = @convention(c) (CFDictionary) -> UnsafeRawPointer?
    typealias IntegerValue = @convention(c) (CFDictionary, Int32) -> Int64

    let createSubscription: CreateSubscription
    let createSamples: CreateSamples
    let channelName: ChannelName
    let integerValue: IntegerValue

    nonisolated(unsafe) static let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY)

    static var available: IOReportAPI? {
        guard let handle,
            let createSubscription: CreateSubscription = symbol(handle, "IOReportCreateSubscription"),
            let createSamples: CreateSamples = symbol(handle, "IOReportCreateSamples"),
            let channelName: ChannelName = symbol(handle, "IOReportChannelGetChannelName"),
            let integerValue: IntegerValue = symbol(handle, "IOReportSimpleGetIntegerValue")
        else { return nil }
        return IOReportAPI(
            createSubscription: createSubscription, createSamples: createSamples, channelName: channelName,
            integerValue: integerValue)
    }

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String) -> T? {
        guard let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}
