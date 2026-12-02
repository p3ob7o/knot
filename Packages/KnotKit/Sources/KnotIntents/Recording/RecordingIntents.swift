#if os(iOS) || os(macOS) || os(watchOS)
    import AppIntents
    import Foundation
    import KnotCore

    #if os(iOS)
        import AVFAudio
        import UIKit

        /// The toggle's Boolean describes what the control showed. Only the engine decides
        /// whether this press starts or stops a recording (SP-1 row 9).
        public struct ToggleRecordingIntent: SetValueIntent, AudioRecordingIntent, LiveActivityIntent,
            LongRunningIntent, CancellableIntent, KnotEnvironmentReading
        {
            public static var title: LocalizedStringResource { "Toggle Recording" }
            public static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
            public static var allowedExecutionTargets: ExecutionTargets { [.main] }

            @Parameter(title: "Recording") public var value: Bool
            @Dependency(default: KnotIntentEnvironment.unavailable) public var knot: KnotIntentEnvironment
            private var services = RecordingIntentServices()

            public init() {}

            public init(value: Bool) { self.value = value }

            init(manager: AppDependencyManager, services: RecordingIntentServices = .init()) {
                _knot = Dependency(manager: manager, default: KnotIntentEnvironment.unavailable)
                self.services = services
            }

            public func perform() async throws -> some ReturnsValue<Never> {
                try await performRecordingPress(.toggle, services: services)
                return .result()
            }
        }
    #endif

    public struct StartRecordingIntent: AppIntent, KnotEnvironmentReading {
        public static var title: LocalizedStringResource { "Start Recording" }
        public static var allowedExecutionTargets: ExecutionTargets { [.main] }
        public static var supportedModes: IntentModes {
            #if os(iOS)
                [.background, .foreground(.dynamic)]
            #elseif os(watchOS)
                // SP-2 requires a foreground handoff to the Watch app's recorder.
                [.foreground(.immediate)]
            #else
                .foreground(.immediate)
            #endif
        }

        @Dependency(default: KnotIntentEnvironment.unavailable) public var knot: KnotIntentEnvironment
        #if os(iOS)
            private var services = RecordingIntentServices()
        #endif

        public init() {}

        #if os(iOS)
            init(manager: AppDependencyManager, services: RecordingIntentServices = .init()) {
                _knot = Dependency(manager: manager, default: KnotIntentEnvironment.unavailable)
                self.services = services
            }
        #else
            init(manager: AppDependencyManager) {
                _knot = Dependency(manager: manager, default: KnotIntentEnvironment.unavailable)
            }
        #endif

        public func perform() async throws -> some ReturnsValue<Never> {
            #if os(iOS)
                try await performRecordingPress(.start, services: services)
            #elseif os(watchOS)
                try await WatchRecordingAction.start.perform(using: intentEnvironment().watchRecording)
            #else
                let environment = try intentEnvironment()
                await environment.surfaces.open(.capture)
                _ = try await IntentFailure.ports { () async throws(KnotError) in
                    try await pressRecording(.start, in: environment)
                }
            #endif
            return .result()
        }
    }

    public struct StopRecordingIntent: AppIntent, KnotEnvironmentReading {
        public static var title: LocalizedStringResource { "Stop Recording" }
        public static var allowedExecutionTargets: ExecutionTargets { [.main] }
        public static var supportedModes: IntentModes { .background }

        @Dependency(default: KnotIntentEnvironment.unavailable) public var knot: KnotIntentEnvironment
        #if os(iOS)
            private var runner: (any BackgroundRunner)?
        #endif

        public init() {}

        init(manager: AppDependencyManager) {
            _knot = Dependency(manager: manager, default: KnotIntentEnvironment.unavailable)
        }

        #if os(iOS)
            init(manager: AppDependencyManager, runner: any BackgroundRunner) {
                self.init(manager: manager)
                self.runner = runner
            }
        #endif

        public func perform() async throws -> some ReturnsValue<Never> {
            let environment = try intentEnvironment()
            #if os(iOS)
                let outcome = try await knot.recordingTransition.perform {
                    try await IntentFailure.ports { () async throws(KnotError) in
                        try await pressRecording(.stop, in: environment)
                    }
                }
                await drainAfterStop(outcome, in: environment, runner: runner)
            #elseif os(watchOS)
                try await WatchRecordingAction.stop.perform(using: environment.watchRecording)
            #else
                _ = try await IntentFailure.ports { () async throws(KnotError) in
                    try await pressRecording(.stop, in: environment)
                }
            #endif
            return .result()
        }
    }

    #if os(iOS)
        extension StartRecordingIntent: AudioRecordingIntent, LiveActivityIntent, LongRunningIntent, CancellableIntent {
        }
        extension StopRecordingIntent: LiveActivityIntent, LongRunningIntent, CancellableIntent {}

        /// Tests supply permission, confirmation and a grant without contacting system daemons.
        struct RecordingIntentServices: Sendable {
            var hasMicrophonePermission: @Sendable () -> Bool = {
                AVAudioApplication.shared.recordPermission == .granted
            }
            var requestMicrophonePermission: @Sendable () async -> Bool = {
                await AVAudioApplication.requestRecordPermission()
            }
            var confirmForeground: (@Sendable () async throws -> Void)?
            // The lifecycle port can initially report foreground on a locked cold launch.
            var isApplicationActive: @MainActor @Sendable () -> Bool = {
                UIApplication.shared.applicationState == .active
            }
            var runner: (any BackgroundRunner)?
            var waitForActivationCheck: @Sendable () async throws -> Void = {
                try await Task.sleep(for: .milliseconds(50))
            }

            func isActive(in environment: AppEnvironment) async -> Bool {
                await isApplicationActive() && environment.lifecycle.isInForeground
            }

            func waitUntilActive(in environment: AppEnvironment) async throws {
                // Check both sources for up to five seconds. The lifecycle port can initially
                // report foreground even while UIKit is inactive on a locked launch.
                for _ in 0..<100 {
                    try Task.checkCancellation()
                    if await isActive(in: environment) { return }
                    try await waitForActivationCheck()
                }
                try Task.checkCancellation()
                guard await isActive(in: environment) else {
                    throw IntentFailure(.knot(KnotError.appNotInForeground))
                }
            }
        }

        extension KnotEnvironmentReading where Self: LongRunningIntent & CancellableIntent {
            fileprivate func performRecordingPress(
                _ action: PressAction, services: RecordingIntentServices
            ) async throws {
                let environment = try intentEnvironment()
                let outcome = try await knot.recordingTransition.perform {
                    try await recordingPressOutcome(action, in: environment, services: services)
                }
                await drainAfterStop(outcome, in: environment, runner: services.runner)
            }

            private func recordingPressOutcome(
                _ action: PressAction, in environment: AppEnvironment, services: RecordingIntentServices
            ) async throws -> RecordingPressOutcome {
                let active = await services.isActive(in: environment)
                let canStartInBackground = environment.recordingActivity.isEnabled && services.hasMicrophonePermission()
                if active || canStartInBackground {
                    do {
                        return try await pressRecording(action, in: environment)
                    } catch
                        where error.code == KnotError.appNotInForeground.code
                        || error.code == KnotError.microphonePermissionRefused.code
                    {
                        // A background attempt can lose its activity or permission before start.
                    } catch {
                        throw IntentFailure(.knot(error))
                    }
                } else if action == .toggle {
                    let outcome = try await IntentFailure.ports { () async throws(KnotError) in
                        try await pressRecording(.stop, in: environment)
                    }
                    if case .stopped = outcome {
                        return outcome
                    }
                }

                if !(await services.isActive(in: environment)) {
                    if let confirm = services.confirmForeground {
                        try await confirm()
                    } else {
                        try await continueInForeground("Open Knot to record.", alwaysConfirm: true)
                    }
                    try await services.waitUntilActive(in: environment)
                }
                if !services.hasMicrophonePermission() {
                    guard await services.requestMicrophonePermission() else {
                        throw IntentFailure(.knot(KnotError.microphonePermissionRefused))
                    }
                    // A permission sheet can temporarily deactivate the app.
                    try await services.waitUntilActive(in: environment)
                }
                try Task.checkCancellation()
                guard await services.isActive(in: environment) else {
                    throw IntentFailure(.knot(KnotError.appNotInForeground))
                }
                return try await IntentFailure.ports { () async throws(KnotError) in
                    try await pressRecording(.start, in: environment)
                }
            }

            fileprivate func drainAfterStop(
                _ outcome: RecordingPressOutcome, in environment: AppEnvironment, runner: (any BackgroundRunner)?
            ) async {
                guard case .stopped(let capture) = outcome, capture.outcome == .stored else { return }
                _ = await environment.queue.drain(using: runner ?? IntentBackgroundRunner(intent: self)) { _ in }
            }
        }
    #endif
#endif
