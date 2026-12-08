import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotUI

/// Settings (docs/product-spec.md §11), the player, and the theme layer.
@MainActor
@Suite struct SettingsAndThemeTests {
    @Test func theRowsFollowTheDevice() async {
        let rig = StoreRig()
        let phone = SettingsViewModel(environment: rig.environment, context: rig.context(), platform: .iPhone)
        await phone.load()
        #expect(phone.isAvailable)
        #expect(phone.rows == [.appendWindow, .cleanup, .englishVariant, .exportAll, .recentlyDeleted, .about])

        let mac = SettingsViewModel(
            environment: rig.environment, context: rig.context(sync: .available(signedInToICloud: true)),
            platform: .mac)
        await mac.load()
        #expect(
            mac.rows == [
                .appendWindow, .cleanup, .englishVariant, .sync, .hotkey, .launchAtLogin, .commandLineAccess,
                .exportAll, .recentlyDeleted, .about,
            ])
        #expect(mac.hotkeyText == "Not chosen")
    }

    @Test func hotkeyUsesReadableVirtualKeyLabels() async throws {
        let cases: [(UInt16, Hotkey.Modifiers, Bool, String)] = [
            (0x31, .option, false, "⌥Space"),
            (0x61, [], true, "F6"),
            (0x24, .control, false, "⌃Return"),
            (0x7B, .command, false, "⌘←"),
            (0xFF, .command, false, "⌘Key 255"),
        ]
        for (code, modifiers, isFunctionKey, label) in cases {
            var settings = Settings.defaults
            settings.hotkey = try Hotkey(
                keyCode: code, modifiers: modifiers, isFunctionKey: isFunctionKey, takenByAnotherApp: false)
            let rig = StoreRig(settings: settings)
            let model = SettingsViewModel(environment: rig.environment, context: rig.context(), platform: .mac)
            await model.load()
            #expect(model.hotkeyText == label)
        }
        // Printable keys follow the active keyboard layout (for example, QWERTZ maps 0x10 to Z).
        #expect(SettingsViewModel.hotkeyLabel(0x10, translatePrintable: { $0 == 0x10 ? "Z" : nil }) == "Z")
        // Special keys stay layout-independent even if a layout translator returns another character.
        #expect(SettingsViewModel.hotkeyLabel(0x31, translatePrintable: { _ in "X" }) == "Space")
        #expect(SettingsViewModel.hotkeyLabel(0x61, translatePrintable: { _ in "X" }) == "F6")
        // Non-macOS or unavailable layouts fall back to ANSI labels.
        #expect(SettingsViewModel.hotkeyLabel(0x28, translatePrintable: { _ in nil }) == "K")
        #expect(SettingsViewModel.hotkeyLabel(0x1D, translatePrintable: { _ in nil }) == "0")
        #expect(SettingsViewModel.hotkeyLabel(0x2C, translatePrintable: { _ in nil }) == "/")
    }

    @Test func aChangeIsSavedWhole() async throws {
        let rig = StoreRig()
        let model = SettingsViewModel(environment: rig.environment, context: rig.context(), platform: .iPhone)
        await model.load()
        await model.setAppendWindow(minutes: 0)
        #expect(model.appendWindowText == "Off: every capture is its own note")
        await model.setCleanupEnabled(false)
        await model.setEnglishVariant(.locale("en_GB"))
        let saved = try await rig.settings.load()
        #expect(saved.appendWindow == .off)
        #expect(saved.cleanupEnabled == false)
        #expect(saved.englishVariant == .locale("en_GB"))
        // Mac rows do nothing on a phone, and sync waits for a build that can sync.
        await model.setCommandLineAccess(true)
        await model.setSyncEnabled(true)
        #expect(try await rig.settings.load().commandLineAccess == false)
        #expect(try await rig.settings.load().syncEnabled == nil)
    }

    @Test(arguments: [
        (Bool?.none, SyncStatus.idle(lastSuccess: nil), SyncAvailability.available(signedInToICloud: false), true),
        (nil, .fetching, .available(signedInToICloud: false), true),
        (nil, .failed(KnotError.syncFinal.code), .available(signedInToICloud: false), true),
        (nil, .failed(KnotError.syncQuotaExceeded.code), .available(signedInToICloud: false), true),
        (nil, .failed(KnotError.syncSignedOut.code), .available(signedInToICloud: true), false),
        (nil, .paused(.signedOut), .available(signedInToICloud: true), false),
        (nil, .paused(.accountChanged), .available(signedInToICloud: false), true),
        (nil, .off, .available(signedInToICloud: true), true),
        (nil, .off, .available(signedInToICloud: false), false),
        (nil, .off, .notInThisBuild, false),
        (false, .fetching, .available(signedInToICloud: true), false),
        (true, .off, .available(signedInToICloud: false), true),
        (true, .failed(KnotError.syncSignedOut.code), .available(signedInToICloud: false), true),
        (true, .paused(.signedOut), .available(signedInToICloud: false), true),
    ])
    func syncToggleFollowsPreferenceThenStatusThenAvailability(
        preference: Bool?, status: SyncStatus, availability: SyncAvailability, expected: Bool
    ) async {
        var settings = Settings.defaults
        settings.syncEnabled = preference
        let rig = StoreRig(settings: settings)
        rig.environment.sync = ReportedSyncStatus(status: status)
        let model = SettingsViewModel(
            environment: rig.environment, context: rig.context(sync: availability), platform: .iPhone)
        await model.load()
        await model.observeSync()

        #expect(model.syncState == SettingsSyncState(status))
        #expect(model.isSyncEnabled == expected)
    }

    @Test func signedOutPauseShowsNoAccountAndOffToggleWhenPreferenceIsUnset() async {
        let rig = StoreRig()
        rig.environment.sync = ReportedSyncStatus(status: .paused(.signedOut))
        let model = SettingsViewModel(
            environment: rig.environment, context: rig.context(sync: .available(signedInToICloud: false)),
            platform: .iPhone)
        await model.load()
        await model.observeSync()

        #expect(model.settings.syncEnabled == nil)
        #expect(model.syncState == .noAccount)
        #expect(!model.isSyncEnabled)
    }

    @Test func turningOffAutomaticallyEnabledSyncPersistsTheChoice() async throws {
        let rig = StoreRig()
        rig.environment.sync = ReportedSyncStatus(status: .fetching)
        let model = SettingsViewModel(
            environment: rig.environment, context: rig.context(sync: .available(signedInToICloud: true)),
            platform: .iPhone)
        await model.load()
        await model.observeSync()
        #expect(model.settings.syncEnabled == nil)
        #expect(model.syncState == .syncing)
        #expect(model.isSyncEnabled)

        await model.setSyncEnabled(false)

        #expect(try await rig.settings.load().syncEnabled == false)
        #expect(model.settings.syncEnabled == false)
        #expect(!model.isSyncEnabled)
    }

    @Test(arguments: [
        (EnglishVariant.followRegion, "Follow the region"),
        (.locale("en_US"), "US"),
        (.locale("en_GB"), "UK"),
        (.locale("en_AU"), "Australia"),
    ])
    func regionalChoicesUseShortLabels(_ variant: EnglishVariant, expected: String) {
        #expect(SettingsViewModel.label(of: variant, locale: Locale(identifier: "en_US")) == expected)
    }

    @Test func aFailedSaveLeavesTheSettingsAsTheyWere() async throws {
        let rig = StoreRig()
        let model = SettingsViewModel(environment: rig.environment, context: rig.context(), platform: .mac)
        await model.load()
        rig.settings.failNextSaves(with: KnotError.writeFailed)
        await model.setLaunchAtLogin(true)
        #expect(model.saveProblem == KnotError.writeFailed.code)
        #expect(model.settings.launchAtLogin == false)
        await model.setLaunchAtLogin(true)
        #expect(model.saveProblem == nil)
        #expect(model.settings.launchAtLogin == true)
    }

    @Test func unreadableSettingsShowTheDefaultsAndChangeNothing() async {
        var environment = AppEnvironment.unavailable
        environment.settings = UnavailableSettingsStore()
        let model = SettingsViewModel(
            environment: environment, context: UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild),
            platform: .iPad)
        await model.load()
        #expect(!model.isAvailable)
        #expect(model.settings == .defaults)
        await model.setAppendWindow(minutes: 10)
        #expect(model.settings.appendWindow == .default)
    }

    @Test func cleanupSaysWhyItCannotRun() async {
        let rig = StoreRig()
        let cleaner = ScriptedCleaner(availability: .unavailable(.appleIntelligenceOff))
        var environment = rig.environment
        environment.cleaner = cleaner
        let model = SettingsViewModel(environment: environment, context: rig.context(), platform: .iPhone)
        await model.load()
        #expect(model.cleanupNote == "Turn on Apple Intelligence to clean up transcripts.")
        cleaner.setAvailability(.available)
        await model.load()
        #expect(model.cleanupNote == nil)
    }

    @Test func withLiveActivitiesOffSettingsSaysTheLockScreenOpensKnot() async {
        let rig = StoreRig()
        let off = SettingsViewModel(
            environment: rig.environment, context: rig.context(), platform: .iPhone, liveActivitiesEnabled: false)
        #expect(off.lockScreenNote?.contains("opens Knot") == true)
        let on = SettingsViewModel(
            environment: rig.environment, context: rig.context(), platform: .iPhone, liveActivitiesEnabled: true)
        #expect(on.lockScreenNote == nil)
        let mac = SettingsViewModel(
            environment: rig.environment, context: rig.context(), platform: .mac, liveActivitiesEnabled: false)
        #expect(mac.lockScreenNote == nil)
    }

    @Test func thePlayerPlaysAndPauses() async throws {
        let player = FakeAudioPlayer()
        let file = URL(filePath: "/synthetic/recording.m4a")
        player.script(file, length: .seconds(42))
        let model = PlayerViewModel(player: player)
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        await model.toggle(file)
        #expect(await eventually("the player to play") { model.isPlaying })
        await model.toggle(file)
        #expect(await eventually("the player to pause") { !model.isPlaying })
        #expect(model.position.of == .seconds(42))
    }

    @Test func reduceMotionTurnsEveryAnimationOff() {
        for kind in MotionKind.allCases {
            #expect(Theme.placeholder.motion.animation(for: kind, reduceMotion: true) == nil)
            #expect(Theme.placeholder.motion.animation(for: kind, reduceMotion: false) != nil)
        }
    }

    @Test func clockTextReadsAsMinutesAndSeconds() {
        #expect(ClockText.of(.seconds(42)) == "0:42")
        #expect(ClockText.of(.seconds(725)) == "12:05")
        #expect(ClockText.of(.seconds(3723)) == "1:02:03")
    }

    @Test func liveEntryPointIsDeclared() {
        #expect(String(reflecting: KnotUILive.self) == "KnotUI.KnotUILive")
    }
}

