import Foundation
import KnotCore

/// Everything a command takes from its caller (docs/architecture.md §3). The `knot`
/// executable fills it in; the tests fill it with the fakes.
public struct AgentContext: Sendable {
    /// The tool's name as it was started, such as `knot-dev`, its version and its flavour.
    public var tool: ToolInfo
    public var notes: any NoteStore
    public var settings: any SettingsStore
    public var gates: any FeatureGates
    public var clock: any WallClock
    public var ids: any IDGenerator
    public var notifier: any ProcessNotifier
    /// This process's launch, which owns a capture while it is open.
    public var launchID: LaunchID
    public var app: any AppPresence
    public var speech: any SpeechReadinessProbe
    public var assets: any AssetStore
    public var timeZone: TimeZone
    /// Where the store the tool opened lives, as `knot status` prints it; `nil` for none.
    public var store: String?
    public var input: any TextInput
    public var output: any TextOutput

    public init(
        tool: ToolInfo, notes: any NoteStore, settings: any SettingsStore, gates: any FeatureGates,
        clock: any WallClock, ids: any IDGenerator, notifier: any ProcessNotifier, launchID: LaunchID,
        app: any AppPresence, speech: any SpeechReadinessProbe, assets: any AssetStore,
        timeZone: TimeZone = .current, store: String?, input: any TextInput,
        output: any TextOutput
    ) {
        self.tool = tool
        self.notes = notes
        self.settings = settings
        self.gates = gates
        self.clock = clock
        self.ids = ids
        self.notifier = notifier
        self.launchID = launchID
        self.app = app
        self.assets = assets
        self.timeZone = timeZone
        self.speech = speech
        self.store = store
        self.input = input
        self.output = output
    }
}

public struct ToolInfo: Sendable, Hashable {
    public var name: String
    public var version: String
    public var flavour: String

    public init(name: String, version: String, flavour: String) {
        self.name = name
        self.version = version
        self.flavour = flavour
    }
}

/// Standard output and standard error. A result goes to the first and everything else to the
/// second (docs/product-spec.md §10).
public protocol TextOutput: Sendable {
    func result(_ text: String)
    func message(_ text: String)
    func payload(_ text: String) throws(KnotError)
}

extension TextOutput {
    public func payload(_ text: String) throws(KnotError) { result(text) }
}

/// The process's own streams.
public struct StandardOutput: TextOutput {
    public init() {}

    public func result(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }
    public func message(_ text: String) { FileHandle.standardError.write(Data(text.utf8)) }

    public func payload(_ text: String) throws(KnotError) {
        do {
            try FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
        } catch {
            throw KnotError.writeFailed
        }
    }
}

/// The `knot` command: one run of one command line.
public enum Agent {
    /// Runs `arguments`, the words after the tool's name, and returns the exit status.
    /// Nothing is asked of a person, and no error carries note text.
    public static func run(_ arguments: [String], in context: AgentContext) async -> ExitStatus {
        await run(arguments, tool: context.tool, output: context.output) { context }
    }

    /// The executable opens the store only after help, version and usage have been handled.
    public static func run(
        _ arguments: [String], tool: ToolInfo, output: any TextOutput,
        open: () throws(KnotError) -> AgentContext
    ) async -> ExitStatus {
        let render = Render(tool: tool, json: Parser.wantsJSON(arguments))
        do {
            let text = try await answer(Parser.parse(arguments), open: open, render: render)
            if !text.isEmpty { output.result(text) }
            return .done
        } catch {
            output.message(render.failure(error))
            return error.issue.exitStatus
        }
    }

    private static func answer(
        _ invocation: Invocation, open: () throws(KnotError) -> AgentContext, render: Render
    )
        async throws(Failure) -> String
    {
        switch invocation {
        case .overview: return render.overview()
        case .version: return "\(render.tool.name) \(render.tool.version) (\(render.tool.flavour))\n"
        case .help(nil): return render.overview(all: true)
        case .help(let topic?):
            if let command = CommandTable.command(named: topic) { return render.usage(command) }
            if let error = ErrorSentences.entries.first(where: { $0.code.rawValue == topic }) {
                return render.entry(error)
            }
            throw Failure(.usageInvalidArgument, command: CommandTable.help)
        case .commandHelp(let command): return render.usage(command)
        case .run(let command, let arguments):
            guard command.needsStore else { throw Failure(.usageInvalidArgument, command: command) }
            let context: AgentContext
            do {
                context = try open()
            } catch {
                throw Failure(error)
            }
            let settings = try await checkAccess(context)
            let metadata = try await store { () async throws(KnotError) in try await context.notes.storeMetadata() }
            let session = Session(context: context, settings: settings, render: render, metadata: metadata)
            let result = try await session.run(command, arguments)
            if !render.json, session.freshness.mayBeBehind {
                context.output.message("The store may be behind. Open Knot to sync.\n")
            }
            return result
        }
    }

