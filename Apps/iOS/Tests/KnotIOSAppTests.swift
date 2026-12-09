import Foundation
import Testing
import UIKit

@testable import Knot

/// Tests hosted in the iOS app, for what runs only there, such as `RecordingActivity`
/// (docs/architecture.md §5).
@Test @MainActor func appBuildsItsBody() {
    _ = KnotIOSApp().body
}

/// Knot has one window on the iPad (assumption A36). The built app's scene manifest allows no
/// second scene, and the running app says it does not support more than one.
@Test @MainActor func theBuiltAppAllowsOneSceneOnly() throws {
    let manifest = try #require(
        Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any])
    let multiple = try #require(manifest["UIApplicationSupportsMultipleScenes"] as? Bool)
    #expect(multiple == false)
    #expect(UIApplication.shared.supportsMultipleScenes == false)
}

/// On the host app's real cold foreground launch, Watch activation runs first, then the window
/// scene connects, then the capture surface appears, and only then does the launch sequence start
/// (docs/plan/WP-30.md, failure rule 1).
@Test @MainActor func aColdForegroundLaunchShowsCaptureBeforeStartingTheLaunchSequence() async throws {
    let reached = await waitOnMainActor("cold launch to reach launch sequence", limit: .seconds(5)) {
        ProcessLaunchTrace.shared.milestones.contains(.launchSequenceStarted)
    }
    #expect(reached)
    let milestones = ProcessLaunchTrace.shared.milestones
    let watchActivated = try #require(milestones.firstIndex(of: .watchLinkActivated))
    let sceneConnected = try #require(milestones.firstIndex(of: .windowSceneConnected))
    let captureAppeared = try #require(milestones.firstIndex(of: .captureAppeared))
    let launchStarted = try #require(milestones.firstIndex(of: .launchSequenceStarted))
    #expect(watchActivated < sceneConnected)
    #expect(sceneConnected < captureAppeared)
    #expect(captureAppeared < launchStarted)
}

@MainActor
private func waitOnMainActor(
    _ what: String, limit: Duration = .seconds(2), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        if ContinuousClock.now >= deadline {
            Issue.record("Waited \(limit) for \(what).", sourceLocation: sourceLocation)
            return false
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

/// Gate that lets a test control when `IOSAppDelegate`'s scene-connection wait finishes.
@MainActor
private final class LaunchSteps {
    enum Step: Equatable {
        case activateWatchLink
        case startBackgroundLaunch
        case windowSceneConnected
    }

    var steps: [Step] = []
    var applicationState: UIApplication.State = .background
    var windowSceneAlreadyConnected = false
    var waitCancelled = false
    let center = NotificationCenter()
    private var waitEntered = false
    private var waitContinuation: CheckedContinuation<Void, Never>?

    func delegate() -> IOSAppDelegate {
        IOSAppDelegate(
            activateWatchLink: { self.steps.append(.activateWatchLink) },
            startBackgroundLaunch: { self.steps.append(.startBackgroundLaunch) },
            onWindowSceneConnected: { self.steps.append(.windowSceneConnected) },
            waitForSceneConnection: { await self.pauseForSceneConnection() },
            currentApplicationState: { self.applicationState },
            hasConnectedWindowScene: { self.windowSceneAlreadyConnected },
            notificationCenter: center,
            isWindowSceneNotification: { ($0.userInfo?["isWindow"] as? Bool) == true })
    }

    func waitUntilDeferredCheckStarts() async {
        _ = await waitOnMainActor("deferred background check to start") {
            self.waitEntered
        }
    }

    func waitUntilDeferredCheckCancels() async -> Bool {
        await waitOnMainActor("deferred background check to cancel") {
            self.waitCancelled
        }
    }

    func finishWait() {
        let continuation = waitContinuation
        waitContinuation = nil
        continuation?.resume()
    }

    private func pauseForSceneConnection() async {
        waitEntered = true
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    waitCancelled = true
                    continuation.resume()
                } else {
                    waitContinuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.waitCancelled = true
                self.finishWait()
            }
        }
    }
}

