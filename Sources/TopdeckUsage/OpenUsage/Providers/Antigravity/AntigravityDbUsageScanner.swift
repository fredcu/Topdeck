// SPDX-License-Identifier: MIT
// Adapted from OpenUsage (https://github.com/robinebers/openusage) at 4ce7887.
// Copyright (c) Robin Ebers and contributors. MIT License; see THIRD_PARTY_NOTICES.md.
// swift-format-ignore-file

import Foundation

/// Reads token accounting from Antigravity's local conversation databases, discovered by FelixIsaac
/// in openusage#1058/#1120. Transcript JSONL files contain no usable generation token counts.
///
/// SQLite batches are bounded. A blob over 1 MB is retried on its own, up to 16 MB; anything larger
/// is skipped before `hex(data)` runs. Real Antigravity sessions can contain generation blobs
/// hundreds of megabytes in size.
actor AntigravityDbUsageScanner {
    static let maximumBlobBytes = 1_048_576
    static let maximumRetriedBlobBytes = 16_777_216
    static let batchSize = 8
    /// How long one refresh may spend reading databases. The refresh itself has a 120 s deadline
    /// (`UsageFeature.deadline`) that the quota probe also shares, so a cold scan of thousands of
    /// databases stops here and the next refresh resumes from the saved progress instead of holding
    /// the provider until it is cancelled.
    static let defaultScanBudget: TimeInterval = 60

    /// Versioned scan cache under Topdeck's Application Support. It stores model names, token counts
    /// and timestamps, never conversation text.
    static var defaultCacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Topdeck/usage/antigravity-scan-cache.json")
    }

    private let sqlite: SQLiteAccessing
    private let conversationsDirectories: @Sendable () throws -> [String]
    private let cacheURL: URL?
    private let readFailureReporter: UsageLogReadFailureReporter
    private let oversizedBlobReporter: UsageLogReadFailureReporter
    private var scanCache: [String: CachedDatabase] = [:]
    private var didLoadCache = false
    private var cacheNeedsPersistence = false
    private let scanBudget: TimeInterval
    private let uptime: @Sendable () -> TimeInterval
    /// Set false by `forgetCache`. An in-flight scan must not write the file back after the provider is off.
    private var cacheWritesAllowed = true

    init(
        sqlite: SQLiteAccessing = SQLiteCLIAccessor(),
        conversationsDirectories: @escaping @Sendable () throws -> [String] = AntigravityDbUsageScanner.defaultConversationsDirectories,
        cacheURL: URL? = nil,
        readFailureWarning: UsageLogReadFailureReporter.Warning? = nil,
        oversizedBlobWarning: UsageLogReadFailureReporter.Warning? = nil,
        scanBudget: TimeInterval = AntigravityDbUsageScanner.defaultScanBudget,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.sqlite = sqlite
        self.conversationsDirectories = conversationsDirectories
        self.cacheURL = cacheURL
        self.scanBudget = scanBudget
        self.uptime = uptime
        self.readFailureReporter = UsageLogReadFailureReporter(
            logTag: LogTag.plugin("antigravity"),
            warning: readFailureWarning
        )
        self.oversizedBlobReporter = UsageLogReadFailureReporter(
            logTag: LogTag.plugin("antigravity"),
            warning: oversizedBlobWarning ?? { count in
                let noun = count == 1 ? "database" : "databases"
                AppLog.warn(
                    LogTag.plugin("antigravity"),
                    "Skipped generation records larger than \(Self.maximumRetriedBlobBytes) bytes in \(count) Antigravity \(noun)"
                )
            }
        )
    }

    static let defaultConversationsDirectories: @Sendable () throws -> [String] = {
        try conversationsDirectories(underGeminiHome: geminiHome)
    }

    static var geminiHome: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
    }

    /// Each Antigravity surface keeps its own store under `~/.gemini/antigravity*/conversations`: the
    /// `agy` CLI, the IDE, the Antigravity 2.0 app, and ACP-hosted sessions. Discovering them by name
    /// means a new surface is picked up without a release.
    /// A missing `~/.gemini` means Antigravity was never installed and yields no stores; any other
    /// listing failure (a permission problem, an I/O error) is surfaced instead of read as "no usage".
    /// Every candidate store is returned, even one without a `conversations` child: the scan's
    /// listing treats a missing directory as empty and reports one it cannot read, whereas an
    /// existence check here would drop an unreadable store as if it held no usage.
    static func conversationsDirectories(underGeminiHome geminiHome: String) throws -> [String] {
        try listDirectoryNames(at: geminiHome)
            .filter { $0.hasPrefix("antigravity") }
            .sorted()
            .map { geminiHome.trimmingTrailingSlashes + "/" + $0 + "/conversations" }
    }

    /// Deletes the on-disk cache. Used when Antigravity is turned off before a scanner exists.
    static func deleteDefaultCache() {
        try? FileManager.default.removeItem(at: defaultCacheURL)
    }

    /// Drops the in-memory scan and the cache file. Turning the provider off calls this.
    /// Later persists from a refresh that is already running do not recreate the file.
    func forgetCache() {
        cacheWritesAllowed = false
        scanCache = [:]
        didLoadCache = true
        cacheNeedsPersistence = false
        if let cacheURL {
            try? FileManager.default.removeItem(at: cacheURL)
        }
    }

    /// The next scan may write the cache again. Turning the provider back on calls this first.
    func allowCacheWrites() {
        cacheWritesAllowed = true
    }

    func scan(daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing) async -> LogUsageScan? {
        loadCacheIfNeeded()
        let deadline = uptime() + scanBudget
        var failingPaths: [String: String] = [:]
        var directories: [String] = []
        do {
            directories = try conversationsDirectories().map(expandHome)
        } catch {
            failingPaths[Self.geminiHome] = error.localizedDescription
        }

        let discovered = Self.discoverDatabaseFiles(in: directories)
        let paths = discovered.paths
        failingPaths.merge(discovered.failures) { current, _ in current }

        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        // The home listing is checked every scan, so a remembered listing failure clears once it recovers.
        let checkedPaths = Set(paths).union(directories).union([Self.geminiHome])
        let retainedCache = scanCache.filter {
            checkedPaths.contains($0.key) && $0.value.fingerprint.latestModification >= since
        }
        var cacheChanged = retainedCache.count != scanCache.count
        scanCache = retainedCache
        for path in Array(scanCache.keys) {
            guard var cached = scanCache[path] else { continue }
            let eventCount = cached.events.count
            cached.events.removeAll {
                Date(timeIntervalSince1970: TimeInterval($0.timestampSeconds)) < since
            }
            if cached.events.count != eventCount {
                cached.windowStart = max(cached.windowStart, since)
                scanCache[path] = cached
                cacheChanged = true
            }
        }
        if cacheChanged { cacheNeedsPersistence = true }

        var accumulator = DailyUsageAccumulator()
        var oversizedPaths: Set<String> = []

        for path in paths {
            guard !Task.isCancelled else {
                persistCacheIfNeeded()
                return nil
            }
            // Out of time for this refresh: stop between databases with the completed ones and resumed
            // cursors saved, so the next refresh carries on without losing or reading a row twice.
            if uptime() >= deadline {
                persistCacheIfNeeded()
                return nil
            }
            do {
                let cached = try cachedDatabase(path: path, since: since)
                guard !Task.isCancelled else {
                    persistCacheIfNeeded()
                    return nil
                }
                guard let cached else { continue }
                for event in cached.events {
                    Self.accumulate(event, since: since, pricing: pricing, into: &accumulator)
                }
                if cached.sawOversizedBlob {
                    oversizedPaths.insert(path)
                }
            } catch {
                failingPaths[path] = error.localizedDescription
            }
        }

        let newlyFailing = await readFailureReporter.update(
            checkedPaths: checkedPaths,
            failingPaths: Set(failingPaths.keys)
        )
        for path in newlyFailing.sorted() {
            AppLog.warn(LogTag.plugin("antigravity"), "usage query failed for \(path): \(failingPaths[path] ?? "unknown error")")
        }

        let newlyOversized = await oversizedBlobReporter.update(
            checkedPaths: checkedPaths,
            failingPaths: oversizedPaths
        )
        for path in newlyOversized.sorted() {
            AppLog.warn(
                LogTag.plugin("antigravity"),
                "generation records larger than \(Self.maximumRetriedBlobBytes) bytes skipped in \(path)"
            )
        }

        persistCacheIfNeeded()
        let result = accumulator.build()
        return result.series.daily.isEmpty && result.unknownModelsByDay.isEmpty ? nil : result
    }

    private func loadCacheIfNeeded() {
        guard !didLoadCache else { return }
        didLoadCache = true
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL),
              let persisted = try? JSONDecoder().decode(PersistedScanCache.self, from: data),
              persisted.version == PersistedScanCache.currentVersion
        else { return }
        scanCache = persisted.databases
    }

    private func persistCacheIfNeeded() {
        guard cacheWritesAllowed else {
            cacheNeedsPersistence = false
            return
        }
        guard cacheNeedsPersistence else { return }
        guard let cacheURL else {
            cacheNeedsPersistence = false
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(PersistedScanCache(databases: scanCache))
            try data.write(to: cacheURL, options: .atomic)
            cacheNeedsPersistence = false
        } catch {
            AppLog.warn(LogTag.plugin("antigravity"), "scan cache write failed: \(error.localizedDescription)")
        }
    }

    /// `CASE` prevents SQLite from expanding oversized blobs, while the inner `LIMIT` bounds the
    /// maximum hex payload returned by any subprocess to roughly `batchSize * maximumBlobBytes * 2`.
    /// Generation time comes from type-15 steps, not from a join on `idx`.
    static func dataSQL(
        after index: Int,
        generationBlobLimit: Int = maximumBlobBytes,
        batchLimit: Int = batchSize
    ) -> String {
        """
        SELECT json_group_array(json_object('index', g.idx, 'hex',
            CASE WHEN length(g.data) <= \(generationBlobLimit) THEN hex(g.data) ELSE NULL END))
        FROM (
            SELECT idx, data FROM gen_metadata
            WHERE idx > \(index) AND data IS NOT NULL
            ORDER BY idx
            LIMIT \(batchLimit)
        ) g
        """
    }

    static func stepMetadataSQL(
        after index: Int,
        metadataBlobLimit: Int = maximumBlobBytes,
        batchLimit: Int = batchSize
    ) -> String {
        """
        SELECT json_group_array(json_object('index', s.idx,
            'hex', CASE WHEN length(s.metadata) <= \(metadataBlobLimit) THEN hex(s.metadata) ELSE NULL END))
        FROM (
            SELECT idx, metadata FROM steps
            WHERE step_type = 15 AND idx > \(index)
            ORDER BY idx
            LIMIT \(batchLimit)
        ) s
        """
    }

    static func stepMetadataSQL(at index: Int, metadataBlobLimit: Int = maximumBlobBytes) -> String {
        """
        SELECT json_group_array(json_object('index', s.idx,
            'hex', CASE WHEN length(s.metadata) <= \(metadataBlobLimit) THEN hex(s.metadata) ELSE NULL END))
        FROM (
            SELECT idx, metadata FROM steps
            WHERE step_type = 15 AND idx = \(index)
            LIMIT 1
        ) s
        """
    }

    /// Probes the column, not just the table: a `steps` table without `metadata` would make every
    /// data query fail with "no such column" and strand the whole database as unreadable. Each probe
    /// answers an explicit `yes` or `no`, because a query with no output is a failed read and must not
    /// be taken for a missing column.
    static let stepMetadataProbeSQL =
        "SELECT CASE WHEN EXISTS (SELECT 1 FROM pragma_table_info('steps') WHERE name = 'metadata') THEN 'yes' ELSE 'no' END"

    /// Type-15 steps are the only ones that date a generation. A `steps` table without `step_type`
    /// is the older shape and is read as having no step timestamps.
    static let stepTypeProbeSQL =
        "SELECT CASE WHEN EXISTS (SELECT 1 FROM pragma_table_info('steps') WHERE name = 'step_type') THEN 'yes' ELSE 'no' END"

    /// Reads one schema probe's explicit answer. Anything else — no output, a message, a partial
    /// line — is a failed read of that database, never a `no`.
    private static func probeAnswer(_ answer: String?, column: String) throws -> Bool {
        switch answer {
        case "yes": return true
        case "no": return false
        default:
            throw SQLiteError.queryFailed("Antigravity schema probe for \(column) returned no answer.")
        }
    }

    private func cachedDatabase(path: String, since: Date) throws -> CachedDatabase? {
        let fingerprint = try DatabaseFingerprint(path: path)
        guard fingerprint.latestModification >= since else { return nil }

        if let cached = scanCache[path], cached.isComplete, cached.fingerprint == fingerprint,
           cached.windowStart <= since {
            return cached
        }

        var cached = scanCache[path]
        if cached?.fingerprint.databaseIdentifier != fingerprint.databaseIdentifier
            || (cached?.fingerprint.databaseSize ?? 0) > fingerprint.databaseSize
            || (cached?.windowStart ?? since) > since
        {
            cached = nil
        }

        var refreshed = cached ?? CachedDatabase(fingerprint: fingerprint, windowStart: since)
        refreshed.fingerprint = fingerprint
        refreshed.windowStart = since
        refreshed.events.removeAll {
            Date(timeIntervalSince1970: TimeInterval($0.timestampSeconds)) < since
        }
        do {
            try readDatabase(path: path, since: since, into: &refreshed)
        } catch {
            refreshed.isComplete = false
            scanCache[path] = refreshed
            cacheNeedsPersistence = true
            throw error
        }
        scanCache[path] = refreshed
        cacheNeedsPersistence = true
        return refreshed
    }

    private func readDatabase(path: String, since: Date, into cached: inout CachedDatabase) throws {
        // A database that lacks step timestamps is re-probed whenever it changes, so a store that gains
        // them later is not read with the legacy query until the app restarts. Rows already dropped for
        // having no timestamp are re-read, since they can now be dated.
        if cached.hasStepMetadata != true {
            let hasMetadata = try Self.probeAnswer(
                try sqlite.queryValue(path: path, sql: Self.stepMetadataProbeSQL), column: "metadata")
            let hasStepType = try Self.probeAnswer(
                try sqlite.queryValue(path: path, sql: Self.stepTypeProbeSQL), column: "step_type")
            let hasStepMetadata = hasMetadata && hasStepType
            if hasStepMetadata, cached.hasStepMetadata == false {
                cached.lastIndex = -1
                cached.lastStepIndex = -1
                cached.stepOrdinal = 0
                cached.stepTimestamps = [:]
                cached.events.removeAll()
            }
            cached.hasStepMetadata = hasStepMetadata
        }
        let includeSteps = cached.hasStepMetadata ?? false

        if includeSteps {
            try readStepMetadata(path: path, into: &cached)
        }

        while !Task.isCancelled {
            let sql = Self.dataSQL(after: cached.lastIndex)
            // `json_group_array` always answers with an array, even when it holds no rows, so no
            // answer is a failed read — never an empty database to store as complete.
            guard let payload = try sqlite.queryValue(path: path, sql: sql) else {
                throw SQLiteError.queryFailed("Antigravity generation query returned no answer.")
            }
            let rows = try JSONDecoder().decode([Row].self, from: Data(payload.utf8))
            guard !rows.isEmpty else { break }

            for row in rows {
                guard row.index > cached.lastIndex else {
                    throw SQLiteError.queryFailed("Antigravity generation indices are not strictly increasing")
                }
                var hex = row.hex
                if hex == nil {
                    guard !Task.isCancelled else { break }
                    let retrySQL = Self.dataSQL(
                        after: cached.lastIndex,
                        generationBlobLimit: Self.maximumRetriedBlobBytes,
                        batchLimit: 1
                    )
                    guard let oversizedPayload = try sqlite.queryValue(path: path, sql: retrySQL) else {
                        throw SQLiteError.queryFailed("Antigravity generation retry query returned no answer.")
                    }
                    if let oversizedRow = try JSONDecoder().decode([Row].self, from: Data(oversizedPayload.utf8))
                        .first(where: { $0.index == row.index }) {
                        hex = oversizedRow.hex
                    }
                }
                cached.lastIndex = row.index

                guard let hex else {
                    cached.sawOversizedBlob = true
                    continue
                }

                guard let blob = Self.bytes(fromHex: hex) else { continue }
                let ownerIndex = UInt64(row.index)
                guard let event = AntigravityProtoDecoder.generationEvent(
                    from: blob,
                    stepTimestampSeconds: cached.stepTimestamps[String(ownerIndex)]
                ), Date(timeIntervalSince1970: TimeInterval(event.timestampSeconds)) >= since
                else { continue }
                cached.events.append(event)
            }

            if rows.count < Self.batchSize { break }
        }
        cached.isComplete = !Task.isCancelled
    }

    private func readStepMetadata(path: String, into cached: inout CachedDatabase) throws {
        while !Task.isCancelled {
            // `json_group_array` always answers with an array, so no answer is a failed read.
            guard let payload = try sqlite.queryValue(path: path, sql: Self.stepMetadataSQL(after: cached.lastStepIndex))
            else {
                throw SQLiteError.queryFailed("Antigravity step metadata query returned no answer.")
            }
            let rows = try JSONDecoder().decode([Row].self, from: Data(payload.utf8))
            guard !rows.isEmpty else { break }

            for row in rows {
                guard row.index > cached.lastStepIndex else {
                    throw SQLiteError.queryFailed("Antigravity step indices are not strictly increasing")
                }
                var hex = row.hex
                if hex == nil {
                    guard !Task.isCancelled else { break }
                    guard let oversizedPayload = try sqlite.queryValue(
                        path: path,
                        sql: Self.stepMetadataSQL(at: row.index, metadataBlobLimit: Self.maximumRetriedBlobBytes)
                    ) else {
                        throw SQLiteError.queryFailed("Antigravity step metadata retry query returned no answer.")
                    }
                    if let oversizedRow = try JSONDecoder().decode([Row].self, from: Data(oversizedPayload.utf8))
                        .first(where: { $0.index == row.index }) {
                        hex = oversizedRow.hex
                    }
                }
                cached.lastStepIndex = row.index
                let fallbackOwnerIndex = cached.stepOrdinal
                cached.stepOrdinal += 1

                guard let hex, let metadata = Self.bytes(fromHex: hex) else {
                    if hex == nil { cached.sawOversizedBlob = true }
                    continue
                }
                let ownerIndex = AntigravityProtoDecoder.generationOwnerIndex(fromStepMetadata: metadata)
                    ?? fallbackOwnerIndex
                let ownerKey = String(ownerIndex)
                guard cached.stepTimestamps[ownerKey] == nil,
                      let timestamp = AntigravityProtoDecoder.timestamp(fromStepMetadata: metadata)
                else { continue }
                cached.stepTimestamps[ownerKey] = timestamp
            }

            if rows.count < Self.batchSize { break }
        }
    }

    private struct Row: Decodable {
        let index: Int
        let hex: String?

        enum CodingKeys: String, CodingKey {
            case index
            case hex
        }
    }

    private static func accumulate(
        _ event: AntigravityProtoDecoder.GenerationEvent,
        since: Date,
        pricing: ModelPricing,
        into accumulator: inout DailyUsageAccumulator
    ) {
        let date = Date(timeIntervalSince1970: TimeInterval(event.timestampSeconds))
        guard date >= since else { return }

        let inputAndCached = event.inputTokens.addingReportingOverflow(event.cacheReadTokens)
        let total = inputAndCached.partialValue.addingReportingOverflow(event.outputTokens)
        guard !inputAndCached.overflow, !total.overflow, total.partialValue > 0 else { return }

        let day = DailyUsageAccumulator.dayKey(from: date)
        let tokens = TokenBreakdown(
            input: event.inputTokens,
            cacheRead: event.cacheReadTokens,
            output: event.outputTokens
        )

        let candidates = Self.modelCandidates(id: event.modelID, label: event.label)
        for model in candidates {
            if let cost = pricing.estimatedCostDollars(model: model, tokens: tokens) {
                accumulator.add(
                    day: day, tokens: total.partialValue, cost: cost,
                    // Catalog keys carry a `-preview` suffix that means nothing to a reader.
                    model: pricing.familyName(for: model, stripping: ["-preview"])
                )
                return
            }
        }
        accumulator.addUnpriced(day: day, tokens: total.partialValue, model: candidates.first ?? Self.unknownModel)
    }

    /// Shown in the unknown-model warning for a generation whose blob names no model at all.
    static let unknownModel = "Unknown Antigravity Model"

    /// Names to price by, in order of preference. Antigravity logs `gemini-default` /
    /// `gemini-pro-default` as the ID when the picker is on its default choice and records the model
    /// that served the turn as the label, so placeholders prefer the label's slug and fall back to the
    /// ID. Subagent tiers (`flash_lite`, `flash`, `pro`) resolve through a server-sent config and log
    /// the result with a `-tiered` suffix, optionally followed by an effort (`-tiered-high`); that is
    /// the same model at the same rate.
    static func modelCandidates(id: String?, label: String?) -> [String] {
        let normalizedID = id.map { modelIDWithoutTier($0) }
        let normalizedLabel = label.flatMap(pricingSlug(from:))
        let isPlaceholder = id?.hasSuffix("-default") ?? false
        let candidates = (isPlaceholder
            ? [normalizedLabel, label, id]
            : [normalizedID, id, normalizedLabel, label]).compactMap { $0 }
        var seen: Set<String> = []
        return candidates.filter { seen.insert($0).inserted }
    }

    private static let modelEfforts: Set<String> = ["none", "n", "low", "medium", "high", "xhigh", "max"]

    private static func modelIDWithoutTier(_ id: String) -> String {
        guard let range = id.range(of: "-tiered", options: .backwards) else { return id }
        let suffix = id[range.upperBound...]
        guard suffix.isEmpty || (suffix.first == "-" && modelEfforts.contains(String(suffix.dropFirst()).lowercased()))
        else { return id }
        return String(id[..<range.lowerBound])
    }

    private static func pricingSlug(from label: String) -> String? {
        var label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = label.range(
            of: #"\s*\((?:none|n|low|medium|high|xhigh|max|thinking)\)\s*$"#,
            options: [.regularExpression, .caseInsensitive]) {
            label.removeSubrange(range)
        }
        let words = label.split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.joined(separator: "-").lowercased()
    }

    static func bytes(fromHex hex: String) -> [UInt8]? {
        guard hex.utf8.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.utf8.count / 2)

        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// The `.db` files under every conversations directory, with each directory's listing failure
    /// recorded rather than read as "no usage". Symlinked or repeated stores
    /// (`~/.gemini/antigravity-2 -> antigravity`) resolve to the same files; scanning both would
    /// count the same conversations twice, so resolved paths are kept only once.
    private static func discoverDatabaseFiles(
        in directories: [String]
    ) -> (paths: [String], failures: [String: String]) {
        var paths: [String] = []
        var failures: [String: String] = [:]
        var seen: Set<String> = []

        for directory in directories {
            do {
                for path in try databaseFiles(in: directory)
                where seen.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().path).inserted {
                    paths.append(path)
                }
            } catch {
                failures[directory] = error.localizedDescription
            }
        }
        return (paths, failures)
    }

    private static func databaseFiles(in directory: String) throws -> [String] {
        try listDirectoryNames(at: directory)
            .filter { $0.hasSuffix(".db") }
            .sorted()
            .map { directory.trimmingTrailingSlashes + "/" + $0 }
    }

    /// A directory that does not exist holds nothing; any other listing failure (a permission
    /// problem, an I/O error) is surfaced to the caller instead of read as "no usage".
    private static func listDirectoryNames(at path: String) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private struct PersistedScanCache: Codable {
        /// 2: scans that met a missing or failed answer stored the database as complete and empty.
        /// Bumping drops those entries so the affected databases are read again.
        static let currentVersion = 2
        let version: Int
        let databases: [String: CachedDatabase]

        init(databases: [String: CachedDatabase]) {
            version = Self.currentVersion
            self.databases = databases
        }
    }

    private struct DatabaseFingerprint: Codable, Equatable {
        let databaseIdentifier: UInt64
        let databaseSize: Int64
        let databaseModification: Date
        let walSize: Int64?
        let walModification: Date?

        init(path: String) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            databaseIdentifier = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            databaseSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            databaseModification = attributes[.modificationDate] as? Date ?? .distantPast

            do {
                let walAttributes = try FileManager.default.attributesOfItem(atPath: path + "-wal")
                walSize = (walAttributes[.size] as? NSNumber)?.int64Value ?? 0
                walModification = walAttributes[.modificationDate] as? Date ?? .distantPast
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                walSize = nil
                walModification = nil
            }
        }

        var latestModification: Date {
            max(databaseModification, walModification ?? .distantPast)
        }
    }

    private struct CachedDatabase: Codable {
        var fingerprint: DatabaseFingerprint
        var windowStart: Date
        var isComplete = false
        var lastIndex = -1
        var lastStepIndex = -1
        var stepOrdinal: UInt64 = 0
        /// Owner index in decimal. JSON object keys are strings, and the cache must stay JSON.
        var stepTimestamps: [String: Int64] = [:]
        var events: [AntigravityProtoDecoder.GenerationEvent] = []
        var sawOversizedBlob = false
        /// Whether type-15 `steps.metadata` exists; nil until the first probe, and re-probed while false.
        var hasStepMetadata: Bool?
    }
}
