#if os(iOS) || os(macOS)
    import AppIntents
    import Foundation
    import KnotCore

    public struct OpenCaptureIntent: AppIntent, KnotEnvironmentReading {
        public static var title: LocalizedStringResource { "Open Capture" }
        public static var supportedModes: IntentModes { .foreground(.immediate) }
        public static var allowedExecutionTargets: ExecutionTargets { [.main] }

        @Dependency(default: KnotIntentEnvironment.unavailable) public var knot: KnotIntentEnvironment

        public init() {}

        init(manager: AppDependencyManager) {
            _knot = Dependency(manager: manager, default: KnotIntentEnvironment.unavailable)
        }

        public func perform() async throws -> some ReturnsValue<Never> {
            let environment = try intentEnvironment()
            await environment.surfaces.open(.capture)
            return .result()
        }
    }

    public struct OpenSearchIntent: AppIntent, KnotEnvironmentReading {
        public static var title: LocalizedStringResource { "Open Search" }
        public static var supportedModes: IntentModes { .foreground(.immediate) }
        public static var allowedExecutionTargets: ExecutionTargets { [.main] }
        public static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

        @Dependency(default: KnotIntentEnvironment.unavailable) public var knot: KnotIntentEnvironment

        public init() {}

        init(manager: AppDependencyManager) {
            _knot = Dependency(manager: manager, default: KnotIntentEnvironment.unavailable)
        }

        public func perform() async throws -> some ReturnsValue<Never> {
            let environment = try intentEnvironment()
            await environment.surfaces.open(.search)
            return .result()
        }
    }
#endif
