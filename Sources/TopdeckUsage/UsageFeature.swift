// SPDX-License-Identifier: MIT
import Foundation
import Observation
import SwiftUI
import TopdeckCore
import TopdeckFeatures

/// A provider the Usage tab can show.
public struct UsageProvider: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// Its usage page on the web, opened in the browser.
    let dashboard: URL?
}

/// How much of each AI coding subscription is used, in the notch.
///
/// The providers are OpenUsage's (MIT, vendored in `OpenUsage/`). Nothing reaches the network for a
/// provider until the user turns it on; then it reads only the sign-in its own tool keeps on this Mac
/// and sends it only to its own service. The tab refreshes what's stale when it opens and every five
/// minutes while it stays open. Refreshing in the background is the user's choice, off by default.
/// The last results are cached, so the tab paints at once. PRIVACY.md has the full list.
@MainActor
@Observable
public final class UsageFeature: NotchFeature {
    /// How often providers refresh while the Usage tab isn't on screen.
    public enum BackgroundRefresh: Int, CaseIterable, Identifiable, Sendable {
        case off = 0
        case quarterHour = 15
        case halfHour = 30
        case hour = 60

        public var id: Self { self }
        public var title: String { self == .off ? "Off" : "Every \(rawValue) minutes" }
    }

    public let id = FeatureID.usage
    public var phase: FeaturePhase = .stopped {
        didSet { if phase != oldValue { schedule() } }
    }
    /// Providers the user turned on.
    public private(set) var enabled: Set<String> {
        didSet { defaults.set(enabled.sorted(), forKey: Key.enabled) }
    }
    public var backgroundRefresh: BackgroundRefresh {
        didSet {
            defaults.set(backgroundRefresh.rawValue, forKey: Key.background)
            schedule()
        }
    }
    /// Providers whose tool is signed in on this Mac, from a local check.
    public private(set) var detected: Set<String> = []
    /// Whether that check has run, so the tab can say it's still looking.
    public private(set) var hasDetected = false
    public private(set) var refreshing: Set<String> = []
    /// The latest good result per provider.
    private(set) var snapshots: [String: ProviderSnapshot] = [:]
    /// Why each provider's last refresh failed, shown over its last good numbers.
    private(set) var errors: [String: String] = [:]
    /// What kind of failure each of those was, where the provider said.
    private(set) var errorCategories: [String: ErrorCategory] = [:]
    /// Raised when a limit passes 80% or 95% while the Usage tab isn't on screen.
    @ObservationIgnored public var onActivity: ((Activity) -> Void)?
    /// Opens the AI Usage settings, where API keys go.
    @ObservationIgnored public var openSettings: (() -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cacheURL: URL
    /// The saved finished days' file: `~/Library/Application Support/Topdeck/usage-history.json`.
    @ObservationIgnored private let historyURL: URL
    /// `history` as last read from the file or written to it; written through on every change.
    @ObservationIgnored private var history: UsageHistoryStore.History
    @ObservationIgnored private var historyNeedsCleanup = false
    /// False while an unreadable history file could not be set aside: it is then left untouched,
    /// never overwritten with less.
    @ObservationIgnored private var historyWritable = true
    @ObservationIgnored private let makeRuntimes: @MainActor () -> [ProviderRuntime]
    @ObservationIgnored private var runtimes: [ProviderRuntime]?
    /// The scanner a refresh is using. Kept after `runtimes` is dropped so turning Antigravity off
    /// still reaches the scan that is already running.
    @ObservationIgnored private var liveAntigravityScanner: AntigravityDbUsageScanner?
    @ObservationIgnored private var retryAfter: [String: Date] = [:]
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let now: @Sendable () -> Date

    /// A result younger than this is shown as is.
    static let freshness: TimeInterval = 60
    /// After a failure, a provider isn't asked again for this long, unless the user asks.
    static let failureBackoff: TimeInterval = 60
    /// The longest one provider may take: a stuck provider is cancelled, not waited on.
    static let deadline: TimeInterval = 120
    static let visibleInterval: TimeInterval = 5 * 60

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(
            defaults: defaults, cacheURL: AppSupport.file("usage-cache.json"),
            historyURL: UsageHistoryStore.defaultURL,
            runtimes: { ProviderCatalog.make(defaults: defaults) })
    }

