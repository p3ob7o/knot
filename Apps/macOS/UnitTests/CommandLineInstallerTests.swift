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
        // Noncanonical quoting (adjacent empty or split single quotes) is rejected.
        #expect(
            CommandLineShim.parse("#!/bin/sh\nexec ''/Applications/Knot.app/Contents/MacOS/knot-cli'' \"$@\"\n") == nil)
        #expect(
            CommandLineShim.parse(
                "#!/bin/sh\nexec '/Applications/''Knot.app/Contents/MacOS/knot-cli' \"$@\"\n") == nil)
    }

    @Test
    func roundTripsAToolPathContainingANewline() {
        let path = "/Users/synthetic/Line\nBreak/Knot Dev.app/Contents/MacOS/knot-dev"
        let text = CommandLineShim.text(toolPath: path)
        #expect(CommandLineShim.parse(text) == .init(target: path, marked: true))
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

    @Test
    func modeRepairActsOnTheVerifiedDescriptorNotAReplacementSymlink() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: command, mode: 0o644)
        let victim = try scratch.folder("elsewhere").appending(path: "victim")
        try scratch.write("private", to: victim, mode: 0o600)

        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) {
            try? FileManager.default.removeItem(at: command)
            try? FileManager.default.createSymbolicLink(at: command, withDestinationURL: victim)
        }
        guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
            Issue.record("Expected interrupted rollback with preserved path, got \(result)")
            return
        }
        #expect(path == command.path)
        #expect(FileManager.default.fileExists(atPath: preservedAt))
        #expect(scratch.mode(victim) == 0o600)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.path) == victim.path)
    }

    @Test
    func staleReplacementRollsBackUntouchedWhenReplacedByAFileLinkOrDirectory() throws {
        let stale = CommandLineShim.text(toolPath: "/Old/Knot Dev.app/Contents/MacOS/knot-dev")

        // 1. Replaced by an unrelated file.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) {
                try? FileManager.default.removeItem(at: command)
                try? scratch.write("#!/bin/sh\necho keep me\n", to: command, mode: 0o640)
            }
            guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
                Issue.record("Expected interrupted rollback, got \(result)")
                return
            }
            #expect(path == command.path)
            #expect(FileManager.default.fileExists(atPath: preservedAt))
            #expect(try scratch.text(command) == "#!/bin/sh\necho keep me\n")
            #expect(scratch.mode(command) == 0o640)
        }

        // 2. Replaced by a symbolic link.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)
            let target = try scratch.folder("elsewhere").appending(path: "other")
            try scratch.write("other", to: target, mode: 0o600)

            let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) {
                try? FileManager.default.removeItem(at: command)
                try? FileManager.default.createSymbolicLink(at: command, withDestinationURL: target)
            }
            guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
                Issue.record("Expected interrupted rollback, got \(result)")
                return
            }
            #expect(path == command.path)
            #expect(FileManager.default.fileExists(atPath: preservedAt))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.path) == target.path)
            #expect(try scratch.text(target) == "other")
        }

        // 3. Replaced by a non-empty directory.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) {
                try? FileManager.default.removeItem(at: command)
                if let dir = try? scratch.folder("bin/knot-dev") {
                    try? scratch.write("kept", to: dir.appending(path: "inside"), mode: 0o644)
                }
            }
            guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
                Issue.record("Expected interrupted rollback, got \(result)")
                return
            }
            #expect(path == command.path)
            #expect(FileManager.default.fileExists(atPath: preservedAt))
            #expect(try scratch.text(command.appending(path: "inside")) == "kept")
        }

        // 4. Overwritten in place on the same inode with unrelated content.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) {
                if let handle = try? FileHandle(forWritingTo: command) {
                    try? handle.truncate(atOffset: 0)
                    try? handle.write(contentsOf: Data("#!/bin/sh\necho overwritten in place\n".utf8))
                    try? handle.close()
                }
            }
            guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
                Issue.record("Expected interrupted rollback, got \(result)")
                return
            }
            #expect(path == command.path)
            #expect(FileManager.default.fileExists(atPath: preservedAt))
            #expect(try scratch.text(command) == "#!/bin/sh\necho overwritten in place\n")
        }
    }

    @Test
    func modeRepairLeavesInPlaceOverwrittenContentNonExecutableAndUntouched() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let command = bin.appending(path: "knot-dev")
        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: command, mode: 0o644)

        let result = CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin) {
            if let handle = try? FileHandle(forWritingTo: command) {
                try? handle.truncate(atOffset: 0)
                try? handle.write(contentsOf: Data("#!/bin/sh\necho private data\n".utf8))
                try? handle.close()
            }
        }
        guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
            Issue.record("Expected interrupted rollback, got \(result)")
            return
        }
        #expect(path == command.path)
        #expect(FileManager.default.fileExists(atPath: preservedAt))
        #expect(scratch.mode(command) == 0o644)
        #expect(try scratch.text(command) == "#!/bin/sh\necho private data\n")
    }

    @Test
    func rollbackPreservesAConcurrentlyPlacedEntryAndReportsItsRecoveryPath() throws {
        let stale = CommandLineShim.text(toolPath: "/Old/Knot Dev.app/Contents/MacOS/knot-dev")

        // 1. A third entry C replaces our temp shim at `destination` before rollback swap 2:
        // U returns to `destination`, C is preserved at the reported recovery path (never unlinked).
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(
                command: "knot-dev", toolPath: Self.tool, in: bin,
                beforeReplace: {
                    try? FileManager.default.removeItem(at: command)
                    try? scratch.write("#!/bin/sh\necho keep U\n", to: command, mode: 0o640)
                },
                beforeRollback: {
                    try? FileManager.default.removeItem(at: command)
                    try? scratch.write("#!/bin/sh\necho keep C\n", to: command, mode: 0o600)
                })
            guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
                Issue.record("Expected interrupted rollback, got \(result)")
                return
            }
            #expect(path == command.path)
            #expect(try scratch.text(command) == "#!/bin/sh\necho keep U\n")
            #expect(try scratch.text(URL(fileURLWithPath: preservedAt)) == "#!/bin/sh\necho keep C\n")
        }

        // 2. Destination vanishes before rollback: RENAME_EXCL restores U cleanly with no temp file.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(
                command: "knot-dev", toolPath: Self.tool, in: bin,
                beforeReplace: {
                    try? FileManager.default.removeItem(at: command)
                    try? scratch.write("#!/bin/sh\necho keep U\n", to: command, mode: 0o640)
                },
                beforeRollback: {
                    try? FileManager.default.removeItem(at: command)
                })
            #expect(result == .failure(.occupied(.file, path: command.path)))
            #expect(try scratch.text(command) == "#!/bin/sh\necho keep U\n")
            #expect(try FileManager.default.contentsOfDirectory(atPath: bin.path) == ["knot-dev"])
        }

        // 3. Restoration swap fails (folder becomes read-only): U stays preserved at the reported
        // recovery path and is never unlinked.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(
                command: "knot-dev", toolPath: Self.tool, in: bin,
                beforeReplace: {
                    try? FileManager.default.removeItem(at: command)
                    try? scratch.write("#!/bin/sh\necho keep U\n", to: command, mode: 0o640)
                },
                beforeRollback: {
                    _ = chmod(bin.path, 0o555)
                })
            _ = chmod(bin.path, 0o755)
            guard case .failure(.interrupted(let path, let preservedAt?)) = result else {
                Issue.record("Expected interrupted rollback, got \(result)")
                return
            }
            #expect(path == command.path)
            #expect(try scratch.text(URL(fileURLWithPath: preservedAt)) == "#!/bin/sh\necho keep U\n")
        }

        // 4. The temporary entry moves away before rollback: restoration fails without claiming
        // the file is still at the old temporary path.
        do {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let bin = try scratch.folder("bin")
            let command = bin.appending(path: "knot-dev")
            try scratch.write(stale, to: command, mode: 0o755)

            let result = CommandLineInstaller.install(
                command: "knot-dev", toolPath: Self.tool, in: bin,
                beforeReplace: {
                    try? FileManager.default.removeItem(at: command)
                    try? scratch.write("#!/bin/sh\necho keep U\n", to: command, mode: 0o640)
                },
                beforeRollback: {
                    if let entries = try? FileManager.default.contentsOfDirectory(atPath: bin.path),
                        let tempName = entries.first(where: { $0 != "knot-dev" })
                    {
                        try? FileManager.default.moveItem(
                            at: bin.appending(path: tempName), to: scratch.root.appending(path: "moved-away"))
                    }
                })
            #expect(result == .failure(.interrupted(path: command.path, preservedAt: nil)))
            #expect(try scratch.text(scratch.root.appending(path: "moved-away")) == "#!/bin/sh\necho keep U\n")
        }
    }

    @Test
    func aclAndExecuteBitChecksMatchKernelExecutionRulesAndExplainFailure() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let user = NSUserName()
        let folderA = try scratch.folder("A")
        let folderB = try scratch.folder("B")
        let commandB = folderB.appending(path: "knot-dev")

        // 1. A 0644 shim with an allow-execute ACL passes access(X_OK) on macOS yet XNU refuses
        // execution without any execute mode bit; Knot must report executable == false.
        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: commandB, mode: 0o644)
        let allowACL = Process()
        allowACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
        allowACL.arguments = ["+a", "user:\(user) allow execute", commandB.path]
        try allowACL.run()
        allowACL.waitUntilExit()
        #expect(allowACL.terminationStatus == 0)
        #expect(
            CommandLineEntry.inspect(commandB)
                == .shim(.init(target: Self.tool, marked: true), executable: false))
        #expect(
            CommandLineInstallModel.status(
                in: folderB, tool: CommandLineTool(flavour: .dev), toolPath: Self.tool, searchPath: { [folderB.path] })
                == .needsUpdate(path: commandB.path))

        // 2. A 0755 owner-held shim with a deny-execute ACL is also non-executable.
        try FileManager.default.removeItem(at: commandB)
        try scratch.write(CommandLineShim.text(toolPath: Self.tool), to: commandB, mode: 0o755)
        let denyFile = Process()
        denyFile.executableURL = URL(fileURLWithPath: "/bin/chmod")
        denyFile.arguments = ["+a", "user:\(user) deny execute", commandB.path]
        try denyFile.run()
        denyFile.waitUntilExit()
        #expect(denyFile.terminationStatus == 0)
        #expect(
            CommandLineEntry.inspect(commandB)
                == .shim(.init(target: Self.tool, marked: true), executable: false))
        #expect(
            CommandLineInstallModel.status(
                in: folderB, tool: CommandLineTool(flavour: .dev), toolPath: Self.tool, searchPath: { [folderB.path] })
                == .needsUpdate(path: commandB.path))

        // 3. With an inherited execute-denying ACL on folder B, verification preserves A's
        // working bookmark and explains that macOS won't run the command from folder B.
        try FileManager.default.removeItem(at: commandB)
        let denyFolder = Process()
        denyFolder.executableURL = URL(fileURLWithPath: "/bin/chmod")
        denyFolder.arguments = ["+a", "user:\(user) deny execute,only_inherit,file_inherit", folderB.path]
        try denyFolder.run()
        denyFolder.waitUntilExit()
        #expect(denyFolder.terminationStatus == 0)

        let store = MemoryCommandLineBookmarkStore()
        let model = Self.model(store: store, searchPath: [folderA.path, folderB.path])
        model.choose { _ in CommandLinePickedFolder(url: folderA) }
        let installedA = CommandLineInstallModel.Status.installed(
            path: folderA.appending(path: "knot-dev").path, note: nil)
        #expect(model.status == installedA)
        let bookmarkA = store.bookmark

        model.choose { _ in CommandLinePickedFolder(url: folderB) }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(
            model.problem
                == CommandLineInstallProblem.notExecutable(path: commandB.path).message(command: "knot-dev"))

        // 4. If another Knot build replaces the executable shim in folder C before verification,
        // Settings reports a concurrent change rather than blaming macOS execute permissions.
        let folderC = try scratch.folder("C")
        let commandC = folderC.appending(path: "knot-dev")
        let raceAccess = PathFolderAccess()
        raceAccess.onResolve = { folder in
            if folder.path == folderC.path {
                try? scratch.write(
                    CommandLineShim.text(toolPath: "/Other/Knot Dev.app/Contents/MacOS/knot-dev"),
                    to: commandC, mode: 0o755)
            }
        }
        let raceStore = MemoryCommandLineBookmarkStore(bookmark: PathFolderAccess.data(folderA))
        let raceModel = Self.model(store: raceStore, access: raceAccess, searchPath: [folderA.path, folderC.path])
        raceModel.refresh()
        raceModel.choose { _ in CommandLinePickedFolder(url: folderC) }
        #expect(raceStore.bookmark == PathFolderAccess.data(folderA))
        #expect(raceModel.status == installedA)
        #expect(
            raceModel.problem
                == CommandLineInstallProblem.interrupted(path: commandC.path, preservedAt: nil).message(
                    command: "knot-dev"))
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

    @Test
    func anUnusableStaleBookmarkRenewalKeepsTheWorkingBookmark() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        _ = try CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: bin).get()
        let original = Data("path:\(bin.path)".utf8)
        let expectedStatus = CommandLineInstallModel.Status.installed(
            path: bin.appending(path: "knot-dev").path, note: nil)

        // Renewal fails to resolve: working bookmark is preserved across refreshes.
        let resolveAccess = PathFolderAccess()
        resolveAccess.staleOnce = true
        resolveAccess.refusedResolveBookmarks.insert(PathFolderAccess.data(bin))
        let resolveStore = MemoryCommandLineBookmarkStore(bookmark: original)
        let resolveModel = Self.model(store: resolveStore, access: resolveAccess, searchPath: [bin.path])
        resolveModel.refresh()
        #expect(resolveModel.status == expectedStatus)
        #expect(resolveStore.bookmark == original)
        resolveModel.refresh()
        #expect(resolveModel.status == expectedStatus)
        #expect(resolveStore.bookmark == original)

        // Renewal resolves but fails startAccessing: working bookmark is preserved too.
        let scopeAccess = PathFolderAccess()
        scopeAccess.staleOnce = true
        scopeAccess.refuseStartOnCall = 2
        let scopeStore = MemoryCommandLineBookmarkStore(bookmark: original)
        let scopeModel = Self.model(store: scopeStore, access: scopeAccess, searchPath: [bin.path])
        scopeModel.refresh()
        #expect(scopeModel.status == expectedStatus)
        #expect(scopeStore.bookmark == original)
        scopeModel.refresh()
        #expect(scopeModel.status == expectedStatus)
        #expect(scopeStore.bookmark == original)
    }

    // MARK: Installing through the model

    @Test
    func installingSavesTheBookmarkAndVerifiesTheShim() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let store = MemoryCommandLineBookmarkStore()
        let model = Self.model(store: store, searchPath: [bin.path])
        model.choose { _ in CommandLinePickedFolder(url: bin) }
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
        model.choose { _ in CommandLinePickedFolder(url: folderA) }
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
        #expect(offered?.directoryURL?.path == folderA.path)
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem == nil)

        // Unwritable: A stays, B's reason shows.
        let locked = try scratch.folder("B-locked", mode: 0o555)
        model.choose { _ in CommandLinePickedFolder(url: locked) }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem == "Knot can’t write to \(locked.path). Choose a folder you can write to.")

        // An unrelated file in B: A stays, the file is untouched.
        let folderB = try scratch.folder("B")
        let unrelated = folderB.appending(path: "knot-dev")
        try scratch.write("#!/bin/sh\necho mine\n", to: unrelated, mode: 0o755)
        model.choose { _ in CommandLinePickedFolder(url: folderB) }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(try scratch.text(unrelated) == "#!/bin/sh\necho mine\n")
        #expect(model.problem?.contains("wasn’t installed by Knot") == true)

        // B's shim written but its folder's access not kept: A stays.
        let folderC = try scratch.folder("C")
        access.refusesBookmarks = true
        model.choose { _ in CommandLinePickedFolder(url: folderC) }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem != nil)
        access.refusesBookmarks = false

        // B's bookmark created but fails to resolve: A stays.
        let folderC2 = try scratch.folder("C2")
        access.refusedResolvePaths.insert(folderC2.path)
        #expect(!model.install(into: folderC2))
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem != nil)
        access.refusedResolvePaths.removeAll()

        // B's bookmark resolves but refuses security scope activation: A stays.
        let folderC3 = try scratch.folder("C3")
        access.refusedStartPaths.insert(folderC3.path)
        model.choose { _ in CommandLinePickedFolder(url: folderC3) }
        #expect(store.bookmark == bookmarkA)
        #expect(model.status == installedA)
        #expect(model.problem != nil)
        access.refusedStartPaths.removeAll()

        // A folder change that succeeds moves the bookmark.
        let folderD = try scratch.folder("D")
        model.choose { _ in CommandLinePickedFolder(url: folderD) }
        #expect(store.bookmark == PathFolderAccess.data(folderD))
        #expect(model.status == .installed(path: folderD.appending(path: "knot-dev").path, note: .offPath))
        #expect(model.problem == nil)
    }

    @Test
    func pickerIncomingGrantIsReleasedBeforeVerificationAndOnFailure() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let locked = try scratch.folder("locked", mode: 0o555)
        let access = PathFolderAccess()
        var released = 0
        var releasedBeforeResolve: Bool?
        access.onResolve = { _ in
            if releasedBeforeResolve == nil { releasedBeforeResolve = (released == 1) }
        }
        let model = Self.model(access: access, searchPath: [bin.path])

        model.choose { _ in
            CommandLinePickedFolder(url: bin) { released += 1 }
        }
        #expect(released == 1)
        #expect(releasedBeforeResolve == true)
        #expect(access.startedCount == access.stoppedCount)
        #expect(access.activeScopes == 0)

        var failedReleased = 0
        let startsBeforeFailure = access.startedCount
        model.choose { _ in
            CommandLinePickedFolder(url: locked) { failedReleased += 1 }
        }
        #expect(failedReleased == 1)
        // Refresh still inspects the earlier saved bookmark, and every start is balanced.
        #expect(access.startedCount == access.stoppedCount)
        #expect(access.startedCount == startsBeforeFailure + 1)
    }

    @Test
    func withoutAnInstallAFailureSaysNotInstalledAndWhy() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let locked = try scratch.folder("locked", mode: 0o555)
        let model = Self.model()
        model.choose { _ in CommandLinePickedFolder(url: locked) }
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
            return CommandLinePickedFolder(url: bin)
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
            return CommandLinePickedFolder(url: bin)
        }
        #expect(asked == 1)
    }

    @Test
    func reentrantChooseCallIsIgnoredWhilePickerIsOpen() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")
        let model = Self.model(searchPath: [bin.path])
        var outerCalls = 0
        var innerCalls = 0
        model.choose { _ in
            outerCalls += 1
            model.choose { _ in
                innerCalls += 1
                return CommandLinePickedFolder(url: bin)
            }
            return CommandLinePickedFolder(url: bin)
        }
        #expect(outerCalls == 1)
        #expect(innerCalls == 0)
        #expect(model.isInstalled)
    }

    @Test
    func overlappingAccessChangesPromptAtMostOnceAndRespectFailedOrReversedSaves() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bin = try scratch.folder("bin")

        // 1. Overlapping enable calls while first save is suspended prompt at most once.
        do {
            let model = Self.model(searchPath: [bin.path])
            var enabled = false
            var saves = 0
            var prompts = 0
            var resumeSave: CheckedContinuation<Void, Never>?
            let first = Task {
                await model.applyAccessChange(
                    true,
                    isEnabled: { enabled },
                    save: { target in
                        saves += 1
                        await withCheckedContinuation { resumeSave = $0 }
                        enabled = target
                        return true
                    },
                    pick: { _ in
                        prompts += 1
                        return CommandLinePickedFolder(url: bin)
                    })
            }
            while resumeSave == nil { await Task.yield() }
            let second = Task {
                await model.applyAccessChange(
                    true,
                    isEnabled: { enabled },
                    save: { target in
                        saves += 1
                        enabled = target
                        return true
                    },
                    pick: { _ in
                        prompts += 1
                        return CommandLinePickedFolder(url: bin)
                    })
            }
            await second.value
            resumeSave?.resume()
            await first.value
            #expect(saves == 1)
            #expect(prompts == 1)
            #expect(enabled)
        }

        // 2. A failed save never prompts.
        do {
            let model = Self.model(searchPath: [bin.path])
            var prompts = 0
            await model.applyAccessChange(
                true,
                isEnabled: { false },
                save: { _ in false },
                pick: { _ in
                    prompts += 1
                    return CommandLinePickedFolder(url: bin)
                })
            #expect(prompts == 0)
        }

        // 3. Turning off while enable is saving skips the prompt and applies off.
        do {
            let model = Self.model(searchPath: [bin.path])
            var enabled = false
            var savedTargets: [Bool] = []
            var prompts = 0
            var resumeSave: CheckedContinuation<Void, Never>?
            let first = Task {
                await model.applyAccessChange(
                    true,
                    isEnabled: { enabled },
                    save: { target in
                        savedTargets.append(target)
                        if target {
                            await withCheckedContinuation { resumeSave = $0 }
                        }
                        enabled = target
                        return true
                    },
                    pick: { _ in
                        prompts += 1
                        return CommandLinePickedFolder(url: bin)
                    })
            }
            while resumeSave == nil { await Task.yield() }
            await model.applyAccessChange(
                false,
                isEnabled: { enabled },
                save: { target in
                    savedTargets.append(target)
                    enabled = target
                    return true
                },
                pick: { _ in
                    prompts += 1
                    return nil
                })
            resumeSave?.resume()
            await first.value
            #expect(savedTargets == [true, false])
            #expect(prompts == 0)
            #expect(!enabled)
        }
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
            CommandLineSuggestedFolder.suggested(home: home, isOwnedFolder: { _ in true }, isFolder: { _ in true })?
                .path == "/opt/homebrew/bin")
        #expect(
            CommandLineSuggestedFolder.suggested(
                home: home, isOwnedFolder: { $0 == "/usr/local/bin" }, isFolder: { _ in true }
            )?.path == "/usr/local/bin")
        #expect(
            CommandLineSuggestedFolder.suggested(
                home: home, isOwnedFolder: { _ in false }, isFolder: { $0 == "/Users/synthetic/.local/bin" }
            )?.path == "/Users/synthetic/.local/bin")
        #expect(
            CommandLineSuggestedFolder.suggested(home: home, isOwnedFolder: { _ in false }, isFolder: { _ in false })?
                .path == "/Users/synthetic")
        #expect(
            CommandLineSuggestedFolder.suggested(home: nil, isOwnedFolder: { _ in false }, isFolder: { _ in true })
                == nil)
    }

    @Test
    func theRealHomeIsNotTheSandboxContainer() throws {
        let home = try #require(CommandLineSuggestedFolder.realHome())
        #expect(!home.contains("/Library/Containers/"))
    }

    @Test
    func isOwnedFolderAcceptsRealOwnedDirectoryAndRejectsLinksAndSystemFolders() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let owned = try scratch.folder("owned")
        let link = scratch.root.appending(path: "owned-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: owned)
        let file = scratch.root.appending(path: "plain-file")
        try scratch.write("x", to: file, mode: 0o644)

        #expect(CommandLineSuggestedFolder.isOwnedFolder(owned.path))
        #expect(!CommandLineSuggestedFolder.isOwnedFolder(link.path))
        #expect(!CommandLineSuggestedFolder.isOwnedFolder(file.path))
        #expect(!CommandLineSuggestedFolder.isOwnedFolder("/usr/bin"))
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
            etcPaths: "/usr/local/bin\n/usr/bin\n\n /bin \n# kept\n/first:/second\n",
            pathsD: [
                ("10-knot", "/ten\n"), ("2-other", "/two:/two-b\n"), ("!other", "/bang\n"), ("02-z", "/zz\n"),
                ("2-a", "/aa\n/usr/bin\n"),
            ],
            processPATH: "/usr/bin:/opt/extra::/ten")
        #expect(
            found
                == [
                    "/usr/local/bin", "/usr/bin", " /bin ", "# kept", "/first", "/second", "/bang", "/aa", "/two",
                    "/two-b", "/zz", "/ten", "/opt/extra",
                ])
        #expect(
            CommandLineSearchPath.classify(
                folder: URL(fileURLWithPath: "/second", isDirectory: true), command: "knot",
                searchPath: found, isExecutable: { _ in false }) == nil)
    }

    @Test
    func liveSearchPathIgnoresSymlinksAndDirectoriesInPathsD() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let etcPaths = scratch.root.appending(path: "paths")
        try scratch.write("/usr/bin\n", to: etcPaths, mode: 0o644)
        let pathsD = try scratch.folder("paths.d")
        try scratch.write("/from-regular\n", to: pathsD.appending(path: "10-regular"), mode: 0o644)
        let external = scratch.root.appending(path: "external-entry")
        try scratch.write("/from-symlink\n", to: external, mode: 0o644)
        try FileManager.default.createSymbolicLink(
            at: pathsD.appending(path: "05-symlink"), withDestinationURL: external)
        _ = try scratch.folder("paths.d/01-dir")

        let found = CommandLineSearchPath.live(
            etcPathsPath: etcPaths.path, pathsDDirectory: pathsD.path, processPATH: "/from-env")
        #expect(found == ["/usr/bin", "/from-regular", "/from-env"])
    }

    @Test
    func directorySymlinkOnPathMatchesTheRealInstallFolder() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let realBin = try scratch.folder("real-bin")
        let aliasBin = scratch.root.appending(path: "alias-bin")
        try FileManager.default.createSymbolicLink(at: aliasBin, withDestinationURL: realBin)
        _ = try CommandLineInstaller.install(command: "knot-dev", toolPath: Self.tool, in: realBin).get()

        #expect(
            CommandLineSearchPath.classify(
                folder: realBin, command: "knot-dev", searchPath: [aliasBin.path]) == nil)
        #expect(
            CommandLineSearchPath.classify(
                folder: realBin, command: "knot-dev", searchPath: [aliasBin.path, realBin.path]) == nil)
    }

    @Test
    func homebrewIsSuggestedYetOffPathWhenTheSearchPathLacksIt() throws {
        let suggested = try #require(
            CommandLineSuggestedFolder.suggested(
                home: "/Users/synthetic", isOwnedFolder: { $0 == "/opt/homebrew/bin" }, isFolder: { _ in true }))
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
        model.choose { _ in CommandLinePickedFolder(url: chosen) }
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
            CommandLineInstallProblem.notExecutable(path: "/x/knot").message(command: "knot"),
            CommandLineInstallProblem.interrupted(path: "/x/knot", preservedAt: "/x/.knot.tmp").message(
                command: "knot"),
            CommandLineInstallProblem.interrupted(path: "/x/knot", preservedAt: nil).message(command: "knot"),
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
    var refusedResolvePaths: Set<String> = []
    var refusedResolveBookmarks: Set<Data> = []
    var refusedStartPaths: Set<String> = []
    var refuseStartOnCall: Int?
    var staleOnce = false
    var onResolve: (@MainActor (URL) -> Void)?
    private(set) var made: [String] = []
    private(set) var startedCount = 0
    private(set) var stoppedCount = 0
    private(set) var activeScopes = 0
    private var startAttempts = 0

    static func data(_ folder: URL) -> Data { Data("path:\(folder.path)|".utf8) }

    func bookmark(for folder: URL) throws -> Data {
        if refusesBookmarks { throw CocoaError(.fileWriteNoPermission) }
        made.append(folder.path)
        return Self.data(folder)
    }

    func resolve(_ bookmark: Data) throws -> (folder: URL, isStale: Bool) {
        if refusedResolveBookmarks.contains(bookmark) { throw CocoaError(.fileReadCorruptFile) }
        guard var text = String(data: bookmark, encoding: .utf8), text.hasPrefix("path:") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text.removeFirst("path:".count)
        if text.hasSuffix("|") { text.removeLast() }
        let folder = URL(fileURLWithPath: text, isDirectory: true)
        onResolve?(folder)
        if refusedResolvePaths.contains(text) { throw CocoaError(.fileReadCorruptFile) }
        let stale = staleOnce
        staleOnce = false
        return (folder, stale)
    }

    func startAccessing(_ folder: URL) -> Bool {
        startAttempts += 1
        if refuseStartOnCall == startAttempts { return false }
        if refusedStartPaths.contains(folder.path) { return false }
        startedCount += 1
        activeScopes += 1
        return true
    }

    func stopAccessing(_ folder: URL) {
        stoppedCount += 1
        activeScopes -= 1
    }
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