private struct ReportedSyncStatus: SyncEngine {
    let status: SyncStatus

    func statusUpdates() -> AsyncStream<SyncStatus> {
        AsyncStream { continuation in
            continuation.yield(status)
            continuation.finish()
        }
    }

    func start() async {}
    func stop() async {}
    func syncNow() async throws(KnotError) {}
    func answer(_ question: SyncQuestion, _ answer: SyncAnswer) async {}
}

@Test(arguments: [
    (SyncStatus.off, SettingsSyncState.off),
    (.fetching, .syncing),
    (.sending(remaining: 2), .syncing),
    (.failed(KnotError.syncQuotaExceeded.code), .storageFull),
    (.failed(KnotError.syncSignedOut.code), .noAccount),
    (.paused(.signedOut), .noAccount),
    (.paused(.accountChanged), .error),
    (.failed(KnotError.syncFinal.code), .error),
])
func settingsShowsTheStatusTheSyncEngineReports(status: SyncStatus, expected: SettingsSyncState) {
    #expect(SettingsSyncState(status) == expected)
}

#if !os(watchOS)
    @MainActor @Test func onlyIntentionalZoneLossMakesKeepingSyncPausedProminent() {
        #expect(SyncPresentation.prefersKeepingSyncPaused(for: .zoneRemoved(.purged)))
        #expect(SyncPresentation.prefersKeepingSyncPaused(for: .zoneRemoved(.encryptedDataReset)))
        #expect(!SyncPresentation.prefersKeepingSyncPaused(for: .zoneRemoved(.deleted)))
        #expect(!SyncPresentation.prefersKeepingSyncPaused(for: .accountChanged))
    }
#endif
