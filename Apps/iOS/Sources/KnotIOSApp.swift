import KnotCore
import SwiftUI
import UIKit

/// The iPhone and iPad app: a thin shell over KnotApp and KnotUI (docs/architecture.md §2).
/// It takes its environment and its context from the composition's one call, and starts the
/// launch sequence once the capture surface is on screen.
/// It launches straight into capture with the keyboard up, and the stream is one step away.
/// The iPad has the iPhone's layout from M1 on (docs/plan/WP-30.md).
///
/// Knot has one window on the iPad (assumption A36): the Info.plist's scene manifest allows
/// no second scene, and a hosted test reads that from the built app.
@main
struct KnotIOSApp: App {
    @UIApplicationDelegateAdaptor(IOSAppDelegate.self) private var appDelegate
    @State private var shell = Shell()

    var body: some Scene {
        WindowGroup {
            ShellView(shell: shell)
        }
    }
}

/// Ordered milestones recorded once during the process's real cold launch so hosted tests can
/// verify the launch sequence does not start before the capture surface appears on a foreground
/// launch (docs/plan/WP-30.md, failure rule 1).
@MainActor
final class ProcessLaunchTrace {
    enum Milestone: Equatable {
        case watchLinkActivated
        case windowSceneConnected
        case captureAppeared
        case launchSequenceStarted
    }

    static let shared = ProcessLaunchTrace()

    private(set) var milestones: [Milestone] = []

    func record(_ milestone: Milestone) {
        guard !milestones.contains(milestone) else { return }
        milestones.append(milestone)
    }
}

/// Receives the URL before SwiftUI chooses the first presentation, and starts the Watch link at
/// launch.
///
/// On every launch, in the foreground or the background, it starts the Watch link's session
/// activation before `application(_:didFinishLaunchingWithOptions:)` returns, so that a file the
/// Watch sent while Knot was not running has a delegate to reach before SwiftUI or the launch
/// sequence runs (`AppComposition.activateWatchLink()`). It does not wait for the activation.
///
/// In a scene-based app, `UIApplication.applicationState` can start as `.background` during
/// `didFinishLaunchingWithOptions` before UIKit connects a window scene — even on an ordinary
/// foreground launch. Starting the launch sequence immediately on `.background` would race ahead
/// of the capture sheet appearing (docs/plan/WP-30.md, failure rule 1). Instead, a `.background`
/// launch with no connected window scene waits briefly for UIKit to connect a window scene; if one
/// connects (new or restored), the fallback is cancelled and the capture surface owns starting
/// the launch sequence. If no window scene connects and the app remains in `.background` (such as
/// a WatchConnectivity or CloudKit background wake), the delegate starts the launch sequence.
@MainActor
final class IOSAppDelegate: NSObject, UIApplicationDelegate {
    private static let sceneConnectionGrace: Duration = .milliseconds(500)

    private let activateWatchLink: @MainActor () -> Void
    private let startBackgroundLaunch: @MainActor () -> Void
    private let onWindowSceneConnected: @MainActor () -> Void
    private let waitForSceneConnection: @MainActor () async -> Void
    private let currentApplicationState: @MainActor () -> UIApplication.State
    private let hasConnectedWindowScene: @MainActor () -> Bool
    private let notificationCenter: NotificationCenter
    private let isWindowSceneNotification: @MainActor (Notification) -> Bool
    private var windowSceneConnected = false
    private var observingSceneConnect = false
    private var backgroundLaunchToken = UUID()
    private var pendingBackgroundLaunch: Task<Void, Never>?
    private var lastBackgroundLaunch: Task<Void, Never>?

    /// The app's delegate, on the process's app.
    override convenience init() {
        self.init(
            activateWatchLink: {
                ProcessLaunchTrace.shared.record(.watchLinkActivated)
                Shell.processApp.activateWatchLink()
            },
            startBackgroundLaunch: {
                ProcessLaunchTrace.shared.record(.launchSequenceStarted)
                Task { _ = await Shell.processApp.runLaunchSequence() }
            },
            onWindowSceneConnected: {
                ProcessLaunchTrace.shared.record(.windowSceneConnected)
            })
    }