    init(
        defaults: UserDefaults, cacheURL: URL, historyURL: URL,
        runtimes: @escaping @MainActor () -> [ProviderRuntime],
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.cacheURL = cacheURL
        self.historyURL = historyURL
        self.makeRuntimes = runtimes
        self.now = now
        let saved: UsageHistoryStore.History
        switch UsageHistoryStore.read(historyURL) {
        case .missing:
            saved = UsageHistoryStore.History()
        case .saved(let history):
            var history = history
            // Keep the removed provider out of restored history and drop it on the next write.
            historyNeedsCleanup = history.providers.removeValue(forKey: "cline") != nil
            saved = history
        case .unreadable:
            // Every byte of the unreadable file is kept: it is moved aside, and if it cannot be, no
            // history is written over it. Usage itself carries on from the fresh scans.
            let writable = UsageHistoryStore.setAsideUnreadable(historyURL)
            historyWritable = writable
            saved = UsageHistoryStore.History()
            Log.features.error("Usage history was unreadable; set aside: \(writable, privacy: .public)")
        }
        history = saved
        let savedEnabled = defaults.stringArray(forKey: Key.enabled) ?? []
        let enabled = Set(savedEnabled).subtracting(["cline"])
        self.enabled = enabled
        if savedEnabled.contains("cline") {
            defaults.set(savedEnabled.filter { $0 != "cline" }, forKey: Key.enabled)
        }
        backgroundRefresh = BackgroundRefresh(rawValue: defaults.integer(forKey: Key.background)) ?? .off
        period = defaults.string(forKey: Key.period).flatMap(UsagePeriod.init(rawValue:)) ?? .month
        let cached = (try? Data(contentsOf: cacheURL)).flatMap {
            try? JSONDecoder().decode([String: ProviderSnapshot].self, from: $0)
        }
        let today = DailyUsageAccumulator.dayKey(from: now())
        snapshots = (cached ?? [:]).filter { enabled.contains($0.key) && $0.value.providerID != "cline" }.mapValues {
            snapshot in
            // A cached result has no stamp of its own: it is merged under the saved days' stamp, so
            // restoring never replaces a saved day with fewer tokens; the next scan does the recompute.
            let saved = saved.providers[snapshot.providerID]
            return Self.restoring(
                snapshot, saved: saved, today: today,
                rules: saved?.rules ?? UsageHistoryStore.ruleVersion,
                timeZone: saved?.timeZone ?? TimeZone.current.identifier)
        }
    }

    /// Every provider, in OpenUsage's order.
    public var providers: [UsageProvider] {
        allRuntimes().map { runtime in
            // Its usage page; a status page or API key settings aren't what the tab is about.
            let page = runtime.provider.visibleLinks.first { !["Status", "API Keys"].contains($0.label) }
            return UsageProvider(
                id: runtime.provider.id, name: runtime.provider.displayName,
                dashboard: page.flatMap { URL(string: $0.url) })
        }
    }

    /// Enabled providers in order.
    var enabledProviders: [UsageProvider] { providers.filter { enabled.contains($0.id) } }

    /// The period the Agents space's cost and tokens are for. Kept between launches.
    public var period: UsagePeriod {
        didSet { defaults.set(period.rawValue, forKey: Key.period) }
    }

    /// Cost and tokens by tool in the period.
    func toolUsage(now: Date = .now) -> [ToolUsage] {
        AgentsUsage.tools(snapshots: snapshots, providers: enabledProviders, period: period, now: now)
    }

    /// The last 30 days across the tools, whatever the period.
    func dailySpend(now: Date = .now) -> [DaySpend] {
        AgentsUsage.daily(snapshots: snapshots, providers: enabledProviders, now: now)
    }

    /// How many days the period spans, for the daily average.
    func periodDays(now: Date = .now) -> Int {
        AgentsUsage.days(in: period, snapshots: snapshots, providers: enabledProviders, now: now)
    }

