import Foundation
import KnotAgent
import KnotCore
import KnotFakes
import KnotStore
import Synchronization
import Testing

/// What a run printed, kept apart by stream.
final class CapturedOutput: TextOutput {
    private let streams = Mutex<(output: String, errors: String)>(("", ""))

    func result(_ text: String) { streams.withLock { $0.output += text } }
    func message(_ text: String) { streams.withLock { $0.errors += text } }

    /// What was printed since the last call, and clears it.
    func take() -> (output: String, errors: String) {
        streams.withLock { streams in
            defer { streams = ("", "") }
            return streams
        }
    }
}

/// Standard input that counts how much a command asked of it.
final class CountingInput: TextInput {
    let data: Data?
    private let asked = Mutex<[Int]>([])

    init(_ data: Data?) { self.data = data }

    var requests: [Int] { asked.withLock { $0 } }

    func read(atMost limit: Int) throws(KnotError) -> Data? {
        asked.withLock { $0.append(limit) }
        return data.map { $0.prefix(limit + 1) }
    }
}

/// A `ProcessNotifier` that counts the notices posted.
final class CountingNotifier: ProcessNotifier {
    private let count = Mutex(0)

    var posts: Int { count.withLock { $0 } }

    func postStoreChanged() { count.withLock { $0 += 1 } }
    func storeChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

/// A `SettingsStore` whose load fails with one error, to drive any error of the catalog
/// through a command.
struct FailingSettings: SettingsStore {
    let error: KnotError
    func load() async throws(KnotError) -> Settings { throw error }
    func save(_ settings: Settings) async throws(KnotError) { throw error }
    func changes() -> AsyncStream<Settings> { AsyncStream { $0.finish() } }
}

/// One store, its settings and its gates, on the fakes, and the runs of `knot` against them.
/// Each run moves the clock on by 30 seconds, so that the times in the output differ.
enum StoreBackend: String, CaseIterable {
    case memory, sqlite
}

struct TestSession {
    static let tool = ToolInfo(name: "knot", version: "1.0", flavour: "dev")

    let clock = FakeClock()
    let ids: SeededIDGenerator
    let device: DeviceID
    let launch: LaunchID
    let notes: any NoteStore
    var assets: any AssetStore = UnavailableAssetStore()
    private(set) var sqlite: OpenedStore?
    let app = FakeAppPresence()
    let speech = FakeSpeechReadinessProbe(.ready)
    let settings: InMemorySettingsStore
    let gates = ScriptedFeatureGates()
    let channel = FakeProcessChannel()
    let output = CapturedOutput()

    init(
        access: Bool = true, window: AppendWindow = .default, generation: StoreGeneration = 0,
        seed: [NoteRecord] = []
    ) {
        ids = SeededIDGenerator(seed: 34, clock: clock)
        device = ids.make()
        launch = ids.make()
        notes = InMemoryNoteStore(
            clock: clock, ids: ids, deviceID: device, window: window, generation: generation, seed: seed)
        settings = InMemorySettingsStore(Settings(appendWindow: window, syncEnabled: false, commandLineAccess: access))
    }

    private init(backend: StoreBackend, root: URL, generation: StoreGeneration) throws {
        ids = SeededIDGenerator(seed: 34, clock: clock)
        device = ids.make()
        launch = ids.make()
        settings = InMemorySettingsStore(Settings(syncEnabled: false, commandLineAccess: true))
        let locations = StoreLocations.testing(root: root)
        switch backend {
        case .memory:
            let memory = InMemoryNoteStore(
                clock: clock, ids: ids, deviceID: device, generation: generation, inbox: locations.inbox)
            notes = memory
            let files = FileAssetStore(locations: locations, layer: PosixFileLayer(), notes: memory)
            assets = ExportAssets(store: files, notes: memory, locations: locations)
        case .sqlite:
            let suite = root.appending(path: "cli-settings", directoryHint: .notDirectory).path
            let created = try OpenedStore.open(
                locations: locations, role: .app, settingsSuite: suite, clock: clock, ids: ids,
                creation: StoreCreation(deviceID: device, generation: generation))
            try created.database.close()
            UserDefaults(suiteName: suite)?.set(true, forKey: SettingKey.commandLineAccess.rawValue)
            let opened = try OpenedStore.open(
                locations: locations, role: .tool, settingsSuite: suite, clock: clock, ids: ids)
            sqlite = opened
            notes = opened.notes
            assets = ExportAssets(store: opened.assets, notes: opened.notes, locations: locations)
        }
    }

