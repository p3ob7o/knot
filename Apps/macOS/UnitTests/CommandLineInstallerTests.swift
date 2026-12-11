import AppKit
import Foundation
import KnotCore
import Testing

/// WP-33b: the command-line shim installer of Mac Settings. Every file lives in a temporary
/// folder of the test's own, removed at the end. No test opens the folder picker.
@MainActor
struct CommandLineInstallerTests {
    // MARK: The shim

    @Test(arguments: [(StoreLocations.Flavour.milestone, "knot", "knot-cli"), (.dev, "knot-dev", "knot-dev")])
    func namesTheCommandAndTheToolByFlavour(flavour: StoreLocations.Flavour, command: String, file: String) {
        let tool = CommandLineTool(flavour: flavour)
        #expect(tool.command == command)
        #expect(tool.file == file)
    }

    @Test
    func writesTheMarkedShimForAPathWithSpaces() {
        let path = "/Applications/Knot Dev.app/Contents/MacOS/knot-dev"
        #expect(
            CommandLineShim.text(toolPath: path)
                == "#!/bin/sh\n# Installed by Knot\nexec '/Applications/Knot Dev.app/Contents/MacOS/knot-dev' \"$@\"\n")
        #expect(CommandLineShim.parse(CommandLineShim.text(toolPath: path)) == .init(target: path, marked: true))
    }

    @Test
    func escapesSingleQuotesInTheToolPath() {
        let path = "/Users/synthetic/Paolo's Apps/Knot.app/Contents/MacOS/knot-cli"
        let text = CommandLineShim.text(toolPath: path)
        #expect(text.contains("exec '/Users/synthetic/Paolo'\"'\"'s Apps/Knot.app/Contents/MacOS/knot-cli' \"$@\"\n"))
        #expect(CommandLineShim.parse(text) == .init(target: path, marked: true))
    }

    @Test
    func recognisesTheLegacyTwoLineShimOnlyForKnotsTools() {
        let legacy = "#!/bin/sh\nexec '/Applications/Knot Dev.app/Contents/MacOS/knot-dev' \"$@\"\n"
        #expect(
            CommandLineShim.parse(legacy)
                == .init(target: "/Applications/Knot Dev.app/Contents/MacOS/knot-dev", marked: false))
        #expect(CommandLineShim.parse("#!/bin/sh\nexec '/usr/bin/true' \"$@\"\n") == nil)
        #expect(CommandLineShim.parse(legacy + "echo extra\n") == nil)
        #expect(
            CommandLineShim.parse("#!/bin/sh\n# Installed by Knot\nexec '/x/knot-dev' \"$@\"\necho extra\n") == nil)
        #expect(CommandLineShim.parse("#!/bin/sh\n# Installed by Knot\nexec /x/knot-dev \"$@\"\n") == nil)
        #expect(CommandLineShim.parse("#!/bin/sh\n# Installed by Knot\nexec '/x/knot-dev'\n") == nil)
    }

    @Test
    func theInstalledShimRunsTheToolWithItsArguments() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let tool = try scratch.tool(
            in: "Paolo's Knot Dev.app", script: "for a in \"$@\"; do printf '[%s]\\n' \"$a\"; done\n")
        let bin = try scratch.folder("bin")
        let command = try CommandLineInstaller.install(command: "knot-dev", toolPath: tool, in: bin).get()

        let process = Process()
        process.executableURL = command
        process.arguments = ["one two", "it's", "$HOME", ""]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(printed == "[one two]\n[it's]\n[$HOME]\n[]\n")
    }

    // MARK: Installing

    @Test
    func installsFreshWithMode0755AndLeavesNoTemporaryFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin)
        #expect(result == .success(bin.appending(path: "knot-dev")))
        #expect(try scratch.text(bin.appending(path: "knot-dev")) == CommandLineShim.text(toolPath: Self.tool))
        #expect(scratch.mode(bin.appending(path: "knot-dev")) == 0o755)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bin.path) == ["knot-dev"])
    }

    @Test
    func keepsTheCurrentShimAndMakesItExecutable() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: command, mode: 0o644)
        #expect(CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) == .success(command))
        #expect(scratch.mode(command) == 0o755)
        #expect(try scratch.text(command) == CommandLineShim.text(toolPath: Self.tool))
    }

    @Test(arguments: [
        // The marked shim of another copy of Knot.
        "#!/bin/sh\n# Installed by Knot\nexec '/Applications/Old Knot Dev.app/Contents/MacOS/knot-dev' \"$@\"\n",
        // The legacy two-line shim of the pasted command, pointing elsewhere.
        "#!/bin/sh\nexec '/Applications/Old Knot Dev.app/Contents/MacOS/knot-dev' \"$@\"\n",
        // The legacy two-line shim pointing at this very tool: it gains the marker.
        "#!/bin/sh\nexec '/Applications/Knot Dev.app/Contents/MacOS/knot-dev' \"$@\"\n",
    ])
    func repairsAStaleKnotShim(existing: String) throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        try scratch.write(existing, to: command, mode: 0o700)
        #expect(CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) == .success(command))
        #expect(try scratch.text(command) == CommandLineShim.text(toolPath: Self.tool))
        #expect(scratch.mode(command) == 0o755)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bin.path) == ["knot-dev"])
    }

    @Test(arguments: [
        "#!/bin/sh\necho someone else's knot\n",
        "#!/bin/sh\nexec '/usr/local/opt/other/bin/knot' \"$@\"\n",
        "#!/bin/sh\n# Installed by Knot\nexec '/Applications/Knot Dev.app/Contents/MacOS/knot-dev' \"$@\"\n"
            + String(repeating: "#", count: 5000) + "\n",
    ])
    func refusesAnUnrelatedFileAndLeavesItUntouched(existing: String) throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        try scratch.write(existing, to: command, mode: 0o755)
        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin)
        #expect(result == .failure(.occupied(.file, path: command.path)))
        #expect(try scratch.text(command) == existing)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bin.path) == ["knot-dev"])
    }

    @Test
    func refusesASymbolicLinkEvenToAKnotShim() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let elsewhere = try scratch.folder("elsewhere").appending(path: "knot-dev")
        try scratch.write(
            CommandLineShim.text(toolPath: "/Old/Knot.app/Contents/MacOS/knot-dev"), to: elsewhere, mode: 0o755)
        let command = bin.appending(path: "knot-dev")
        try FileManager.default.createSymbolicLink(at: command, withDestinationURL: elsewhere)

        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin)
        #expect(result == .failure(.occupied(.symbolicLink, path: command.path)))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.path) == elsewhere.path)
        #expect(try scratch.text(elsewhere) == CommandLineShim.text(toolPath: "/Old/Knot.app/Contents/MacOS/knot-dev"))
    }

    @Test
    func refusesADirectory() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = try scratch.folder("bin/knot-dev")
        try scratch.write("kept", to: command.appending(path: "inside"), mode: 0o644)
        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin)
        #expect(result == .failure(.occupied(.directory, path: bin.appending(path: "knot-dev").path)))
        #expect(try scratch.text(command.appending(path: "inside")) == "kept")
    }

    @Test
    func reportsAnUnwritableFolderAndWritesNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let locked = try scratch.folder("locked", mode: 0o555)
        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: locked)
        #expect(result == .failure(.unwritable(folder: locked.path, code: EACCES)))
        #expect(try FileManager.default.contentsOfDirectory(atPath: locked.path).isEmpty)
        let message = CommandLineInstallProblem.unwritable(folder: locked.path, code: EACCES).message(
            command: "knot-dev")
        #expect(message == "Knot can’t write to \(locked.path). Choose a folder you can write to.")
    }

    // MARK: Status

    @Test
    func statusIsNotInstalledWithoutABookmarkOrAFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let model = Self.model()
        model.refresh()
        #expect(model.status == .notInstalled)
        #expect(model.actionTitle == "Install…")

        let bin = try scratch.folder("bin")
        let bookmarked = Self.model(store: MemoryCommandLineBookmarkStore(bookmark: PathFolderAccess.data(bin)))
        bookmarked.refresh()
        #expect(bookmarked.status == .notInstalled)
        #expect(bookmarked.statusText == "The knot-dev command isn’t installed.")
    }

    @Test
    func statusNeedsAnUpdateForANonExecutableOrStaleShim() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        let model = Self.model(store: MemoryCommandLineBookmarkStore(bookmark: PathFolderAccess.data(bin)))

        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: command, mode: 0o644)
        model.refresh()
        #expect(model.status == .needsUpdate(path: command.path))
        #expect(model.actionTitle == "Update…")

        try scratch.write(
            CommandLineShim.text(toolPath: "/Old/Knot Dev.app/Contents/MacOS/knot-dev"), to: command, mode: 0o755)
        model.refresh()
        #expect(model.status == .needsUpdate(path: command.path))
    }

    @Test
    func statusIsNotInstalledForAnUnrelatedFileOrALink() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        let model = Self.model(store: MemoryCommandLineBookmarkStore(bookmark: PathFolderAccess.data(bin)))

        try scratch.write("#!/bin/sh\necho unrelated\n", to: command, mode: 0o755)
        model.refresh()
        #expect(model.status == .notInstalled)

        try FileManager.default.removeItem(at: command)
        let current = try scratch.folder("elsewhere").appending(path: "knot-dev")
        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: current, mode: 0o755)
        try FileManager.default.createSymbolicLink(at: command, withDestinationURL: current)
        model.refresh()
        #expect(model.status == .notInstalled)
    }

    @Test
    func statusIsInstalledForTheCurrentExecutableShim() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let model = Self.model(
            store: MemoryCommandLineBookmarkStore(bookmark: PathFolderAccess.data(bin)), searchPath: [bin.path])
        _ = try CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin).get()
        model.refresh()
        #expect(model.status == .installed(path: bin.appending(path: "knot-dev").path, note: nil))
        #expect(model.statusText == "Installed at \(bin.appending(path: "knot-dev").path)")
        #expect(model.noteText == nil)
        #expect(model.actionTitle == "Change folder…")
        #expect(model.isInstalled)
    }

    @Test
    func aStaleBookmarkIsSavedAgain() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let access = PathFolderAccess()
        access.staleOnce = true
        let store = MemoryCommandLineBookmarkStore(bookmark: Data("path:\(bin.path)".utf8))
        let model = Self.model(store: store, access: access)
        model.refresh()
        #expect(access.made == [bin.path])
        #expect(store.bookmark == PathFolderAccess.data(bin))
    }

    // MARK: Installing through the model

    @Test
    func installingSavesTheBookmarkAndVerifiesTheShim() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let store = MemoryCommandLineBookmarkStore()
        let model = Self.model(store: store, searchPath: [bin.path])
        model.choose { _ in bin }
        #expect(store.bookmark == PathFolderAccess.data(bin))
        #expect(model.status == .installed(path: bin.appending(path: "knot-dev").path, note: nil))
        #expect(model.problem == nil)
    }

    @Test
    func aFolderChangeThatDoesNotSucceedKeepsTheEarlierInstall() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let folderA = try scratch.folder("A")
        let store = MemoryCommandLineBookmarkStore()
        let access = PathFolderAccess()
        let model = Self.model(store: store, access: access, searchPath: [folderA.path])
        model.choose { _ in folderA }
        let installedA = CommandLineInstallModel.Status.installed(
            path: folderA.appending(path: "knot-dev").path, note: nil)
        #expect(model.status == installedA)
        let bookmarkA = store.bookmark

        // Cancelled: no problem, nothing changes.
        var offered: CommandLinePickerOptions?
        model.choose { options in
            offered = options
            return nil
        }
        #expect(offered?.directoryURL.path == folderA.path)
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem == nil)

        // Unwritable: A stays, B's reason shows.
        let locked = try scratch.folder("B-locked", mode: 0o555)
        model.choose { _ in locked }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem == "Knot can’t write to \(locked.path). Choose a folder you can write to.")

        // An unrelated file in B: A stays, the file is untouched.
        let folderB = try scratch.folder("B")
        let unrelated = folderB.appending(path: "knot-dev")
        try scratch.write("#!/bin/sh\necho mine\n", to: unrelated, mode: 0o755)
        model.choose { _ in folderB }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(try scratch.text(unrelated) == "#!/bin/sh\necho mine\n")
        #expect(model.problem?.contains("wasn’t installed by Knot") == true)

        // B's shim written but its folder's access not kept: A stays.
        let folderC = try scratch.folder("C")
        access.refusesBookmarks = true
        model.choose { _ in folderC }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem != nil)

        // A folder change that succeeds moves the bookmark.
        access.refusesBookmarks = false
        let folderD = try scratch.folder("D")
        model.choose { _ in folderD }
        #expect(store.bookmark == PathFolderAccess.data(folderD))
        #expect(model.status == .installed(path: folderD.appending(path: "knot-dev").path, note: .offPath))
        #expect(model.problem == nil)
    }

    @Test
    func withoutAnInstallAFailureSaysNotInstalledAndWhy() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let locked = try scratch.folder("locked", mode: 0o555)
        let model = Self.model()
        model.choose { _ in locked }
        #expect(model.status == .notInstalled)
        #expect(model.statusText == "The knot-dev command isn’t installed.")
        #expect(model.problem != nil)
        model.choose { _ in nil }
        #expect(model.problem == nil)
        #expect(model.status == .notInstalled)
    }

    @Test
    func turningAccessOnAsksOnlyWhenNoWorkingCommandIsInstalled() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        var asked = 0
        let model = Self.model(searchPath: [bin.path])
        model.accessTurnedOn { _ in
            asked += 1
            return bin
        }
        #expect(asked == 1)
        #expect(model.isInstalled)
        model.accessTurnedOn { _ in
            asked += 1
            return nil
        }
        #expect(asked == 1)

        let quiet = Self.model(prompts: false)
        quiet.accessTurnedOn { _ in
            asked += 1
            return bin
        }
        #expect(asked == 1)
    }

    @Test
    func aBuildWithoutTheToolOffersNothing() {
        let model = CommandLineInstallModel(
            tool: CommandLineTool(flavour: .dev), toolPath: nil, store: MemoryCommandLineBookmarkStore(),
            access: PathFolderAccess(), promptsOnTurnOn: true, searchPath: { [] },
            suggestedFolder: { URL(fileURLWithPath: "/nonexistent") })
        var asked = false
        model.accessTurnedOn { _ in
            asked = true
            return nil
        }
        #expect(!asked)
        #expect(model.status == .unavailable)
        #expect(model.actionTitle == nil)
    }

    // MARK: The picker

    @Test
    func thePickerOpensAtTheSuggestedFolderWithAnInstallButton() {
        let suggested = URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true)
        let model = Self.model(suggested: suggested)
        let options = model.pickerOptions()
        #expect(options.directoryURL == suggested)
        #expect(options.prompt == "Install")
        #expect(options.canChooseDirectories)
        #expect(!options.canChooseFiles)
        #expect(!options.allowsMultipleSelection)
        #expect(options.canCreateDirectories)
        #expect(options.showsHiddenFiles)
        #expect(options.message.contains("knot-dev"))
        #expect(options.message.contains("PATH"))
    }

    @Test
    func suggestsHomebrewThenUsrLocalThenTheRealHomesLocalBin() {
        let home = "/Users/synthetic"
        #expect(
            CommandLineSuggestedFolder.suggested(home: home, isOwnedFolder: { _ in true }, isFolder: { _ in true }).path
                == "/opt/homebrew/bin")
        #expect(
            CommandLineSuggestedFolder.suggested(
                home: home, isOwnedFolder: { $0 == "/usr/local/bin" }, isFolder: { _ in true }
            ).path == "/usr/local/bin")
        #expect(
            CommandLineSuggestedFolder.suggested(
                home: home, isOwnedFolder: { _ in false }, isFolder: { $0 == "/Users/synthetic/.local/bin" }
            ).path == "/Users/synthetic/.local/bin")
        #expect(
            CommandLineSuggestedFolder.suggested(home: home, isOwnedFolder: { _ in false }, isFolder: { _ in false })
                .path == "/Users/synthetic")
    }

    @Test
    func theRealHomeIsNotTheSandboxContainer() {
        #expect(!CommandLineSuggestedFolder.realHome().contains("/Library/Containers/"))
    }

    // MARK: The ordered search path

    @Test(arguments: [("2-other", "10-knot"), ("!other", "2-knot"), ("2-a", "02-z"), ("10", "10-a"), ("a", "b")])
    func ordersPathsDAsPathHelperDoes(first: String, second: String) {
        #expect(CommandLineSearchPath.pathHelperOrder(first, second))
        #expect(!CommandLineSearchPath.pathHelperOrder(second, first))
    }

    @Test
    func buildsTheSearchPathFromEtcPathsThenPathsDThenPATH() {
        let found = CommandLineSearchPath.ordered(
            etcPaths: "/usr/local/bin\n/usr/bin\n\n /bin \n",
            pathsD: [
                ("10-knot", "/ten\n"), ("2-other", "/two\n"), ("!other", "/bang\n"), ("02-z", "/zz\n"),
                ("2-a", "/aa\n/usr/bin\n"),
            ],
            processPATH: "/usr/bin:/opt/extra::/ten")
        #expect(found == ["/usr/local/bin", "/usr/bin", "/bin", "/bang", "/aa", "/two", "/zz", "/ten", "/opt/extra"])
    }

    @Test
    func homebrewIsSuggestedYetOffPathWhenTheSearchPathLacksIt() {
        let suggested = CommandLineSuggestedFolder.suggested(
            home: "/Users/synthetic", isOwnedFolder: { $0 == "/opt/homebrew/bin" }, isFolder: { _ in true })
        #expect(suggested.path == "/opt/homebrew/bin")
        let searchPath = CommandLineSearchPath.ordered(
            etcPaths: "/usr/local/bin\n/usr/bin\n/bin\n/usr/sbin\n/sbin\n", pathsD: [],
            processPATH: "/usr/bin:/bin:/usr/sbin:/sbin")
        let note = CommandLineSearchPath.classify(
            folder: suggested, command: "knot", searchPath: searchPath, isExecutable: { _ in false })
        #expect(note == .offPath)
        #expect(
            note?.message(command: "knot")
                == "This folder isn’t on the system’s default PATH, so a new Terminal window may not find knot.")
    }

    @Test
    func anEarlierExecutableOfTheSameNameShadowsTheCommand() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let earlier = try scratch.folder("earlier")
        let chosen = try scratch.folder("chosen")
        let shadow = earlier.appending(path: "knot-dev")
        try scratch.write("#!/bin/sh\n", to: shadow, mode: 0o755)

        let model = Self.model(
            store: MemoryCommandLineBookmarkStore(), searchPath: [earlier.path, chosen.path + "/"])
        model.choose { _ in chosen }
        #expect(
            model.status == .installed(path: chosen.appending(path: "knot-dev").path, note: .shadowed(by: shadow.path)))
        #expect(model.noteText?.contains(shadow.path) == true)

        // Not executable, it shadows nothing; after the chosen folder, it shadows nothing either.
        #expect(chmod(shadow.path, 0o644) == 0)
        #expect(
            CommandLineSearchPath.classify(
                folder: chosen, command: "knot-dev", searchPath: [earlier.path, chosen.path])
                == nil)
        #expect(chmod(shadow.path, 0o755) == 0)
        #expect(
            CommandLineSearchPath.classify(
                folder: chosen, command: "knot-dev", searchPath: [chosen.path, earlier.path])
                == nil)
        // A folder of that name is no command.
        try FileManager.default.removeItem(at: shadow)
        _ = try scratch.folder("earlier/knot-dev")
        #expect(
            CommandLineSearchPath.classify(
                folder: chosen, command: "knot-dev", searchPath: [earlier.path, chosen.path])
                == nil)
    }

    // MARK: Words and entitlements

    @Test
    func noSentenceHoldsAShellCommandOrMCP() {
        let sentences = [
            CommandLineInstallProblem.occupied(.file, path: "/x/knot").message(command: "knot"),
            CommandLineInstallProblem.occupied(.symbolicLink, path: "/x/knot").message(command: "knot"),
            CommandLineInstallProblem.occupied(.directory, path: "/x/knot").message(command: "knot"),
            CommandLineInstallProblem.unwritable(folder: "/x", code: EACCES).message(command: "knot"),
            CommandLineInstallProblem.unwritable(folder: "/x", code: EIO).message(command: "knot"),
            CommandLineInstallProblem.missingFolder("/x").message(command: "knot"),
            CommandLineInstallProblem.bookmarkFailed(folder: "/x").message(command: "knot"),
            CommandLineSearchPath.Note.offPath.message(command: "knot"),
            CommandLineSearchPath.Note.shadowed(by: "/x/knot").message(command: "knot"),
            CommandLinePickerOptions(command: "knot", directoryURL: URL(fileURLWithPath: "/x")).message,
        ]
        for sentence in sentences {
            for phrase in ["$", "export", "sudo", "chmod", "mkdir", "mcp", "MCP", "claude", "`", ">"] {
                #expect(!sentence.contains(phrase), "\(sentence)")
            }
        }
    }

    @Test(arguments: ["Knot-macOS-local.entitlements", "Knot-macOS-team.entitlements"])
    func bothMacEntitlementsMayWriteAUserSelectedExecutable(file: String) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: file)
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let entitlements = try #require(plist as? [String: Any])
        #expect(entitlements["com.apple.security.files.user-selected.executable"] as? Bool == true)
        #expect(entitlements["com.apple.security.files.user-selected.read-write"] as? Bool == true)
    }

    // MARK: Helpers

    static let tool = "/Applications/Knot Dev.app/Contents/MacOS/knot-dev"

    static func model(
        store: MemoryCommandLineBookmarkStore = MemoryCommandLineBookmarkStore(),
        access: PathFolderAccess = PathFolderAccess(), searchPath: [String] = [], prompts: Bool = true,
        suggested: URL = URL(fileURLWithPath: "/nonexistent", isDirectory: true)
    ) -> CommandLineInstallModel {
        CommandLineInstallModel(
            tool: CommandLineTool(flavour: .dev), toolPath: tool, store: store, access: access,
            promptsOnTurnOn: prompts, searchPath: { searchPath }, suggestedFolder: { suggested })
    }
}