    /// The access switch (docs/architecture.md §19): before a command does anything else, the
    /// gate and then the setting, each through its port. A closed gate, in a milestone build
    /// below M4, answers as the switch does.
    static func checkAccess(_ context: AgentContext) async throws(Failure) -> Settings {
        guard context.gates.isOpen(.commandLine) else { throw Failure(.accessOff) }
        let settings: Settings
        do {
            settings = try await context.settings.load()
        } catch {
            throw Failure(error)
        }
        guard settings.commandLineAccess else { throw Failure(.accessOff) }
        return settings
    }
}

/// One command that passed the access switch.
struct Session {
    let context: AgentContext
    let settings: Settings
    let render: Render

    let metadata: StoreMetadata
    var viaMCP = false

    var notes: any NoteStore { context.notes }

    var freshness: Freshness {
        Freshness(
            running: context.app.isAppRunning,
            sync: context.gates.isOpen(.sync) ? settings.syncEnabled : false,
            lastSyncedAt: metadata.lastSyncedAt)
    }

    func run(_ command: Command, _ arguments: Arguments) async throws(Failure) -> String {
        switch command.name {
        case CommandTable.status.name: return try await status()
        case CommandTable.add.name, CommandTable.append.name: return try await capture(command, arguments)
        case CommandTable.list.name: return try await list(arguments)
        case CommandTable.changes.name: return try await changes(arguments)
        case CommandTable.show.name: return try await show(arguments)
        case CommandTable.search.name: return try await search(arguments)
        case CommandTable.edit.name: return try await edit(arguments)
        case CommandTable.title.name: return try await title(arguments)
        case CommandTable.move.name: return try await move(arguments)
        case CommandTable.delete.name, CommandTable.restore.name: return try await deleteOrRestore(command, arguments)
        case CommandTable.export.name:
            try await export(arguments)
            return ""
        default: throw Failure(.usageUnknownCommand)
        }
    }

    func status() async throws(Failure) -> String {
        let cursor = try await store { () async throws(KnotError) in try await notes.cursor() }
        let request = AppendRequest(startedAt: context.clock.now(), placement: .window, source: viaMCP ? .mcp : .cli)
        let forecast = try await store { () async throws(KnotError) in
            try await notes.predictPlacementForecast(request, kind: .typed, surface: viaMCP ? .mcp : .commandLine)
        }
        return render.status(
            store: context.store, cursor: cursor, window: settings.appendWindow, forecast: forecast,
            metadata: metadata, speech: await context.speech.readiness(), freshness: freshness)
    }

    func capture(_ command: Command, _ arguments: Arguments) async throws(Failure) -> String {
        let text = try requiredText(arguments, command: command)
        let placement: CapturePlacement
        if command == CommandTable.append {
            guard let suffix = arguments.id, IDSuffix.normalize(suffix) != nil else { throw Failure(.notFound) }
            // An existing capture's receipt does not depend on whether its original note still exists.
            if let id = arguments.captureID,
                try await store({ () async throws(KnotError) in try await notes.capture(id) }) != nil
            {
                placement = .window
            } else {
                placement = .named(try await noteID(suffix))
            }
        } else {
            placement = arguments.flags.contains("--new") ? .newNote : .window
        }
        let now = context.clock.now()
        let id = arguments.captureID ?? context.ids.make()
        let capture = NewCapture(
            id: id, kind: .typed,
            origin: CaptureOrigin(source: viaMCP ? .mcp : .cli, surface: viaMCP ? .mcp : .commandLine),
            launchID: context.launchID, placement: placement,
            startedAt: now, endedAt: now, body: .text(text))
        let receipt: CaptureReceipt
        do {
            receipt = try await notes.record(capture)
        } catch {
            throw Failure(error.about(capture: id))
        }
        context.notifier.postStoreChanged()
        return render.receipt(receipt, freshness: freshness)
    }

    func requiredText(_ arguments: Arguments, command: Command) throws(Failure) -> String {
        guard let given = arguments.text else { throw Failure(.usageMissingText, command: command) }
        let text = !viaMCP && given == "-" ? try readInput(for: command) : given
        guard text.utf8.count <= CommandTable.pipedTextBytes else { throw Failure(.textTooLong, command: command) }
        guard !CaptureText.isEmpty(text) else { throw Failure(.usageMissingText, command: command) }
        return text
    }

