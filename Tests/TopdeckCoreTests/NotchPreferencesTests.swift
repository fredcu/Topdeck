// SPDX-License-Identifier: MIT
import CoreGraphics
import Foundation
import Testing

@testable import TopdeckCore

@MainActor
struct NotchPreferencesTests {
    /// A throwaway defaults domain per test.
    private let defaults = UserDefaults(suiteName: "NotchPreferencesTests.\(UUID().uuidString)")!
    /// Every tab except those that start off.
    private let defaultTabs = FeatureID.allCases.filter { !NotchPreferences.offByDefault.contains($0) }

    @Test func everythingIsEnabledOnOneDisplayByDefault() {
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.enabledFeatures == defaultTabs)
        #expect(!preferences.showOnAllDisplays)
        #expect(preferences.showsVolume && preferences.showsBattery)
        #expect(!preferences.replacesVolumeDisplay && !preferences.showsAccessoryBattery)
    }

    @Test func choicesPersistAcrossLaunches() {
        let first = NotchPreferences(defaults: defaults)
        first.setEnabled(.media, false)
        first.showOnAllDisplays = true
        first.showsBattery = false

        let second = NotchPreferences(defaults: defaults)
        #expect(!second.isEnabled(.media))
        #expect(second.enabledFeatures == defaultTabs.filter { $0 != .media })
        #expect(second.showOnAllDisplays)
        #expect(!second.showsBattery)
    }

    @Test func unknownStoredFeaturesAreIgnored() {
        defaults.set(["notes", "agents", "a-feature-from-the-future"], forKey: "disabledFeatures")
        defaults.set(["agents", "usage", "notes"], forKey: "seenFeatures")
        let preferences = NotchPreferences(defaults: defaults)
        let disabled = preferences.disabledFeatures
        #expect(disabled == Set([.notes]).union(NotchPreferences.offByDefault))
        #expect(preferences.isEnabled(.usage), "the old Agents feature does not disable usage")
        #expect(defaults.stringArray(forKey: "seenFeatures") == FeatureID.allCases.map(\.rawValue))
    }

    @Test func spacesStartInTheirDefaultOrderAllShown() {
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.spaceOrder == [.now, .shelf, .clipboard, .tools, .agents, .mac])
        #expect(preferences.spaceSet.spaces == SpaceID.defaultOrder)
    }

    @Test func aStoredOrderWithThePlanSpaceLoadsCleanly() {
        defaults.set(["now", "shelf", "plan", "agents", "mac", "tools"], forKey: "spaceOrder")
        defaults.set(["plan", "mac"], forKey: "hiddenSpaces")
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.spaceOrder == [.now, .shelf, .agents, .mac, .tools, .clipboard])
        #expect(preferences.hiddenSpaces == [.mac])
        #expect(preferences.spaceSet.spaces == [.now, .shelf, .agents, .tools, .clipboard])
    }

    @Test func aStoredStashBecomesShelfAndClipboardInItsPlace() {
        defaults.set(["tools", "now", "stash", "agents", "mac"], forKey: "spaceOrder")
        defaults.set(["stash"], forKey: "hiddenSpaces")
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.spaceOrder == [.tools, .now, .shelf, .clipboard, .agents, .mac])
        #expect(preferences.hiddenSpaces == [.shelf, .clipboard], "hidden Stash hides both")
        #expect(preferences.spaceSet.spaces == [.tools, .now, .agents, .mac])
    }

    @Test func aDetailChosenOutsideItsSpaceChangesNothing() {
        var state = NotchState()
        _ = state.handle(.show)
        _ = state.handle(.clicked)
        let before = state
        _ = state.handle(.openDetail(.storage))  // Storage is a screen over Mac; Now is open
        #expect(state.detail == before.detail && state.presentation == before.presentation)
    }

    @Test func aStoredFeatureListWithTasksLoadsCleanly() {
        defaults.set(["tasks", "notes"], forKey: "disabledFeatures")
        defaults.set(FeatureID.allCases.map(\.rawValue) + ["tasks"], forKey: "seenFeatures")
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.disabledFeatures == [.notes])
        #expect(preferences.isEnabled(.weather) && preferences.isEnabled(.calendar), "weather starts on")
    }

    @Test func spacesMoveAndKeepTheirPlaceWhileHidden() {
        let preferences = NotchPreferences(defaults: defaults)
        preferences.moveSpace(.tools, to: 1)
        #expect(preferences.spaceSet.spaces == [.now, .tools, .shelf, .clipboard, .agents, .mac])
        preferences.setSpace(.shelf, hidden: true)
        #expect(preferences.spaceSet.spaces == [.now, .tools, .clipboard, .agents, .mac])
        preferences.moveSpace(.mac, to: 99)
        preferences.moveSpace(.agents, to: -4)
        #expect(preferences.spaceOrder == [.agents, .now, .tools, .shelf, .clipboard, .mac], "the hidden shelf stayed")
        preferences.setSpace(.shelf, hidden: false)
        let reopened = NotchPreferences(defaults: defaults)
        #expect(
            reopened.spaceSet.spaces == [.agents, .now, .tools, .shelf, .clipboard, .mac],
            "order and visibility persist")
    }

    @Test func theLastSpaceOnShowCannotBeHidden() {
        let preferences = NotchPreferences(defaults: defaults)
        for space in SpaceID.allCases { preferences.setSpace(space, hidden: true) }
        #expect(preferences.spaceSet.spaces == [.mac], "the last one asked to hide stays")
        #expect(preferences.hiddenSpaces == Set(SpaceID.allCases).subtracting([.mac]))
    }

    @Test func aSpaceWithNothingOnIsHidden() {
        let preferences = NotchPreferences(defaults: defaults)
        for feature in SpaceID.tools.features { preferences.setEnabled(feature, false) }
        #expect(
            preferences.spaceSet.spaces == [.now, .shelf, .clipboard, .agents, .mac],
            "capture, timer and shortcuts are off")
        preferences.setEnabled(.timer, true)
        #expect(preferences.spaceSet.spaces.contains(.tools))
    }

    @Test func aSpaceAddedByAnUpdateJoinsTheEndOfACustomOrder() {
        defaults.set(["tools", "now", "a-space-from-the-future", "tools"], forKey: "spaceOrder")
        let order = NotchPreferences(defaults: defaults).spaceOrder
        #expect(order.prefix(2) == [.tools, .now])
        #expect(Array(order.dropFirst(2)) == SpaceID.allCases.filter { $0 != .tools && $0 != .now })
        #expect(!NotchPreferences(defaults: defaults, unavailable: [.usage]).enabledFeatures.contains(.usage))
    }

    @Test func resetRestoresTheDefaults() {
        let preferences = NotchPreferences(defaults: defaults)
        preferences.moveSpace(.tools, to: 0)
        preferences.setSpace(.mac, hidden: true)
        preferences.setEnabled(.shelf, false)
        preferences.showOnAllDisplays = true
        preferences.resizeExpanded(to: CGSize(width: 800, height: 400))
        preferences.setEnabled(.notes, false)
        preferences.replacesVolumeDisplay = true
        preferences.reset()
        #expect(preferences.enabledFeatures == defaultTabs)
        #expect(preferences.spaceOrder == SpaceID.defaultOrder && preferences.hiddenSpaces.isEmpty)
        #expect(preferences.expandedSize == NotchPreferences.defaultExpandedSize)
        #expect(!preferences.replacesVolumeDisplay)
        #expect(!NotchPreferences(defaults: defaults).showOnAllDisplays)
    }

    @Test func theNotchSizePersistsWithinItsLimits() {
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.expandedSize == CGSize(width: 700, height: 430), "the deck's default size")
        preferences.resizeExpanded(to: CGSize(width: 800, height: 380))
        #expect(NotchPreferences(defaults: defaults).expandedSize == CGSize(width: 800, height: 380))
        preferences.resizeExpanded(to: CGSize(width: 5000, height: 10))
        #expect(preferences.expandedSize == CGSize(width: 900, height: 340))
        defaults.set([10.0, 9999.0], forKey: "deckSize")  // a hand-edited value is clamped too
        #expect(NotchPreferences(defaults: defaults).expandedSize == CGSize(width: 620, height: 560))
    }

    @Test func aSizeFromTheOldNotchIsLeftBehind() {
        defaults.set([460.0, 290.0], forKey: "expandedSize")
        #expect(NotchPreferences(defaults: defaults).expandedSize == NotchPreferences.defaultExpandedSize)
    }

    @Test func theAnimationStylePersistsAndFallsBackToSpring() {
        #expect(NotchPreferences(defaults: defaults).animationStyle == .spring)
        NotchPreferences(defaults: defaults).animationStyle = .jelly
        #expect(NotchPreferences(defaults: defaults).animationStyle == .jelly)
        defaults.set("wobbly-from-the-future", forKey: "animationStyle")
        #expect(NotchPreferences(defaults: defaults).animationStyle == .spring)
    }

    @Test func theNotchShortcutStartsAsControlOptionOAndCanBeChangedOrCleared() {
        #expect(NotchPreferences(defaults: defaults).notchShortcut?.display == "⌃⌥O")
        #expect(NotchPreferences(defaults: defaults).clipboardShortcut?.display == "⌃⌥V")
        let command = KeyShortcut(keyCode: 49, modifiers: KeyShortcut.command | KeyShortcut.shift, key: "Space")
        NotchPreferences(defaults: defaults).notchShortcut = command
        #expect(NotchPreferences(defaults: defaults).notchShortcut == command)
        #expect(command.display == "⇧⌘Space", "modifiers read in the order menus show them")
        let cleared = NotchPreferences(defaults: defaults)
        cleared.notchShortcut = nil
        #expect(NotchPreferences(defaults: defaults).notchShortcut == nil, "cleared stays cleared")
        cleared.reset()
        #expect(NotchPreferences(defaults: defaults).notchShortcut == NotchPreferences.defaultNotchShortcut)
    }

    @Test func displaysWithoutANotchGetOneUnlessThePillIsPicked() {
        let preferences = NotchPreferences(defaults: defaults)
        #expect(preferences.notchlessStyle(for: "studio-display") == .notch)
        preferences.setNotchlessStyle(.pill, for: "studio-display")
        #expect(NotchPreferences(defaults: defaults).notchlessStyle(for: "studio-display") == .pill)
        #expect(NotchPreferences(defaults: defaults).notchlessStyle(for: "another-display") == .notch)
        preferences.reset()
        #expect(NotchPreferences(defaults: defaults).notchlessStyle(for: "studio-display") == .notch)
    }

    @Test func plusAndMinusResizeInProportion() {
        let preferences = NotchPreferences(defaults: defaults)
        var larger: [CGSize] = []
        while let next = preferences.expandedSizeStep(larger: true) {
            preferences.resizeExpanded(to: next)
            larger.append(preferences.expandedSize)
        }
        #expect(larger.map(\.width) == [770, 840, 896], "+ stops at the largest size")
        var smaller: [CGSize] = []
        while let next = preferences.expandedSizeStep(larger: false) {
            preferences.resizeExpanded(to: next)
            smaller.append(preferences.expandedSize)
        }
        #expect(smaller.map(\.width) == [840, 770, 700, 620], "− steps back down")
        #expect(smaller.last == NotchPreferences.minimumExpandedSize)

        let steps = NotchPreferences.expandedSizeSteps
        let aspect = NotchPreferences.defaultExpandedSize.width / NotchPreferences.defaultExpandedSize.height
        for step in steps.dropFirst() {
            #expect(abs(step.width / step.height - aspect) < 0.01, "the height follows the width")
        }
        #expect(steps.allSatisfy { NotchPreferences.clamped($0) == $0 }, "every step is within the limits")
    }

    @Test func observersRerunAfterEveryChange() async throws {
        let preferences = NotchPreferences(defaults: defaults)
        var seen: [[FeatureID]] = []
        observeContinuously { seen.append(preferences.enabledFeatures) }
        preferences.setEnabled(.weather, false)
        #expect(await eventually { seen.count == 2 })
        preferences.setEnabled(.weather, true)
        #expect(await eventually { seen.count == 3 })
        #expect(seen.last == defaultTabs)
    }
}