    /// Each provider's quota rows, or the short state in their place.
    func quotaBlocks(now: Date = .now) -> [QuotaBlock] {
        AgentsUsage.blocks(
            providers: enabledProviders, snapshots: snapshots, errors: errors, categories: errorCategories, now: now)
    }

    /// Turns a provider on and shows it; one that needs an API key it doesn't have opens Settings for it.
    func add(_ providerID: String) {
        if takesAPIKey(providerID), !detected.contains(providerID) {
            openSettings?()
            return
        }
        setEnabled(providerID, true)
    }

    // MARK: API keys

    /// Providers with no sign-in of their own to reuse, and the variable each reads its API key from.
    /// A key pasted in Settings is kept in the keychain and read like that variable.
    nonisolated static let apiKeyNames = [
        "openrouter": OpenRouterAuthStore.environmentNames[0], "zai": ZAIAuthStore.environmentNames[0],
    ]

    /// Where a provider's API key comes from.
    enum KeySource { case keychain, shell, configFile, none }

    func takesAPIKey(_ providerID: String) -> Bool { Self.apiKeyNames[providerID] != nil }

    func keySource(_ providerID: String) -> KeySource {
        guard let name = Self.apiKeyNames[providerID] else { return .none }
        if APIKeyVault.key(named: name) != nil { return .keychain }
        let runtime = allRuntimes().first { $0.provider.id == providerID } as? any APIKeyManaging
        switch runtime?.apiKeyStatus {
        case .fromEnvironment: return .shell
        case .saved, .overrideActive: return .configFile
        case .notSet, nil: return .none
        }
    }

    /// Keeps `key` in the keychain, then looks again, and refreshes the provider if it's on.
    func saveAPIKey(_ key: String, for providerID: String) throws {
        guard let name = Self.apiKeyNames[providerID] else { return }
        try APIKeyVault.save(key, named: name)
        keyChanged(providerID)
    }

    func removeAPIKey(for providerID: String) {
        guard let name = Self.apiKeyNames[providerID] else { return }
        APIKeyVault.delete(named: name)
        keyChanged(providerID)
    }

    private func keyChanged(_ providerID: String) {
        retryAfter[providerID] = nil
        Task {
            await detect()
            await refresh(providerID, force: true)
        }
    }

    public func isEnabled(_ providerID: String) -> Bool { enabled.contains(providerID) }

    /// Turning a provider on fetches it right away; turning it off forgets its results.
    public func setEnabled(_ providerID: String, _ on: Bool) {
        guard allRuntimes().contains(where: { $0.provider.id == providerID }) else { return }
        if on {
            enabled.insert(providerID)
            Task {
                if providerID == "antigravity" {
                    await self.antigravityScanner()?.allowCacheWrites()
                }
                await self.refresh(providerID, force: true)
            }
        } else {
            enabled.remove(providerID)
            snapshots[providerID] = nil
            errors[providerID] = nil
            errorCategories[providerID] = nil
            retryAfter[providerID] = nil
            saveCache()
            // Its finished days go too; a refresh still running checks `enabled` before it saves,
            // so it never writes them back.
            if history.providers.removeValue(forKey: providerID) != nil {
                writeHistory()
            }
            if providerID == "antigravity" {
                if let scanner = antigravityScanner() {
                    Task { await scanner.forgetCache() }
                } else {
                    AntigravityDbUsageScanner.deleteDefaultCache()
                }
            }
        }
        schedule()
    }

    /// Finds which providers' tools are signed in on this Mac from their files and keychain items.
    /// Never the network.
    public func detect() async {
        var found: Set<String> = []
        for runtime in allRuntimes() where await runtime.hasLocalCredentials() {
            found.insert(runtime.provider.id)
        }
        detected = found
        hasDetected = true
    }

    /// Refreshes every enabled provider at once, so a slow one never holds up the rest. `force` skips
    /// the freshness window and the failure backoff: the refresh button.
    public func refreshAll(force: Bool = false) async {
        let ids = allRuntimes().map(\.provider.id).filter(enabled.contains)
        let tasks = ids.map { id in Task { await self.refresh(id, force: force) } }
        for task in tasks { await task.value }
    }