    /// Reads `-`: at most the bound, and never more of it into memory.
    private func readInput(for command: Command) throws(Failure) -> String {
        let data: Data?
        do {
            data = try context.input.read(atMost: CommandTable.pipedTextBytes)
        } catch {
            throw Failure(error)
        }
        guard let data, !data.isEmpty else { throw Failure(.usageMissingText, command: command) }
        guard data.count <= CommandTable.pipedTextBytes else { throw Failure(.textTooLong, command: command) }
        guard let text = String(validating: data, as: UTF8.self) else {
            throw Failure(.usageInvalidArgument, command: command)
        }
        return text
    }

    func list(_ arguments: Arguments) async throws(Failure) -> String {
        let limit = arguments.integers["--limit"] ?? 10
        let since = arguments.times["--since"]
        let cursor = try await store { () async throws(KnotError) in try await notes.cursor() }
        var shown: [NoteRecord] = []
        if let page = arguments.noteListCursor {
            do {
                try page.store.check(storeID: cursor.storeID, generation: cursor.generation, counter: cursor.counter)
            } catch {
                throw Failure(error)
            }
        }
        var position = arguments.noteListCursor?.position
        var more = false
        paging: while true {
            let after = position
            let page = try await store { () async throws(KnotError) in
                try await notes.stream(after: after, limit: limit + 1)
            }
            for record in page.notes {
                if let since, record.note.lastCaptureEndedAt < since { break paging }
                if shown.count == limit {
                    more = true
                    break paging
                }
                shown.append(record)
            }
            guard let next = page.next else { break }
            position = next
        }
        let next =
            viaMCP && more
            ? shown.last.map {
                NoteListCursor(store: cursor, position: StreamPosition($0.note)).token
            } : nil
        return render.list(
            try await describe(shown), more: more, cursor: cursor, freshness: freshness,
            pagination: viaMCP ? .string(next) : nil)
    }

    func cursor() async throws(Failure) -> StoreCursor {
        try await store { () async throws(KnotError) in try await notes.cursor() }
    }

    func describe(_ records: [NoteRecord]) async throws(Failure) -> [ListedNote] {
        guard !records.isEmpty else { return [] }
        let now = context.clock.now()
        let speech = await context.speech.readiness()
        let device = metadata.deviceID
        var listed: [ListedNote] = []
        for record in records {
            var downloading: Set<AssetID> = []
            for segment in record.liveSegments {
                guard let assetID = segment.assetID,
                    let asset = try await store({ () async throws(KnotError) in try await notes.asset(assetID) })
                else { continue }
                if asset.availability == .downloading { downloading.insert(assetID) }
            }
            let settled = SettledRule.evaluate(
                note: record.note, segments: record.segments, downloadingAssets: downloading,
                window: settings.appendWindow, now: now, thisDevice: device, speech: speech)
            let segments = record.liveSegments.compactMap { segment -> ListedSegment? in
                guard let state = VisibleState.of(segment, thisDevice: device, speech: speech) else { return nil }
                return ListedSegment(segment: segment, state: state, revision: record.revision(of: segment.id))
            }
            listed.append(ListedNote(record: record, settled: settled, segments: segments))
        }
        return listed
    }
}

func store<Value>(_ call: () async throws(KnotError) -> Value) async throws(Failure) -> Value {
    do {
        return try await call()
    } catch {
        throw Failure(error)
    }
}

struct Freshness {
    let running: Bool
    let sync: Bool?
    let lastSyncedAt: Date?

    var mayBeBehind: Bool { !running && sync != false }
}

struct ListedNote {
    let record: NoteRecord
    let settled: Settledness
    let segments: [ListedSegment]
}

struct ListedSegment {
    let segment: Segment
    let state: VisibleState
    let revision: StampedRevision?
}

extension Agent {
    /// The refusal of the whole run, before any command is read, or `nil` when the tool may
    /// run: the milestone tool refuses while `KNOT_AGENT` is set, so that an agent cannot open
    /// the owner's notes by accident (docs/architecture.md §7).
    public static func refusal(flavour: String, environment: [String: String]) -> KnotError? {
        flavour == "milestone" && ProcessSigns.isAgent(environment) ? .agentRefusedMilestoneStore : nil
    }

    /// Writes `error` on standard error, as text or as JSON as `arguments` ask, and returns its
    /// exit status.
    public static func refuse(_ error: KnotError, arguments: [String], tool: ToolInfo, output: any TextOutput)
        -> ExitStatus
    {
        output.message(Render(tool: tool, json: Parser.wantsJSON(arguments)).failure(Failure(error)))
        return error.exitStatus
    }
}
