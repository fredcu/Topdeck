// SPDX-License-Identifier: MIT
import Foundation
import Testing
import TopdeckCore
import TopdeckFeatures

@testable import TopdeckUsage

/// Turning a test's refresh into a gate the test can hold open or closed.
@MainActor
final class HistoryGate {
    private(set) var waiting = false
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?

    func arm() { armed = true }

    func waitIfArmed() async {
        guard armed else { return }
        waiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        armed = false
        continuation?.resume()
        continuation = nil
    }
}

/// A clock a test can move, read from a `@Sendable` closure.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ date: Date) { value = date }

    var now: Date { lock.withLock { value } }
    func set(_ date: Date) { lock.withLock { value = date } }
}

/// A provider whose refresh waits on `gate` when it is armed, so a test can turn the provider off
/// while its refresh is still running.
@MainActor
final class GatedRuntime: ProviderRuntime {
    let provider: Provider
    var result: ProviderSnapshot
    let gate: HistoryGate

    init(id: String, name: String, gate: HistoryGate) {
        provider = Provider(id: id, displayName: name, icon: .providerMark(id))
        self.gate = gate
        result = ProviderSnapshot(providerID: id, displayName: name, lines: [])
    }

    var widgetDescriptors: [WidgetDescriptor] { [] }

    func refresh() async -> ProviderSnapshot {
        await gate.waitIfArmed()
        return result
    }

    func hasLocalCredentials() async -> Bool { true }
}

/// Finished days saved after a good refresh outlive the tool's logs: All, 7 Days, 30 Days, the daily
/// bars and Per day keep counting them, merged with the fresh scan and counted once.
@MainActor
struct UsageHistoryTests {
    private let defaults = UserDefaults(suiteName: "UsageHistoryTests.\(UUID().uuidString)")!
    private let directory = FileManager.default.temporaryDirectory.appending(path: "usage-history-\(UUID().uuidString)")

    private var cache: URL { directory.appending(path: "usage-cache.json") }
    private var history: URL { directory.appending(path: "usage-history.json") }

