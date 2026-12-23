// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import TopdeckFeatures

/// Removes the hooks and files left by the retired agent event feature.
public struct AgentHookCleanup: Sendable {
    private let home: URL
    private let script: URL
    private let states: URL
    private let backups: URL
    private let socket: URL

    static let completedKey = "agentEventCleanupComplete"
    private static let scriptName = "topdeck-agent-hook"

    public init() {
        self.init(
            home: FileManager.default.homeDirectoryForCurrentUser,
            support: AppSupport.file(Self.scriptName).deletingLastPathComponent())
    }

    init(home: URL, support: URL) {
        self.home = home
        script = support.appending(path: Self.scriptName)
        states = support.appending(path: "Agents", directoryHint: .isDirectory)
        backups = support.appending(path: "Backups", directoryHint: .isDirectory)
        socket = support.appending(path: "agent.sock")
    }

    /// Failed or unreadable settings stay untouched and cause another attempt on the next launch.
    public func runIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: Self.completedKey) else { return }
        do {
            try removeHooks(at: home.appending(path: ".claude/settings.json"), name: "claude")
            try removeHooks(at: home.appending(path: ".codex/hooks.json"), name: "codex")
            for file in [script, socket, states] { try removeIfPresent(file) }
            defaults.set(true, forKey: Self.completedKey)
        } catch {
            return
        }
    }

    private func removeHooks(at file: URL, name: String) throws {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            let error = error as NSError
            if error.code == NSFileReadNoSuchFileError || (error.domain == NSPOSIXErrorDomain && error.code == ENOENT) {
                return
            }
            throw error
        }
        guard let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CleanupError.invalidSettings
        }
        let changed = Self.removing(from: settings)
        guard !NSDictionary(dictionary: changed).isEqual(to: settings) else { return }

        let fileManager = FileManager.default
        let permissions = try fileManager.attributesOfItem(atPath: file.path)[.posixPermissions]
        try fileManager.createDirectory(at: backups, withIntermediateDirectories: true)
        try data.write(to: backups.appending(path: "\(name)-\(file.lastPathComponent)"), options: .atomic)
        if name == "codex", changed.isEmpty {
            try fileManager.removeItem(at: file)
            return
        }
        let output = try JSONSerialization.data(
            withJSONObject: changed, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try output.write(to: file, options: .atomic)
        if let permissions { try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path) }
    }

    private func removeIfPresent(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            let error = error as NSError
            if error.code == NSFileNoSuchFileError || (error.domain == NSPOSIXErrorDomain && error.code == ENOENT) {
                return
            }
            throw error
        }
    }

    static func isOurs(_ handler: Any) -> Bool {
        ((handler as? [String: Any])?["command"] as? String)?.contains(scriptName) == true
    }

    static func removing(from settings: [String: Any]) -> [String: Any] {
        guard let events = settings["hooks"] as? [String: Any] else { return settings }
        var kept: [String: Any] = [:]
        for (event, value) in events {
            guard let groups = value as? [Any] else {
                kept[event] = value
                continue
            }
            let remaining = groups.compactMap { group -> Any? in
                guard var group = group as? [String: Any], let handlers = group["hooks"] as? [Any],
                    handlers.contains(where: isOurs)
                else { return group }
                let others = handlers.filter { !isOurs($0) }
                if others.isEmpty { return nil }
                group["hooks"] = others
                return group
            }
            if !remaining.isEmpty { kept[event] = remaining }
        }
        var settings = settings
        settings["hooks"] = kept.isEmpty ? nil : kept
        return settings
    }

    private enum CleanupError: Error {
        case invalidSettings
    }
}