/// A scene-based foreground cold launch can enter `didFinishLaunchingWithOptions` in `.background`
/// before UIKit connects a window scene. Watch activation runs synchronously, and connecting the
/// window scene cancels the background launch so the capture sheet starts it instead.
@Test @MainActor func aSceneConnectionCancelsDeferredBackgroundLaunch() async {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: .background))
    #expect(recorder.steps == [.activateWatchLink])
    await recorder.waitUntilDeferredCheckStarts()

    delegate.windowSceneDidConnect()
    let cancelled = await recorder.waitUntilDeferredCheckCancels()
    recorder.finishWait()
    await delegate.waitForPendingBackgroundLaunch()
    #expect(cancelled)
    #expect(recorder.steps == [.activateWatchLink, .windowSceneConnected])
}

/// A restored scene session may skip `configurationForConnecting` and post
/// `UIScene.willConnectNotification` directly. That notification must also cancel the deferred
/// background launch, while non-window scene notifications do not.
@Test @MainActor func aRestoredWindowSceneNotificationCancelsDeferredBackgroundLaunch() async {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: .background))
    await recorder.waitUntilDeferredCheckStarts()

    recorder.center.post(
        name: UIScene.willConnectNotification, object: nil, userInfo: ["isWindow": false])
    #expect(recorder.steps == [.activateWatchLink])

    recorder.center.post(
        name: UIScene.willConnectNotification, object: nil, userInfo: ["isWindow": true])
    let cancelled = await recorder.waitUntilDeferredCheckCancels()
    recorder.finishWait()
    await delegate.waitForPendingBackgroundLaunch()
    #expect(cancelled)
    #expect(recorder.steps == [.activateWatchLink, .windowSceneConnected])
}

/// A true background launch starts the Watch link synchronously before returning, and starts the
/// launch sequence once no window scene connects and the app stays in `.background`.
@Test @MainActor func aTrueBackgroundLaunchStartsTheLaunchSequenceWhenNoSceneConnects() async {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: .background))
    #expect(recorder.steps == [.activateWatchLink])
    await recorder.waitUntilDeferredCheckStarts()

    recorder.finishWait()
    await delegate.waitForPendingBackgroundLaunch()
    #expect(recorder.steps == [.activateWatchLink, .startBackgroundLaunch])
}

/// If a window scene appears in `connectedScenes` before the grace period ends, the delegate
/// leaves the launch sequence to the foreground UI even if no notification arrived.
@Test @MainActor func aConnectedWindowSceneAtGraceEndSkipsBackgroundLaunch() async {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: .background))
    await recorder.waitUntilDeferredCheckStarts()

    recorder.windowSceneAlreadyConnected = true
    recorder.finishWait()
    await delegate.waitForPendingBackgroundLaunch()
    #expect(recorder.steps == [.activateWatchLink])
}

/// If the app leaves `.background` before the grace period ends, the delegate leaves the launch
/// sequence to the foreground UI.
@Test(arguments: [UIApplication.State.inactive, .active])
@MainActor func leavingBackgroundCancelsDeferredBackgroundLaunch(finalState: UIApplication.State) async {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: .background))
    await recorder.waitUntilDeferredCheckStarts()

    recorder.applicationState = finalState
    recorder.finishWait()
    await delegate.waitForPendingBackgroundLaunch()
    #expect(recorder.steps == [.activateWatchLink])
}

/// A launch already in `.inactive` or `.active` activates the Watch link synchronously and never
/// schedules a background launch.
@Test(arguments: [UIApplication.State.inactive, .active])
@MainActor func aForegroundLaunchActivatesTheWatchLinkOnly(state: UIApplication.State) {
    let recorder = LaunchSteps()
    recorder.applicationState = state
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: state))
    #expect(recorder.steps == [.activateWatchLink])
}

/// UIKit's entry point activates the Watch link synchronously before returning and does not
/// schedule a background launch when a window scene is already connected.
@Test @MainActor func didFinishLaunchingActivatesTheWatchLinkBeforeItReturns() {
    let recorder = LaunchSteps()
    recorder.windowSceneAlreadyConnected = true
    let delegate = recorder.delegate()
    let launched = delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil)
    #expect(launched)
    #expect(recorder.steps == [.activateWatchLink])
}
