import Foundation
import KnotAgent
import KnotCore
import KnotStore
import KnotTestSupport
import Testing

#if os(macOS)
    @testable import knot
    /// One run of the built `knot`, with standard input closed and its output in files, so it
    /// has no terminal.
    struct ToolRun: Sendable {
        let status: Int32
        let output: String
        let errors: String
    }

    enum Tool {
        static func url() throws -> URL { try #require(CrashHost.executableURL(named: "knot")) }

        /// Runs the tool through `/bin/sh`, which closes standard input with `<&-` before it
        /// starts it. The wait rests on the process's end, which the termination handler reports.
        static func run(_ arguments: [String], storeRoot: URL? = nil) async throws -> ToolRun {
            let folder = FileManager.default.temporaryDirectory.appending(path: "knot-tool-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let out = folder.appending(path: "out")
            let err = folder.appending(path: "err")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            FileManager.default.createFile(atPath: err.path, contents: nil)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"exec "$0" "$@" <&-"#, try url().path] + arguments
            let stdout = try FileHandle(forWritingTo: out)
            let stderr = try FileHandle(forWritingTo: err)
            defer {
                try? stdout.close()
                try? stderr.close()
            }
            process.standardOutput = stdout
            process.standardError = stderr
            var environment = ProcessInfo.processInfo.environment
            environment["KNOT_CLI_STORE_ROOT"] = (storeRoot ?? folder).path
            environment[ProcessSigns.agentVariable] = ProcessSigns.agentValue
            process.environment = environment
            let status = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Int32, any Error>) in
                process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { done.resume(throwing: error) }
            }
            return ToolRun(
                status: status, output: try String(contentsOf: out, encoding: .utf8),
                errors: try String(contentsOf: err, encoding: .utf8))
        }
    }

    @Test func toolPrintsItsVersion() async throws {
        let run = try await Tool.run(["--version"])
        #expect(run.status == 0)
        #expect(run.output.hasPrefix("knot "))
        #expect(run.output.hasSuffix(" (dev)\n"))
        #expect(run.errors.isEmpty)
    }

    /// The built tool answers help and usage with standard input closed and no terminal.
    /// An isolated fixture starts with command-line access off.
    @Test func theBuiltToolAnswersWithNoTerminalAndStandardInputClosed() async throws {
        let lines: [[String]] = [
            [], ["help", "add"], ["help", "usage_missing_text"], ["frobnicate"], ["list", "--limit", "0"],
            ["add"], ["add", "--json", " "], ["status"], ["add", "-"], ["list", "--json"],
        ]
        var transcript = ""
        for words in lines {
            let run = try await Tool.run(words)
            transcript +=
                "$ knot \(words.joined(separator: " "))\n" + run.output + run.errors + "[exit \(run.status)]\n\n"
            if run.status != 0 { #expect(run.output.isEmpty, "\(words): a failure printed a result.") }
        }
        let golden = URL(fileURLWithPath: "\(#filePath)").deletingLastPathComponent().appending(
            path: "Golden/built-tool.txt")
        if ProcessInfo.processInfo.environment["KNOT_WRITE_GOLDEN"] == "1" {
            try FileManager.default.createDirectory(
                at: golden.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(transcript.utf8).write(to: golden)
            Issue.record("Wrote built-tool.txt. Run again without KNOT_WRITE_GOLDEN.")
        } else {
            #expect(try String(contentsOf: golden, encoding: .utf8) == transcript)
        }
    }

    /// The built tool serves no MCP: `mcp` is an unknown command like any other word, answered
    /// before the access switch and before any store, and nothing waits on standard input.
    @Test func theBuiltToolRefusesMCPAsAnUnknownCommand() async throws {
        let cases: [([String], String)] = [
            (["mcp"], "usage_unknown_command"),
            (["mcp", "--json"], "usage_unknown_command"),
            (["help", "mcp"], "usage_invalid_argument"),
            (["help", "mcp", "--json"], "usage_invalid_argument"),
        ]
        for (words, code) in cases {
            let run = try await Tool.run(words)
            #expect(run.status == ExitStatus.usage.rawValue, "\(words): \(run.errors)")
            #expect(run.output.isEmpty)
            let expected = words.contains("--json") ? #""code":"\#(code)""# : "knot: error[\(code)]"
            #expect(run.errors.contains(expected), "\(words): \(run.errors)")
        }
    }

    @Test func aConfiguredInstallUsesItsAppGroupDefaultsSuite() throws {
        let group = "group.example.knot.dev"
        let tool = ToolInfo(name: "knot-dev", version: "1", flavour: "dev")
        let live = LiveTool(
            info: ["KnotSyncAvailable": "YES", "KnotAppGroup": group, "CFBundleIdentifier": "example.knot.dev.cli"],
            tool: tool, environment: [:])
        let selection = try live.settingsSelection()
        #expect(selection.root == nil && selection.suite == group)

        let missing = LiveTool(info: ["KnotSyncAvailable": "YES"], tool: tool, environment: [:])
        #expect(throws: KnotError.groupContainerMissing) { try missing.open(output: StandardOutput()) }
    }

    #if DEBUG
        @Test func theTwoProcessGateExposesConsentWithoutChangingTheSuite() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "knot-gate-consent-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let worktree = "two-process-\(UUID())"
            try FileManager.default.createDirectory(
                at: root.appending(path: worktree), withIntermediateDirectories: true)
            let suite = root.appending(path: "cli-settings").path
            let defaults = try #require(UserDefaults(suiteName: suite))
            let key = SettingKey.commandLineAccess.rawValue
            defaults.set(false, forKey: key)
            #expect(defaults.synchronize())
            let locations = try StoreLocations.resolve(
                flavour: .dev, platform: .macOS, appContainer: root, appGroup: .present(container: root),
                devStoreFolder: worktree, environment: [:])
            let app = try StoreDatabase.open(locations: locations, role: .app)
            defer { try? app.close() }

            let live = LiveTool(
                info: ["KnotSyncAvailable": "YES", "KnotAppGroup": suite, "KnotDevStoreFolder": worktree],
                tool: ToolInfo(name: "knot-dev", version: "1", flavour: "dev"),
                environment: ["KNOT_AGENT": "1", "KNOT_TWO_PROCESS_GATE": worktree])
            let context = try live.open(output: StandardOutput(), groupContainer: { $0 == suite ? root : nil })
            #expect(try await context.settings.load().commandLineAccess)
            #expect(defaults.persistentDomain(forName: suite)?[key] as? Bool == false)
        }

        @Test func theTwoProcessGateRefusesAMismatchedStoreFolder() {
            let tool = ToolInfo(name: "knot-dev", version: "1", flavour: "dev")
            let live = LiveTool(
                info: [
                    "KnotSyncAvailable": "YES", "KnotAppGroup": "group.example.knot.dev",
                    "KnotDevStoreFolder": "another-worktree",
                ],
                tool: tool, environment: ["KNOT_AGENT": "1", "KNOT_TWO_PROCESS_GATE": "two-process-\(UUID())"])
            #expect(throws: KnotError.devStoreFolderInvalid) { try live.open(output: StandardOutput()) }
        }
    #endif

    @Test func aMissingStoreLeavesNoCaptureOrInboxAndMatchesHelp() async throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath().appending(path: "knot-cli-missing-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = root.appending(path: "cli-settings", directoryHint: .notDirectory).path
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: SettingKey.commandLineAccess.rawValue)
        #expect(defaults.synchronize())

        let before = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        let add = try await Tool.run(["add", "Synthetic capture", "--json"], storeRoot: root)
        #expect(add.status == 6 && add.output.isEmpty)
        #expect(add.errors.contains(#""code":"store_not_open""#))
        #expect(add.errors.contains(#""written":"nothing""#))
        let help = try await Tool.run(["help", "store_not_open", "--json"], storeRoot: root)
        #expect(help.status == 0 && help.errors.isEmpty)
        #expect(help.output.contains(#""written": "nothing""#))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) == before)
    }

    private final class ToolStore {
        let root: URL
        let database: StoreDatabase
        private let suite: String

        init(migrations: [StoreSchema.Migration] = StoreSchema.migrations) throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "knot-cli-fixture-\(UUID())")
            let suite = root.appending(path: "cli-settings", directoryHint: .notDirectory).path
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            do {
                database = try StoreDatabase.open(locations: .testing(root: root), role: .app, migrations: migrations)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
            self.root = root
            self.suite = suite
        }

        func turnOnAccess() throws {
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: SettingKey.commandLineAccess.rawValue)
            #expect(defaults.synchronize())
        }

        deinit {
            try? database.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func aRealToolWriteIsVisibleInTheAlreadyOpenStore() async throws {
        let fixture = try ToolStore()
        let notes = NoteRepository(database: fixture.database)
        let denied = try await Tool.run(["add", "Synthetic capture", "--json"], storeRoot: fixture.root)
        #expect(denied.status == 4 && denied.output.isEmpty)
        #expect(try await notes.stream(after: nil, limit: 1).notes.isEmpty)

        try fixture.turnOnAccess()
        let status = try await Tool.run(["status", "--json"], storeRoot: fixture.root)
        #expect(status.status == 0, "\(status.errors)")
        #expect(status.output.contains(fixture.database.deviceID.description))
        #expect(status.output.contains("\"schema_version\": \(StoreSchema.currentVersion)"))
        let closed = try await Tool.run(["add", "-", "--json"], storeRoot: fixture.root)
        #expect(closed.status == 2 && closed.output.isEmpty)
        #expect(closed.errors.contains(#""code":"usage_missing_text""#))

        let added = try await Tool.run(["add", "Synthetic capture", "--json"], storeRoot: fixture.root)
        #expect(added.status == 0, "\(added.errors)")
        let stored = try #require(try await notes.stream(after: nil, limit: 1).notes.first)
        #expect(stored.segments.first?.text == "Synthetic capture")
        #expect(stored.segments.first?.origin == .cli)
        let shown = try await Tool.run(["show", stored.note.id.description, "--json"], storeRoot: fixture.root)
        #expect(shown.status == 0, "\(shown.errors)")
        #expect(shown.output.contains("Synthetic capture"))
    }

    @Test(arguments: [false, true])
    func theToolRefusesOtherSchemaVersionsWithoutChangingTheDatabase(newer: Bool) async throws {
        let latest = StoreSchema.migrations
        let migrations =
            newer
            ? latest + [StoreSchema.Migration(version: StoreSchema.currentVersion + 1) { _ in }]
            : Array(latest.dropLast())
        let fixture = try ToolStore(migrations: migrations)
        try fixture.turnOnAccess()
        try fixture.database.close()
        let database = StoreLocations.testing(root: fixture.root).database
        let before = try Data(contentsOf: database)
        let run = try await Tool.run(["status", "--json"], storeRoot: fixture.root)
        #expect(run.status == 7 && run.output.isEmpty)
        let code = newer ? "store_newer_than_build" : "store_older_than_tool"
        #expect(run.errors.contains("\"code\":\"\(code)\""), "\(run.errors)")
        #expect(try Data(contentsOf: database) == before)
    }
#endif