    func refresh(_ providerID: String, force: Bool = false) async {
        guard enabled.contains(providerID), !refreshing.contains(providerID),
            let runtime = allRuntimes().first(where: { $0.provider.id == providerID })
        else { return }
        if !force {
            let fresh = snapshots[providerID].map { now().timeIntervalSince($0.refreshedAt) < Self.freshness } ?? false
            let backingOff = retryAfter[providerID].map { now() < $0 } ?? false
            if fresh || backingOff { return }
        }
        refreshing.insert(providerID)
        defer { refreshing.remove(providerID) }
        let result = await ProviderRefreshDeadline.snapshot(from: runtime, force: force, timeout: Self.deadline)
        guard !Task.isCancelled, enabled.contains(providerID) else { return }
        guard let snapshot = result else {
            return fail(providerID, "It didn't answer within \(Int(Self.deadline)) seconds.")
        }
        if let message = snapshot.errorMessage { return fail(providerID, message, category: snapshot.errorCategory) }
        let previous = snapshots[providerID]
        snapshots[providerID] = recording(snapshot)
        errors[providerID] = nil
        errorCategories[providerID] = nil
        retryAfter[providerID] = nil
        saveCache()
        if phase != .foreground, let alert = Self.alert(from: previous, to: snapshot) { onActivity?(alert) }
    }

    /// The most severe limit that passed 80% or 95% between two results, or else one that was past 80%
    /// and has reset, as a live activity. The first result for a provider isn't news.
    nonisolated static func alert(from old: ProviderSnapshot?, to new: ProviderSnapshot) -> Activity? {
        guard let old else { return nil }
        let before = Dictionary(old.meters.map { ($0.label, $0.fraction) }, uniquingKeysWith: max)
        let crossed = new.meters.compactMap { meter -> (Meter, Double)? in
            guard let threshold = [0.95, 0.8].first(where: { (before[meter.label] ?? 0) < $0 && meter.fraction >= $0 })
            else { return nil }
            return (meter, threshold)
        }
        guard let (meter, threshold) = crossed.max(by: { $0.0.fraction < $1.0.fraction }) else {
            // Usage only falls when its window starts over.
            guard let reset = new.meters.first(where: { (before[$0.label] ?? 0) >= 0.8 && $0.fraction < 0.5 })
            else { return nil }
            return Activity(
                feature: .usage, symbol: "arrow.counterclockwise.circle.fill", title: "\(new.displayName) reset",
                level: reset.fraction, duration: .seconds(4))
        }
        let percent = Int((min(meter.fraction, 1) * 100).rounded())
        return Activity(
            feature: .usage,
            symbol: threshold >= 0.95 ? "exclamationmark.triangle.fill" : "gauge.with.dots.needle.67percent",
            title: "\(new.displayName) \(percent)%", level: min(meter.fraction, 1), duration: .seconds(4))
    }

    // MARK: Lifecycle