/// Bookmarks as plain paths: a unit test is not sandboxed, and its folders need no scope.
@MainActor
final class PathFolderAccess: CommandLineFolderAccess {
    var refusesBookmarks = false
    var staleOnce = false
    private(set) var made: [String] = []

    static func data(_ folder: URL) -> Data { Data("path:\(folder.path)|".utf8) }

    func bookmark(for folder: URL) throws -> Data {
        if refusesBookmarks { throw CocoaError(.fileWriteNoPermission) }
        made.append(folder.path)
        return Self.data(folder)
    }

    func resolve(_ bookmark: Data) throws -> (folder: URL, isStale: Bool) {
        guard var text = String(data: bookmark, encoding: .utf8), text.hasPrefix("path:") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text.removeFirst("path:".count)
        if text.hasSuffix("|") { text.removeLast() }
        let stale = staleOnce
        staleOnce = false
        return (URL(fileURLWithPath: text, isDirectory: true), stale)
    }

    func startAccessing(_ folder: URL) -> Bool { true }
    func stopAccessing(_ folder: URL) {}
}

/// A temporary folder of one test, with a space and a quote in its path.
struct Scratch {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "Knot CLI installer's tests \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func folder(_ name: String, mode: Int16 = 0o755) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    func write(_ text: String, to url: URL, mode: Int16) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func mode(_ url: URL) -> Int {
        var info = Darwin.stat()
        guard lstat(url.path, &info) == 0 else { return -1 }
        return Int(info.st_mode & 0o7777)
    }

    /// A stand-in for the tool inside an app bundle: a script that prints its arguments.
    func tool(in app: String, script: String) throws -> String {
        let folder = try self.folder("\(app)/Contents/MacOS")
        let url = folder.appending(path: "knot-dev")
        try write("#!/bin/sh\n" + script, to: url, mode: 0o755)
        return url.path
    }

    func remove() {
        // A locked folder is opened again first, so that its removal succeeds.
        if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in walker {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }
}