    static func withStore<Result>(
        _ backend: StoreBackend, generation: StoreGeneration = 0,
        _ body: (TestSession) async throws -> Result
    ) async throws -> Result {
        let root = FileManager.default.temporaryDirectory.appending(path: "knot-cli-golden-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try TestSession(backend: backend, root: root, generation: generation)
        defer { try? session.sqlite?.database.close() }
        if let memory = session.notes as? InMemoryNoteStore {
            await memory.setMetadata(schemaVersion: StoreSchema.currentVersion)
        }
        return try await body(session)
    }

    func context(
        input: any TextInput = GivenInput(nil), settings: (any SettingsStore)? = nil,
        notifier: (any ProcessNotifier)? = nil, assets: (any AssetStore)? = nil
    ) -> AgentContext {
        AgentContext(
            tool: Self.tool, notes: notes, settings: settings ?? self.settings, gates: gates, clock: clock, ids: ids,
            notifier: notifier ?? channel.process(), launchID: launch, app: app, speech: speech,
            assets: assets ?? self.assets,
            timeZone: TimeZone(secondsFromGMT: 0)!, store: "test store", input: input, output: output)
    }

    /// Runs one command line, with standard input closed unless `input` is given.
    @discardableResult
    func run(_ arguments: [String], input: String? = nil) async -> ExampleRun {
        await run(arguments, in: context(input: GivenInput(input)))
    }

    @discardableResult
    func run(_ arguments: [String], in context: AgentContext) async -> ExampleRun {
        clock.advance(by: 30)
        let status = await Agent.run(arguments, in: context)
        let printed = output.take()
        return ExampleRun(output: printed.output, errors: printed.errors, status: status)
    }

    /// The examples of docs/cli.md, run in order on one fresh session.
    static func runExamples(
        _ examples: [Example] = CommandTable.allExamples, on backend: StoreBackend
    ) async throws -> [(Example, ExampleRun)] {
        try await withStore(backend) { session in
            var runs: [(Example, ExampleRun)] = []
            for example in examples {
                let run = await session.run(example.arguments, input: example.input)
                #expect(run.status == .done, "\(example.arguments): \(run.errors)")
                runs.append((example, run))
            }
            return runs
        }
    }
}

/// The repository's root, found from this file.
func repositoryRoot(file: StaticString = #filePath) -> URL {
    var url = URL(fileURLWithPath: "\(file)")
    while url.pathComponents.count > 1 {
        url.deleteLastPathComponent()
        if FileManager.default.fileExists(atPath: url.appending(path: "PLAN.md").path) { return url }
    }
    fatalError("No repository root above \(file).")
}

/// The golden files of these tests, read by their path.
enum Golden {
    static let folder = URL(fileURLWithPath: "\(#filePath)").deletingLastPathComponent().appending(path: "Golden")

    /// True when the run should write the golden files and docs/cli.md instead of comparing.
    static var writing: Bool { ProcessInfo.processInfo.environment["KNOT_WRITE_GOLDEN"] == "1" }

    /// Compares `text` with the committed file, or writes it when `writing` is set, which
    /// fails the run so that a written file is never taken for a passing check.
    static func check(
        _ text: String, against url: URL, on backend: StoreBackend = .memory,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        if writing {
            guard backend == .memory else { return }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            Issue.record(
                "Wrote \(url.lastPathComponent). Run again without KNOT_WRITE_GOLDEN.", sourceLocation: sourceLocation)
            return
        }
        let committed = try String(contentsOf: url, encoding: .utf8)
        #expect(
            committed == text, "\(url.lastPathComponent) differs from what the code gives.",
            sourceLocation: sourceLocation)
    }
}
