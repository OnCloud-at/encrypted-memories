import Foundation
import Testing

@testable import PhotosCore

private final class SnapshotCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// The saved "Use Cellular Data" setting that the backup and the thumbnail crawl both follow.
@Suite("Mobile data setting")
struct MobileDataSettingTests {
    private func isolatedDefaults() -> (defaults: UserDefaults, name: String) {
        let name = "mobile-data-setting-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func theSettingIsOffUntilThePersonTurnsItOn() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let setting = MobileDataSetting(defaults: defaults)
        #expect(!setting.isEnabled)
        defaults.set(true, forKey: AppSettingsKey.backupUsesMobileData)
        #expect(setting.isEnabled)
        defaults.set(false, forKey: AppSettingsKey.backupUsesMobileData)
        #expect(!setting.isEnabled)
    }

    @Test func theUpdatesFollowTheRuntimeAndEveryChangeOfTheSettingButNothingElse() async throws {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let runtime = LibraryRuntimeState()
        let delivered = SnapshotCounter()
        let setting = MobileDataSetting(defaults: defaults)
        let consumer = Task {
            for await _ in setting.updates(of: runtime) { delivered.increment() }
        }
        defer { consumer.cancel() }
        try await waitUntil { delivered.value == 1 }
        #expect(delivered.value == 1, "the current runtime state arrives first")

        defaults.set(true, forKey: AppSettingsKey.backupUsesMobileData)
        try await waitUntil { delivered.value == 2 }
        #expect(delivered.value == 2, "the person turned the setting on")

        defaults.set(true, forKey: AppSettingsKey.backupUsesMobileData)
        defaults.set("other", forKey: "another-setting")
        try await Task.sleep(for: .milliseconds(200))
        #expect(delivered.value == 2, "the same value and another setting change nothing")

        runtime.update { $0.thermalLevel = .serious }
        try await waitUntil { delivered.value == 3 }
        #expect(delivered.value == 3, "a runtime change arrives as before")

        defaults.set(false, forKey: AppSettingsKey.backupUsesMobileData)
        try await waitUntil { delivered.value == 4 }
        #expect(delivered.value == 4, "the person turned the setting off")
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("the condition did not hold within 5 s")
    }
}