    /// A delegate whose launch steps and scene-connection checks a test gives.
    init(
        activateWatchLink: @escaping @MainActor () -> Void,
        startBackgroundLaunch: @escaping @MainActor () -> Void,
        onWindowSceneConnected: @escaping @MainActor () -> Void = {},
        waitForSceneConnection: @escaping @MainActor () async -> Void = {
            try? await Task.sleep(for: IOSAppDelegate.sceneConnectionGrace)
        },
        currentApplicationState: @escaping @MainActor () -> UIApplication.State = {
            UIApplication.shared.applicationState
        },
        hasConnectedWindowScene: @escaping @MainActor () -> Bool = {
            UIApplication.shared.connectedScenes.contains { $0.session.role == .windowApplication }
        },
        notificationCenter: NotificationCenter = .default,
        isWindowSceneNotification: @escaping @MainActor (Notification) -> Bool = { notification in
            (notification.object as? UIScene)?.session.role == .windowApplication
        }
    ) {
        self.activateWatchLink = activateWatchLink
        self.startBackgroundLaunch = startBackgroundLaunch
        self.onWindowSceneConnected = onWindowSceneConnected
        self.waitForSceneConnection = waitForSceneConnection
        self.currentApplicationState = currentApplicationState
        self.hasConnectedWindowScene = hasConnectedWindowScene
        self.notificationCenter = notificationCenter
        self.isWindowSceneNotification = isWindowSceneNotification
        super.init()
    }

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        handleDidFinishLaunching(applicationState: application.applicationState)
    }

    /// Starts the Watch link's activation synchronously, then defers starting the launch sequence
    /// until it is clear that no window scene is connecting.
    func handleDidFinishLaunching(applicationState: UIApplication.State) -> Bool {
        activateWatchLink()
        cancelPendingBackgroundLaunch()
        if hasConnectedWindowScene() {
            windowSceneConnected = true
            return true
        }
        guard applicationState == .background, !windowSceneConnected else { return true }
        scheduleBackgroundLaunchIfNoSceneConnects()
        return true
    }

    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if session.role == .windowApplication { windowSceneDidConnect() }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication { configuration.delegateClass = IOSSceneDelegate.self }
        return configuration
    }

    /// Cancels any deferred background launch once a window scene starts connecting.
    func windowSceneDidConnect() {
        windowSceneConnected = true
        cancelPendingBackgroundLaunch()
        onWindowSceneConnected()
    }

    /// Awaits completion of the most recent deferred background-launch check.
    func waitForPendingBackgroundLaunch() async {
        await lastBackgroundLaunch?.value
    }

    private func scheduleBackgroundLaunchIfNoSceneConnects() {
        startObservingSceneConnect()
        let token = UUID()
        backgroundLaunchToken = token
        let wait = waitForSceneConnection
        let task = Task { @MainActor [weak self] in
            await wait()
            guard let self, !Task.isCancelled, self.backgroundLaunchToken == token else { return }
            self.stopObservingSceneConnect()
            self.pendingBackgroundLaunch = nil
            guard !self.windowSceneConnected,
                self.currentApplicationState() == .background,
                !self.hasConnectedWindowScene()
            else { return }
            self.startBackgroundLaunch()
        }
        pendingBackgroundLaunch = task
        lastBackgroundLaunch = task
    }

    private func cancelPendingBackgroundLaunch() {
        backgroundLaunchToken = UUID()
        pendingBackgroundLaunch?.cancel()
        pendingBackgroundLaunch = nil
        stopObservingSceneConnect()
    }

    private func startObservingSceneConnect() {
        guard !observingSceneConnect else { return }
        observingSceneConnect = true
        notificationCenter.addObserver(
            self, selector: #selector(sceneWillConnect(_:)), name: UIScene.willConnectNotification, object: nil)
    }

    private func stopObservingSceneConnect() {
        guard observingSceneConnect else { return }
        observingSceneConnect = false
        notificationCenter.removeObserver(self, name: UIScene.willConnectNotification, object: nil)
    }

    @objc private func sceneWillConnect(_ notification: Notification) {
        guard isWindowSceneNotification(notification) else { return }
        windowSceneDidConnect()
    }
}

@MainActor
final class IOSSceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject {
    struct Connection: Equatable {
        let destination: SurfaceDestination?
    }

    @Published private(set) var connection: Connection?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if session.role == .windowApplication {
            ProcessLaunchTrace.shared.record(.windowSceneConnected)
        }
        let destination = options.urlContexts.lazy.compactMap { Shell.destination(for: $0.url) }.first
        connection = Connection(destination: destination)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        guard let destination = contexts.lazy.compactMap({ Shell.destination(for: $0.url) }).first else { return }
        Task { await Shell.open(destination) }
    }
}
