// SPDX-License-Identifier: MIT
// Copyright (c) the Topdeck contributors. MIT License; see THIRD_PARTY_NOTICES.md.
// swift-format-ignore-file

import XCTest
import TopdeckCore
@testable import TopdeckUsage

/// Turning Antigravity off deletes its scan cache, including when a refresh is still running.
@MainActor
final class Gate {
    var waiting = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        waiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

final class AntigravityScanCachePrivacyTests: XCTestCase {
    @MainActor
    private func makeUsage(cache: URL, directory: URL, gate: Gate?) -> UsageFeature {
        let db = directory.appendingPathComponent("a.db")
        try? Data("x".utf8).write(to: db)
        let blob = antigravityGenerationBlob(
            model: "gemini-3.6-flash", input: 10, output: 5,
            timestamp: UInt64(Date().timeIntervalSince1970) - 60
        )
        let sqlite = AntigravityFakeSQLite(rowsByPath: [db.path: [.init(index: 0, blob: blob)]])
        let path = directory.path
        let inner = #"{"token":{"access_token":"a","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#
        let http = RoutingHTTPClient { request in
            let body = request.url.path.contains("fetchAvailableModels")
                ? #"{"models":{"p":{"model":"M","displayName":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":0.4}}}}"#
                : "{}"
            return HTTPResponse(statusCode: body == "{}" ? 404 : 200, headers: [:], body: Data(body.utf8))
        }
        let provider = AntigravityProvider(
            authStore: AntigravityAuthStore(
                keychain: FakeKeychain("go-keyring-base64:" + Data(inner.utf8).base64EncodedString()),
                files: FakeFiles()
            ),
            usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(
                sqlite: sqlite, conversationsDirectories: { [path] }, cacheURL: cache
            ),
            pricing: {
                if let gate { await gate.wait() }
                return .empty
            }
        )
        return UsageFeature(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            cacheURL: directory.appendingPathComponent("usage.json"),
            historyURL: directory.appendingPathComponent("usage-history.json"),
            runtimes: { [provider] }
        )
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    @MainActor
    func testTurningOffDuringARefreshLeavesNoCache() async throws {
        let directory = try temporaryDirectory()
        let cache = directory.appendingPathComponent("scan.json")
        let gate = Gate()
        let usage = makeUsage(cache: cache, directory: directory, gate: gate)

        usage.setEnabled("antigravity", true)
        for _ in 0..<400 where !gate.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(gate.waiting, "setup: the refresh is under way")

        usage.setEnabled("antigravity", false)
        try await Task.sleep(for: .milliseconds(200))
        gate.open()
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    /// `runtimes` is nil once the feature stops, but the refresh still holds the provider.
    @MainActor
    func testTurningOffAfterTheFeatureStoppedLeavesNoCache() async throws {
        let directory = try temporaryDirectory()
        let cache = directory.appendingPathComponent("scan.json")
        let gate = Gate()
        let usage = makeUsage(cache: cache, directory: directory, gate: gate)

        usage.setEnabled("antigravity", true)
        for _ in 0..<400 where !gate.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(gate.waiting)

        usage.phase = .foreground
        usage.phase = .stopped
        usage.setEnabled("antigravity", false)
        try await Task.sleep(for: .milliseconds(200))
        gate.open()
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    @MainActor
    func testTurningOffThenOnWritesTheScanCacheAgain() async throws {
        let directory = try temporaryDirectory()
        let cache = directory.appendingPathComponent("scan.json")
        let usage = makeUsage(cache: cache, directory: directory, gate: nil)

        usage.setEnabled("antigravity", true)
        try await waitUntilCache(cache.path, exists: true)
        usage.setEnabled("antigravity", false)
        try await waitUntilCache(cache.path, exists: false)

        usage.setEnabled("antigravity", true)
        try await waitUntilCache(cache.path, exists: true)
    }
}

private func waitUntilCache(_ path: String, exists: Bool) async throws {
    for _ in 0..<400 {
        if FileManager.default.fileExists(atPath: path) == exists { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("cache exists == \(exists) did not happen")
}
