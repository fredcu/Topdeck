// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import TopdeckUsage

private struct Sandbox {
    let root: URL
    let home: URL
    let support: URL
    let defaults: UserDefaults
    let domain: String
    let cleanup: AgentHookCleanup

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "AgentCleanup-\(UUID().uuidString)")
        home = root.appending(path: "home", directoryHint: .isDirectory)
        support = root.appending(path: "support", directoryHint: .isDirectory)
        domain = "AgentHookCleanupTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: domain)!
        cleanup = AgentHookCleanup(home: home, support: support)
        try FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appending(path: ".codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: support.appending(path: "Agents"), withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: support.appending(path: "Backups"), withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: support.appending(path: "topdeck-agent-hook"))
        try Data().write(to: support.appending(path: "agent.sock"))
        try Data("session".utf8).write(to: support.appending(path: "Agents/session"))
        try Data("temporary".utf8).write(to: support.appending(path: "Agents/.temporary"))
    }

    func write(_ settings: [String: Any], to file: URL) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: file)
        return data
    }

    func settings(at file: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    func finish() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: domain)
    }
}

struct AgentHookCleanupTests {
    private func settings(tool: String) -> [String: Any] {
        let own = ["type": "command", "command": "'/tmp/Topdeck/topdeck-agent-hook' \(tool) waiting"]
        let other = ["type": "command", "command": "user-hook \(tool)"]
        return [
            "model": "preserved",
            "hooks": [
                "PermissionRequest": [["matcher": "", "hooks": [own, other]]],
                "UserPromptSubmit": [["hooks": [own]]],
            ],
        ]
    }

    private func commands(_ settings: [String: Any], event: String) throws -> [String] {
        let hooks = try #require(settings["hooks"] as? [String: Any])
        let groups = try #require(hooks[event] as? [[String: Any]])
        return try groups.flatMap { group in
            try #require(group["hooks"] as? [[String: Any]]).compactMap { $0["command"] as? String }
        }
    }

    @Test func removesBothHooksPreservesOtherSettingsPermissionsAndBackups() throws {
        let sandbox = try Sandbox()
        defer { sandbox.finish() }
        let claude = sandbox.home.appending(path: ".claude/settings.json")
        let codex = sandbox.home.appending(path: ".codex/hooks.json")
        let claudeData = try sandbox.write(settings(tool: "claude"), to: claude)
        let codexData = try sandbox.write(settings(tool: "codex"), to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: claude.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: codex.path)
        let keep = sandbox.support.appending(path: "Backups/owner-file")
        try Data("keep".utf8).write(to: keep)

        sandbox.cleanup.runIfNeeded(defaults: sandbox.defaults)

        #expect(try sandbox.settings(at: claude)["model"] as? String == "preserved")
        #expect(try commands(sandbox.settings(at: claude), event: "PermissionRequest") == ["user-hook claude"])
        #expect((try sandbox.settings(at: claude)["hooks"] as? [String: Any])?["UserPromptSubmit"] == nil)
        #expect(try commands(sandbox.settings(at: codex), event: "PermissionRequest") == ["user-hook codex"])
        #expect(try FileManager.default.attributesOfItem(atPath: claude.path)[.posixPermissions] as? Int == 0o640)
        #expect(try FileManager.default.attributesOfItem(atPath: codex.path)[.posixPermissions] as? Int == 0o600)
        #expect(try Data(contentsOf: sandbox.support.appending(path: "Backups/claude-settings.json")) == claudeData)
        #expect(try Data(contentsOf: sandbox.support.appending(path: "Backups/codex-hooks.json")) == codexData)
        #expect(FileManager.default.fileExists(atPath: keep.path), "Backups stays")
        #expect(!FileManager.default.fileExists(atPath: sandbox.support.appending(path: "topdeck-agent-hook").path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.support.appending(path: "agent.sock").path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.support.appending(path: "Agents").path))
        #expect(sandbox.defaults.bool(forKey: AgentHookCleanup.completedKey))
    }

    @Test func anEmptyCodexHookFileIsRemovedAfterItsBackup() throws {
        let sandbox = try Sandbox()
        defer { sandbox.finish() }
        let codex = sandbox.home.appending(path: ".codex/hooks.json")
        let own = ["type": "command", "command": "'/tmp/Topdeck/topdeck-agent-hook' codex waiting"]
        let original = try sandbox.write(["hooks": ["PermissionRequest": [["hooks": [own]]]]], to: codex)

        sandbox.cleanup.runIfNeeded(defaults: sandbox.defaults)

        #expect(!FileManager.default.fileExists(atPath: codex.path))
        #expect(try Data(contentsOf: sandbox.support.appending(path: "Backups/codex-hooks.json")) == original)
    }

    @Test func invalidSettingsStayUntouchedAndKeepTheHookUntilRetrySucceeds() throws {
        let sandbox = try Sandbox()
        defer { sandbox.finish() }
        let claude = sandbox.home.appending(path: ".claude/settings.json")
        let codex = sandbox.home.appending(path: ".codex/hooks.json")
        try Data("{ \"model\": ".utf8).write(to: claude)
        let codexData = try sandbox.write(settings(tool: "codex"), to: codex)

        sandbox.cleanup.runIfNeeded(defaults: sandbox.defaults)

        #expect(try String(contentsOf: claude, encoding: .utf8) == "{ \"model\": ")
        #expect(try Data(contentsOf: codex) == codexData)
        #expect(FileManager.default.fileExists(atPath: sandbox.support.appending(path: "topdeck-agent-hook").path))
        #expect(FileManager.default.fileExists(atPath: sandbox.support.appending(path: "Agents/.temporary").path))
        #expect(!sandbox.defaults.bool(forKey: AgentHookCleanup.completedKey))

        _ = try sandbox.write(["model": "preserved"], to: claude)
        sandbox.cleanup.runIfNeeded(defaults: sandbox.defaults)

        #expect(try commands(sandbox.settings(at: codex), event: "PermissionRequest") == ["user-hook codex"])
        #expect(!FileManager.default.fileExists(atPath: sandbox.support.appending(path: "topdeck-agent-hook").path))
        #expect(sandbox.defaults.bool(forKey: AgentHookCleanup.completedKey))
    }

    @Test func unreadableSettingsKeepTheHookAndAreRetriedOnLaunch() throws {
        let sandbox = try Sandbox()
        defer { sandbox.finish() }
        let claude = sandbox.home.appending(path: ".claude/settings.json")
        let original = try sandbox.write(settings(tool: "claude"), to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: claude.path)

        sandbox.cleanup.runIfNeeded(defaults: sandbox.defaults)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: claude.path)
        #expect(try Data(contentsOf: claude) == original)
        #expect(FileManager.default.fileExists(atPath: sandbox.support.appending(path: "topdeck-agent-hook").path))
        #expect(!sandbox.defaults.bool(forKey: AgentHookCleanup.completedKey))

        sandbox.cleanup.runIfNeeded(defaults: sandbox.defaults)
        #expect(try commands(sandbox.settings(at: claude), event: "PermissionRequest") == ["user-hook claude"])
        #expect(!FileManager.default.fileExists(atPath: sandbox.support.appending(path: "topdeck-agent-hook").path))
        #expect(sandbox.defaults.bool(forKey: AgentHookCleanup.completedKey))
    }
}
