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

/// The calls a delegate under test made, in order.
@MainActor
private final class LaunchSteps {
    enum Step: Equatable {
        case activateWatchLink
        case startBackgroundLaunch
    }

    var steps: [Step] = []

    func delegate() -> IOSAppDelegate {
        IOSAppDelegate(
            activateWatchLink: { self.steps.append(.activateWatchLink) },
            startBackgroundLaunch: { self.steps.append(.startBackgroundLaunch) })
    }
}

/// A foreground launch starts the Watch link's activation and leaves the launch sequence to the
/// capture surface (docs/plan/WP-30.md, failure rule 1).
@Test(arguments: [UIApplication.State.inactive, .active])
@MainActor func aForegroundLaunchActivatesTheWatchLinkOnly(state: UIApplication.State) {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: state))
    #expect(recorder.steps == [.activateWatchLink])
}

/// A background launch starts the Watch link's activation first, then the launch sequence.
@Test @MainActor func aBackgroundLaunchActivatesTheWatchLinkBeforeTheLaunchSequence() {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    #expect(delegate.handleDidFinishLaunching(applicationState: .background))
    #expect(recorder.steps == [.activateWatchLink, .startBackgroundLaunch])
}

/// UIKit's call starts the Watch link's activation before it returns.
@Test @MainActor func didFinishLaunchingActivatesTheWatchLinkBeforeItReturns() {
    let recorder = LaunchSteps()
    let delegate = recorder.delegate()
    let launched = delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil)
    #expect(launched)
    #expect(recorder.steps.first == .activateWatchLink)
    #expect(recorder.steps.filter { $0 == .activateWatchLink }.count == 1)
    let background = UIApplication.shared.applicationState == .background
    #expect(recorder.steps.contains(.startBackgroundLaunch) == background)
}

/// The app's own delegate, on the process's app, finishes launching in the test host.
@Test @MainActor func theAppsDelegateFinishesLaunching() {
    #expect(IOSAppDelegate().application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
}
