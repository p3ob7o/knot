#if os(iOS) || os(macOS)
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
            #else
                let environment = try intentEnvironment()
                await environment.surfaces.open(.capture)
                _ = try await IntentFailure.ports { () async throws(KnotError) in
                    try await knot.recordingPresses.press(.start, in: environment)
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
            let outcome = try await IntentFailure.ports { () async throws(KnotError) in
                try await knot.recordingPresses.press(.stop, in: environment)
            }
            #if os(iOS)
                await drainAfterStop(outcome, in: environment, runner: runner)
            #else
                _ = outcome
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
        }

        extension KnotEnvironmentReading where Self: LongRunningIntent & CancellableIntent {
            fileprivate func performRecordingPress(
                _ direction: RecordingIntentPresses.Direction, services: RecordingIntentServices
            ) async throws {
                let environment = try intentEnvironment()
                let presses = knot.recordingPresses
                let outcome: RecordingPressOutcome
                do {
                    outcome = try await presses.press(direction, in: environment) {
                        environment.recordingActivity.isEnabled && services.hasMicrophonePermission()
                    }
                } catch
                    where error.code == KnotError.appNotInForeground.code
                    || error.code == KnotError.microphonePermissionRefused.code
                {
                    if let confirm = services.confirmForeground {
                        try await confirm()
                    } else {
                        try await continueInForeground("Open Knot to record.", alwaysConfirm: true)
                    }
                    guard await services.isApplicationActive(), environment.lifecycle.isInForeground else {
                        throw IntentFailure(.knot(KnotError.appNotInForeground))
                    }
                    if !services.hasMicrophonePermission() {
                        guard await services.requestMicrophonePermission() else {
                            throw IntentFailure(.knot(KnotError.microphonePermissionRefused))
                        }
                    }
                    try Task.checkCancellation()
                    guard await services.isApplicationActive() else {
                        throw IntentFailure(.knot(KnotError.appNotInForeground))
                    }
                    // Recheck activation and the recorder snapshot after confirmation.
                    outcome = try await IntentFailure.ports { () async throws(KnotError) in
                        try await presses.press(.start, in: environment) { environment.lifecycle.isInForeground }
                    }
                } catch {
                    throw IntentFailure(.knot(error))
                }
                await drainAfterStop(outcome, in: environment, runner: services.runner)
            }

            fileprivate func drainAfterStop(
                _ outcome: RecordingPressOutcome, in environment: AppEnvironment, runner: (any BackgroundRunner)?
            ) async {
                guard case .stopped = outcome else { return }
                _ = await environment.queue.drain(using: runner ?? IntentBackgroundRunner(intent: self)) { _ in }
            }
        }
    #endif
#endif