    /// On screen: refresh what's stale now and every five minutes. Off screen: refresh only on the
    /// user's background interval. Stopped: nothing, and the providers are let go.
    private func schedule() {
        loop?.cancel()
        loop = nil
        let interval: TimeInterval? =
            switch phase {
            case .foreground: Self.visibleInterval
            case .background: backgroundRefresh == .off ? nil : TimeInterval(backgroundRefresh.rawValue * 60)
            case .stopped: nil
            }
        if phase == .stopped { runtimes = nil }
        if phase == .foreground {
            Task {
                if enabled.isEmpty { await detect() }
                await refreshAll()
            }
        }
        guard let interval, !enabled.isEmpty else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await self?.refreshAll()
            }
        }
    }

    private func allRuntimes() -> [ProviderRuntime] {
        if let runtimes { return runtimes }
        let made = makeRuntimes()
        runtimes = made
        if let scanner = made.compactMap({ $0 as? AntigravityProvider }).first?.dbUsageScanner {
            liveAntigravityScanner = scanner
        }
        return made
    }

    /// Saves a good refresh's finished days to the history file, then merges the saved days into the
    /// snapshot the Agents space draws from, so All, 7 Days, 30 Days, the daily bars and Per day all
    /// count the same days once. Only called for a provider that is still on: a refresh that returns
    /// after the provider was turned off stops at the check above and never writes them back.
    private func recording(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        let today = DailyUsageAccumulator.dayKey(from: now())
        let fresh = snapshot.usageHistory?.series.daily ?? []
        if UsageHistoryStore.saveCompletedDays(
            provider: snapshot.providerID, fresh: fresh, today: today, into: &history)
        {
            writeHistory()
        }
        return Self.restoring(snapshot, saved: history.providers[snapshot.providerID], today: today)
    }

    /// A snapshot whose daily series is its own days merged with the saved finished days: Forge's
    /// rule decides a day both carry, and today stays the snapshot's own. Days the snapshot gained
    /// only from the saved history are kept when a relaunch restores the results cache.
    private static func restoring(
        _ snapshot: ProviderSnapshot, saved: UsageHistoryStore.ProviderHistory?, today: String,
        rules: Int = UsageHistoryStore.ruleVersion, timeZone: String = TimeZone.current.identifier
    ) -> ProviderSnapshot {
        let days = UsageHistoryStore.merged(
            fresh: snapshot.usageHistory?.series.daily ?? [], saved: saved, today: today, rules: rules,
            timeZone: timeZone)
        guard !days.isEmpty else { return snapshot }
        var snapshot = snapshot
        if var history = snapshot.usageHistory {
            history.series = DailyUsageSeries(daily: days)
            snapshot.usageHistory = history
        } else {
            snapshot.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: days))
        }
        return snapshot
    }

    private func writeHistory() {
        guard historyWritable else { return }
        do {
            try UsageHistoryStore.write(history, to: historyURL)
            historyNeedsCleanup = false
        } catch {
            Log.features.error("Couldn't save usage history: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The scanner for the provider that is on screen, or the one a refresh still holds after
    /// `runtimes` was cleared.
    private func antigravityScanner() -> AntigravityDbUsageScanner? {
        if let scanner = runtimes?.compactMap({ $0 as? AntigravityProvider }).first?.dbUsageScanner {
            liveAntigravityScanner = scanner
            return scanner
        }
        return liveAntigravityScanner
    }

    private func fail(_ providerID: String, _ message: String, category: ErrorCategory? = nil) {
        errors[providerID] = message
        errorCategories[providerID] = category
        retryAfter[providerID] = now().addingTimeInterval(Self.failureBackoff)
        Log.features.error("Usage \(providerID, privacy: .public) didn't refresh")
    }

    private func saveCache() {
        do {
            try JSONEncoder().encode(snapshots).write(to: cacheURL, options: .atomic)
            if historyNeedsCleanup { writeHistory() }
        } catch {
            Log.features.error("Couldn't save usage: \(error.localizedDescription, privacy: .public)")
        }
    }

    private enum Key {
        static let enabled = "usage.enabledProviders"
        static let background = "usage.backgroundRefreshMinutes"
        static let period = "agents.usagePeriod"
    }
}

/// One bounded limit from a snapshot, like a session or weekly quota.
struct Meter: Identifiable, Hashable {
    var id: String { label }
    let label: String
    let used: Double
    let limit: Double
    let format: ProgressFormat
    let resetsAt: Date?
    let period: TimeInterval?

    var fraction: Double { limit > 0 ? used / limit : 0 }
}

extension ProviderSnapshot {
    /// Its bounded limits, in the provider's order: the first is the headline.
    var meters: [Meter] {
        lines.compactMap { line in
            guard case .progress(let label, let used, let limit, let format, let resetsAt, let periodMs, _) = line
            else { return nil }
            return Meter(
                label: label, used: used, limit: limit, format: format, resetsAt: resetsAt,
                period: periodMs.map { TimeInterval($0) / 1000 })
        }
    }

    /// The failure a provider reported instead of numbers, if any.
    var errorMessage: String? {
        for line in lines where line.isError {
            if case .badge(_, let text, _, _) = line { return text }
        }
        return nil
    }
}