    /// Noon today in the local calendar, so `day(0)` is today wherever the tests run.
    nonisolated static let now: Date = {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .hour, value: 12, to: start) ?? start
    }()

    private func day(_ offset: Int, from now: Date = UsageHistoryTests.now) -> String {
        DailyUsageAccumulator.dayKey(from: Calendar.current.date(byAdding: .day, value: offset, to: now)!)
    }

    private func snapshot(
        _ id: String, _ days: [(String, Int, Double?)], at date: Date = UsageHistoryTests.now
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id, displayName: id.capitalized, lines: [], refreshedAt: date,
            usageHistory: days.isEmpty
                ? nil
                : ProviderUsageHistory(
                    series: DailyUsageSeries(
                        daily: days.map { DailyUsageEntry(date: $0.0, totalTokens: $0.1, costUSD: $0.2) })))
    }

    private func makeUsage(
        claude: FakeRuntime, now: @escaping @Sendable () -> Date = { UsageHistoryTests.now }
    ) -> UsageFeature {
        UsageFeature(defaults: defaults, cacheURL: cache, historyURL: history, runtimes: { [claude] }, now: now)
    }

    private func savedDays(_ id: String) -> [String: UsageHistoryStore.Day] {
        guard case .saved(let file) = UsageHistoryStore.read(history) else { return [:] }
        return file.providers[id]?.days ?? [:]
    }

    private func entry(_ day: String, _ tokens: Int, _ cost: Double?) -> DailyUsageEntry {
        DailyUsageEntry(date: day, totalTokens: tokens, costUSD: cost)
    }

    @Test func finishedDaysOutliveTheLogsTheyCameFrom() async {
        let claude = FakeRuntime(id: "claude", name: "Claude", used: 0)
        claude.result = snapshot(
            "claude",
            [
                (day(-40), 400, 2), (day(-3), 300, 1.5), (day(-1), 100, 0.5), (day(0), 40, 0.25),
            ])
        let usage = makeUsage(claude: claude)
        usage.setEnabled("claude", true)
        #expect(await eventually { usage.snapshots["claude"]?.usageHistory != nil })
        #expect(
            savedDays("claude") == [
                day(-40): .init(tokens: 400, costUSD: 2),
                day(-3): .init(tokens: 300, costUSD: 1.5),
                day(-1): .init(tokens: 100, costUSD: 0.5),
            ], "each finished day is saved; today is not")

        // The tool deletes its logs: the next scan has only today.
        claude.result = snapshot("claude", [(day(0), 40, 0.25)])
        await usage.refresh("claude", force: true)

        func tool(_ period: UsagePeriod) -> ToolUsage? {
            usage.period = period
            return usage.toolUsage(now: Self.now).first { $0.id == "claude" }
        }
        #expect(tool(.today)?.tokens == 40)
        #expect(tool(.week)?.tokens == 440, "7 Days: yesterday and 3 days ago from the saved days, today live")
        #expect(tool(.month)?.tokens == 440, "30 Days")
        #expect(tool(.all)?.tokens == 840, "All: also the day 40 days back, now only in the history file")
        #expect(tool(.all)?.cost == 4.25)

        let spend = usage.dailySpend(now: Self.now)
        #expect(spend.last?.tokens == 40 && spend.last?.cost == 0.25, "today's bar is the scan's")
        #expect(spend[spend.count - 2].tokens == 100, "yesterday's bar comes from the saved day")
        usage.period = .all
        #expect(usage.periodDays(now: Self.now) == 41, "Per day averages over All's 41 days, saved days included")
    }

    @Test func savedDaysSurviveARelaunchWithoutAnyLogs() async {
        let claude = FakeRuntime(id: "claude", name: "Claude", used: 0)
        claude.result = snapshot("claude", [(day(-2), 200, 2), (day(-1), 100, 1), (day(0), 10, 0.1)])
        let usage = makeUsage(claude: claude)
        usage.setEnabled("claude", true)
        #expect(await eventually { usage.snapshots["claude"]?.usageHistory != nil })

        let relaunched = makeUsage(claude: FakeRuntime(id: "claude", name: "Claude", used: 0))
        #expect(relaunched.toolUsage(now: Self.now).first?.tokens == 310, "the cached result carries them at once")

        let logsGone = FakeRuntime(id: "claude", name: "Claude", used: 0)
        logsGone.result = snapshot("claude", [])
        let fresh = makeUsage(claude: logsGone)
        await fresh.refresh("claude", force: true)
        #expect(fresh.toolUsage(now: Self.now).first?.tokens == 300, "with the logs gone only the saved days remain")
    }

    @Test func aRecomputedDayReplacesTheOlderWrongOneWhileTheLogsExist() async {
        let claude = FakeRuntime(id: "claude", name: "Claude", used: 0)
        claude.result = snapshot("claude", [(day(-1), 100, 1)])
        let usage = makeUsage(claude: claude)
        usage.setEnabled("claude", true)
        #expect(await eventually { usage.snapshots["claude"]?.usageHistory != nil })
        #expect(savedDays("claude")[day(-1)] == .init(tokens: 100, costUSD: 1))

        // A fix re-prices the day: same tokens, new cost. Equal tokens replace too, Forge's rule.
        claude.result = snapshot("claude", [(day(-1), 100, 2.5)])
        await usage.refresh("claude", force: true)
        #expect(savedDays("claude")[day(-1)] == .init(tokens: 100, costUSD: 2.5))
        #expect(usage.toolUsage(now: Self.now).first?.tokens == 100, "counted once, never summed with the scan")
        #expect(usage.toolUsage(now: Self.now).first?.cost == 2.5, "the recomputed figure is what counts")

        // More tokens now read for the day replace it too.
        claude.result = snapshot("claude", [(day(-1), 140, 3)])
        await usage.refresh("claude", force: true)
        #expect(savedDays("claude")[day(-1)] == .init(tokens: 140, costUSD: 3))

        // Fewer tokens mean part of the logs is gone: the saved day stays, and the two never add up.
        claude.result = snapshot("claude", [(day(-1), 60, 1.5)])
        await usage.refresh("claude", force: true)
        #expect(savedDays("claude")[day(-1)] == .init(tokens: 140, costUSD: 3))
        #expect(usage.toolUsage(now: Self.now).first?.tokens == 140)
    }

    @Test func aDayAtMidnightIsSavedOnceItIsFinished() async {
        let midnight = Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: 23, hour: 0, minute: 0, second: 0))!
        let before = day(0, from: midnight.addingTimeInterval(-1))  // 2026-12-22, still today
        let earlier = day(-1, from: midnight.addingTimeInterval(-1))  // 2026-12-21
        let after = day(0, from: midnight)  // 2026-12-23, the new today
        let clock = TestClock(midnight.addingTimeInterval(-1))
        let claude = FakeRuntime(id: "claude", name: "Claude", used: 0)
        claude.result = snapshot("claude", [(earlier, 90, 1), (before, 30, 0.5)], at: clock.now)
        let usage = makeUsage(claude: claude, now: { clock.now })
        usage.setEnabled("claude", true)
        #expect(await eventually { usage.snapshots["claude"]?.usageHistory != nil })
        #expect(savedDays("claude") == [earlier: .init(tokens: 90, costUSD: 1)], "the 22nd is still today: not saved")
        #expect(usage.toolUsage(now: clock.now).first?.tokens == 120)

        // Midnight: the 22nd is finished and saved; the 23rd is today, live only.
        clock.set(midnight)
        claude.result = snapshot("claude", [(before, 30, 0.5), (after, 5, 0.1)], at: clock.now)
        await usage.refresh("claude", force: true)
        #expect(
            savedDays("claude") == [earlier: .init(tokens: 90, costUSD: 1), before: .init(tokens: 30, costUSD: 0.5)])
        #expect(usage.toolUsage(now: clock.now).first?.tokens == 125, "each of the three days once")

        // Five minutes later the 22nd is in both the saved days and the scan, and counts once.
        clock.set(midnight.addingTimeInterval(300))
        claude.result = snapshot("claude", [(before, 30, 0.5), (after, 8, 0.1)], at: clock.now)
        await usage.refresh("claude", force: true)
        #expect(savedDays("claude")[before] == .init(tokens: 30, costUSD: 0.5))
        #expect(usage.toolUsage(now: clock.now).first?.tokens == 128, "90 + 30 + 8, the 22nd counted once")
    }

    @Test func anUnreadableHistoryFileNeverBlocksUsageAndIsKept() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = Data("{ not usage history".utf8)
        try corrupt.write(to: history)

        let claude = FakeRuntime(id: "claude", name: "Claude", used: 0)
        claude.result = snapshot("claude", [(day(-1), 100, 1), (day(0), 10, 0.1)])
        let usage = makeUsage(claude: claude)
        usage.setEnabled("claude", true)
        #expect(await eventually { usage.snapshots["claude"]?.usageHistory != nil })
        #expect(usage.toolUsage(now: Self.now).first?.tokens == 110, "the fresh scan still counts")

        let aside = directory.appending(path: "usage-history.unreadable.json")
        #expect(try Data(contentsOf: aside) == corrupt, "the unreadable file is set aside, every byte kept")
        #expect(savedDays("claude")[day(-1)] == .init(tokens: 100, costUSD: 1), "and saving carries on")

        let future = directory.appending(path: "future.json")
        try Data(#"{"version":3,"providers":{}}"#.utf8).write(to: future)
        #expect(UsageHistoryStore.read(future) == .unreadable, "another version's history is not read or overwritten")
    }

    @Test func turningAProviderOffDeletesItsSavedDaysEvenDuringARefresh() async {
        let gate = HistoryGate()
        let claude = GatedRuntime(id: "claude", name: "Claude", gate: gate)
        claude.result = snapshot("claude", [(day(-1), 100, 1), (day(0), 10, 0.1)])
        let usage = UsageFeature(
            defaults: defaults, cacheURL: cache, historyURL: history, runtimes: { [claude] }, now: { Self.now })
        usage.setEnabled("claude", true)
        #expect(await eventually { usage.snapshots["claude"] != nil })
        #expect(savedDays("claude")[day(-1)] == .init(tokens: 100, costUSD: 1))

        gate.arm()
        let refresh = Task { await usage.refresh("claude", force: true) }
        for _ in 0..<400 where !gate.waiting { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.waiting, "setup: the refresh is under way")

        usage.setEnabled("claude", false)
        #expect(savedDays("claude").isEmpty, "turning it off deletes its saved days")
        #expect(usage.snapshots["claude"] == nil)

        gate.open()
        await refresh.value
        try? await Task.sleep(for: .milliseconds(200))
        #expect(savedDays("claude").isEmpty, "the refresh that was running does not write them back")

        usage.setEnabled("claude", true)
        #expect(await eventually { !savedDays("claude").isEmpty }, "turning it on again saves them again")
    }

    /// A fix that dates usage to another day ships as a new scanner rule version: the days the scan
    /// reports take its new figures even when they are smaller, so the moved usage is counted once.
    @Test func aDayRecomputedUnderNewRulesReplacesTheOldDays() {
        let today = day(0)
        var history = UsageHistoryStore.History()
        _ = UsageHistoryStore.saveCompletedDays(
            provider: "antigravity",
            fresh: [entry("2026-12-04", 1000, 5), entry("2026-12-05", 100, 1)],
            today: today, rules: 1, timeZone: "Asia/Shanghai", into: &history)

        let fixed = [entry("2026-12-04", 300, 1.5), entry("2026-12-05", 800, 4)]
        let shown = UsageHistoryStore.merged(
            fresh: fixed, saved: history.providers["antigravity"], today: today, rules: 2, timeZone: "Asia/Shanghai")
        #expect(shown.reduce(0) { $0 + $1.totalTokens } == 1100, "the true total, not 1800")
        #expect(shown.map(\.date) == ["2026-12-05", "2026-12-04"], "each day once")

        #expect(
            UsageHistoryStore.saveCompletedDays(
                provider: "antigravity", fresh: fixed, today: today, rules: 2, timeZone: "Asia/Shanghai",
                into: &history))
        #expect(
            history.providers["antigravity"]
                == .init(
                    rules: 2, timeZone: "Asia/Shanghai",
                    days: [
                        "2026-12-04": .init(tokens: 300, costUSD: 1.5), "2026-12-05": .init(tokens: 800, costUSD: 4),
                    ]))

        // A day the scan no longer reports is kept, under the new rules too.
        _ = UsageHistoryStore.saveCompletedDays(
            provider: "antigravity", fresh: [entry("2026-12-04", 300, 1.5)], today: today, rules: 2,
            timeZone: "Asia/Shanghai", into: &history)
        #expect(history.providers["antigravity"]?.days["2026-12-05"] == .init(tokens: 800, costUSD: 4))

        // With the new rules recorded, fewer tokens again mean logs gone: the saved day stays.
        _ = UsageHistoryStore.saveCompletedDays(
            provider: "antigravity", fresh: [entry("2026-12-04", 200, 1)], today: today, rules: 2,
            timeZone: "Asia/Shanghai", into: &history)
        #expect(history.providers["antigravity"]?.days["2026-12-04"] == .init(tokens: 300, costUSD: 1.5))
    }

    /// The same logs regrouped under another time zone's days replace the old days instead of adding to them.
    @Test func aTimeZoneChangeDoesNotCountUsageTwice() {
        let today = day(0)
        var history = UsageHistoryStore.History()
        _ = UsageHistoryStore.saveCompletedDays(
            provider: "claude", fresh: [entry("2026-12-04", 1000, 5), entry("2026-12-05", 100, 1)],
            today: today, rules: 1, timeZone: "Asia/Shanghai", into: &history)

        let regrouped = [entry("2026-12-04", 300, 1.5), entry("2026-12-05", 800, 4)]
        let shown = UsageHistoryStore.merged(
            fresh: regrouped, saved: history.providers["claude"], today: today, rules: 1, timeZone: "Australia/Sydney")
        #expect(shown.reduce(0) { $0 + $1.totalTokens } == 1100, "not 1800")

        #expect(
            UsageHistoryStore.saveCompletedDays(
                provider: "claude", fresh: regrouped, today: today, rules: 1, timeZone: "Australia/Sydney",
                into: &history))
        #expect(history.providers["claude"]?.timeZone == "Australia/Sydney")
        #expect(history.providers["claude"]?.days["2026-12-04"] == .init(tokens: 300, costUSD: 1.5))
    }
}
