// SPDX-License-Identifier: MIT
import Foundation
import TopdeckFeatures

/// The finished days of usage that outlive the tools' own logs.
///
/// Each provider's days before today are saved with their tokens and cost to one versioned JSON file
/// under Topdeck's Application Support, so All, 7 Days, 30 Days, the daily bars and Per day keep
/// counting a day after a tool deletes its logs, as Forge does (`UsageHistoryStore.saveCompletedDays`
/// and the history merge in `ProviderUsageService.swift`). Each provider's days also carry the
/// scanner rule version and the time zone they were made with, so a fix that moves usage to another
/// day replaces the old wrong days instead of counting the moved usage twice. Today is never saved:
/// it is still changing and always comes from the fresh scan.
enum UsageHistoryStore {
    /// One finished day: its tokens, and its cost in dollars (nil when nothing that day could be priced).
    struct Day: Codable, Hashable, Sendable {
        var tokens: Int
        var costUSD: Double?
    }

    /// A provider's saved days, and the rules that gave them their days and counts.
    struct ProviderHistory: Codable, Equatable, Sendable {
        /// The scanner rule version the days were computed with.
        var rules: Int
        /// The time zone whose calendar gave the days their `yyyy-MM-dd` keys.
        var timeZone: String
        /// Day key → that day's tokens and cost.
        var days: [String: Day]
    }

    /// The whole file: a format version, and each provider's history.
    struct History: Codable, Equatable, Sendable {
        static let currentVersion = 2
        var version: Int
        var providers: [String: ProviderHistory]

        init(version: Int = History.currentVersion, providers: [String: ProviderHistory] = [:]) {
            self.version = version
            self.providers = providers
        }
    }

    /// The version of the scanners' day and counting rules that saved days are made with. Bump it
    /// whenever a change can date usage to another day or count a day's tokens differently (such as
    /// AGENTS-ANTIGRAVITY's date fix), so the next good scan replaces the days the old rules got wrong.
    static let ruleVersion = 1

    /// What reading the file found.
    enum Contents: Equatable {
        /// No file yet.
        case missing
        /// A history this build understands.
        case saved(History)
        /// A file that is not this version's JSON; it is set aside, never destroyed.
        case unreadable
    }

    /// `~/Library/Application Support/Topdeck/usage-history.json`, beside the results cache.
    static var defaultURL: URL { AppSupport.file("usage-history.json") }

    /// Reads the file without throwing: a missing file is empty history, and a file this build
    /// cannot read is reported as unreadable rather than treated as no usage.
    static func read(_ url: URL) -> Contents {
        guard let data = try? Data(contentsOf: url) else {
            return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
        }
        guard let history = try? JSONDecoder().decode(History.self, from: data),
            history.version == History.currentVersion
        else { return .unreadable }
        return .saved(history)
    }

    /// Writes the file whole and atomically, creating its folder if needed.
    static func write(_ history: History, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(history).write(to: url, options: .atomic)
    }

    /// Moves an unreadable file aside, keeping every byte, so a new history can be written over the
    /// old path without losing what was there. Returns false when it could not be moved: the caller
    /// must then leave the file untouched and write nothing over it.
    static func setAsideUnreadable(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        let directory = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        for attempt in 0..<1000 {
            let name = attempt == 0 ? "\(base).unreadable.json" : "\(base).unreadable-\(attempt).json"
            let destination = directory.appending(path: name)
            guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
            do {
                try FileManager.default.moveItem(at: url, to: destination)
                return true
            } catch {
                return false
            }
        }
        return false
    }

    /// The scan's entries added up per day: one figure per day. A day whose entries are all unpriced
    /// has no cost, not a cost of zero, matching `DailyUsageAccumulator`.
    static func daily(fresh: [DailyUsageEntry]) -> [String: Day] {
        var days: [String: Day] = [:]
        for entry in fresh {
            let key = String(entry.date.prefix(10))
            var day = days[key] ?? Day(tokens: 0, costUSD: nil)
            day.tokens += entry.totalTokens
            if let cost = entry.costUSD { day.costUSD = (day.costUSD ?? 0) + cost }
            days[key] = day
        }
        return days
    }

    /// Folds a scan's finished days (before `today`) into `history` for `provider`, following Forge's
    /// rule (`upsertUsageDaily` in `ForgeSQLiteStore.swift`) while the provider's saved days were made
    /// with the same scanner rules and time zone (`rules`, `timeZone`): a day already saved is replaced
    /// only when the scan's tokens for it are at least the saved tokens. Equal counts replace too, so
    /// a figure recomputed after a fix replaces the older wrong one while the logs still exist. Fewer
    /// tokens mean some of the logs are gone, and the saved day stays; a day the scan no longer
    /// mentions stays too, for the same reason.
    ///
    /// When either the rules or the time zone changed, the old days may be on the wrong days: then
    /// every day the scan reports is taken with its new value, whatever the token count (usage that
    /// moved to another day must not be counted twice), days the scan doesn't report are kept, and
    /// the new rules and time zone are recorded. Today is never saved. Returns whether the history
    /// changed.
    static func saveCompletedDays(
        provider: String, fresh: [DailyUsageEntry], today: String,
        rules: Int = UsageHistoryStore.ruleVersion, timeZone: String = TimeZone.current.identifier,
        into history: inout History
    ) -> Bool {
        let scanned = daily(fresh: fresh).filter { $0.key < today }
        // With no finished day to learn from, the stamp stays: the next scan that reports one recomputes.
        guard !scanned.isEmpty else { return false }
        var saved = history.providers[provider] ?? ProviderHistory(rules: rules, timeZone: timeZone, days: [:])
        let recomputed = saved.rules != rules || saved.timeZone != timeZone
        var changed = recomputed
        for (day, figure) in scanned {
            if !recomputed, let stored = saved.days[day], figure.tokens < stored.tokens { continue }
            if saved.days[day] != figure {
                saved.days[day] = figure
                changed = true
            }
        }
        saved.rules = rules
        saved.timeZone = timeZone
        if changed { history.providers[provider] = saved }
        return changed
    }

    /// The days shown by All, 7 Days, 30 Days, the daily bars and Per day: the saved days merged with
    /// the scan, each day once, newest first.
    ///
    /// Which figure wins is Forge's rule: a finished day (before `today`) keeps its saved figure
    /// unless the scan's tokens for it are at least the saved tokens (equal replaces too, so a
    /// recomputed figure replaces an old wrong one while the logs still exist); a finished day only
    /// the scan reports is taken from the scan; a finished day only the saved history has keeps its
    /// saved figure, since its logs may be deleted. But when the saved days came from other scanner
    /// rules or another time zone, the scan's figure wins for every finished day it reports, so a
    /// day re-dated by a fix or a time zone change never counts the moved usage twice. Today, or any
    /// later day, is always the scan's.
    static func merged(
        fresh: [DailyUsageEntry], saved: ProviderHistory?, today: String,
        rules: Int = UsageHistoryStore.ruleVersion, timeZone: String = TimeZone.current.identifier
    ) -> [DailyUsageEntry] {
        let recomputed = saved.map { $0.rules != rules || $0.timeZone != timeZone } ?? false
        var days = saved?.days.filter { $0.key < today } ?? [:]
        for (day, figure) in daily(fresh: fresh) {
            if day < today, !recomputed, let stored = days[day], figure.tokens < stored.tokens { continue }
            days[day] = figure
        }
        return days.keys.sorted(by: >).map { day in
            DailyUsageEntry(date: day, totalTokens: days[day]?.tokens ?? 0, costUSD: days[day]?.costUSD)
        }
    }
}
