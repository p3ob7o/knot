import AppKit
import Darwin
import Foundation
import KnotCore
import Observation

// The `knot` command on PATH (docs/architecture.md §15, "PATH installation"; WP-33b). The app
// writes a marked `exec` shim into a folder the person picks with the system's folder picker,
// keeps a security-scoped bookmark of that folder, and calls the command installed only when
// the bookmarked folder holds a regular, executable Knot shim that runs this app's own tool.
// Settings shows no shell command to paste.

/// The command a build installs, and the tool inside the app that it runs.
struct CommandLineTool: Equatable, Sendable {
    /// The name on PATH: `knot`, or `knot-dev` in a development build.
    let command: String
    /// The tool's file in `Contents/MacOS`: `knot-cli`, or `knot-dev`.
    let file: String

    init(flavour: StoreLocations.Flavour) {
        switch flavour {
        case .milestone:
            command = "knot"
            file = "knot-cli"
        case .dev:
            command = "knot-dev"
            file = "knot-dev"
        }
    }
}

/// The shim's text, and how Knot recognises a shim it wrote.
enum CommandLineShim {
    static let interpreter = "#!/bin/sh"
    static let marker = "# Installed by Knot"
    /// A shim is three short lines. A file larger than this is not one, and is not read.
    static let largestShim = 4096
    /// The tools a legacy, unmarked shim of WP-34 PR 4's pasted command may run.
    static let legacyTools = ["/Contents/MacOS/knot-cli", "/Contents/MacOS/knot-dev"]

    /// What a recognised shim runs, and whether it carries the marker.
    struct Parsed: Equatable {
        var target: String
        var marked: Bool
    }

    /// The marked shim that runs `toolPath` with the shim's own arguments.
    static func text(toolPath: String) -> String {
        "\(interpreter)\n\(marker)\n\(execLine(toolPath))\n"
    }

    static func execLine(_ toolPath: String) -> String { "exec \(quoted(toolPath)) \"$@\"" }

    /// One single-quoted shell word: every `'` becomes `'"'"'`.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// The shim `text` is, or nil when it is not one Knot wrote: the marked form, or the legacy
    /// two-line form whose tool is Knot's, each with canonical single-quoting and nothing else.
    static func parse(_ text: String) -> Parsed? {
        var body = Substring(text)
        if body.hasSuffix("\n") { body = body.dropLast() }
        let markedPrefix = "\(interpreter)\n\(marker)\n"
        if body.hasPrefix(markedPrefix), let target = execTarget(body.dropFirst(markedPrefix.count)) {
            return Parsed(target: target, marked: true)
        }
        let legacyPrefix = "\(interpreter)\n"
        if body.hasPrefix(legacyPrefix), let target = execTarget(body.dropFirst(legacyPrefix.count)),
            legacyTools.contains(where: { target.hasSuffix($0) })
        {
            return Parsed(target: target, marked: false)
        }
        return nil
    }

    /// The path of `exec '<path>' "$@"`, the word unquoted canonically, or nil for any other text.
    static func execTarget(_ line: Substring) -> String? {
        let prefix = "exec "
        let suffix = " \"$@\""
        guard line.hasPrefix(prefix), line.hasSuffix(suffix), line.count > prefix.count + suffix.count else {
            return nil
        }
        let word = line.dropFirst(prefix.count).dropLast(suffix.count)
        guard let target = unquoted(word), quoted(target) == String(word) else { return nil }
        return target
    }

    /// A word made only of `'…'` runs and `"'"` runs, as `quoted` writes, unquoted.
    static func unquoted(_ word: Substring) -> String? {
        var rest = word
        var value = ""
        guard !rest.isEmpty else { return nil }
        while !rest.isEmpty {
            if rest.hasPrefix("\"'\"") {
                value.append("'")
                rest = rest.dropFirst(3)
            } else if rest.hasPrefix("'") {
                rest = rest.dropFirst()
                guard let end = rest.firstIndex(of: "'") else { return nil }
                value += rest[..<end]
                rest = rest[rest.index(after: end)...]
            } else {
                return nil
            }
        }
        return value.isEmpty ? nil : value
    }
}

/// What sits at `<folder>/<command>`, read without following a symbolic link.
enum CommandLineEntry: Equatable {
    /// What occupies the place when it is not a Knot shim.
    enum Occupant: Equatable {
        case file
        case symbolicLink
        case directory
        case other
    }

    case absent
    case shim(CommandLineShim.Parsed, executable: Bool)
    case unrelated(Occupant)
    /// The place could not be read. It carries the `errno`.
    case unreadable(Int32)

    static func inspect(_ url: URL) -> CommandLineEntry {
        inspectDescriptor(url) { _, _, parsed, executable in
            .shim(parsed, executable: executable)
        }
    }

    fileprivate static func occupant(for mode: mode_t) -> Occupant {
        switch mode & S_IFMT {
        case S_IFLNK: .symbolicLink
        case S_IFDIR: .directory
        case S_IFREG: .file
        default: .other
        }
    }

    /// Inspects `url` without following a symbolic link. When the file is a recognised Knot shim,
    /// invokes `onShim` while the verified regular-file descriptor is still open so repairs can
    /// act on the descriptor rather than reopening a pathname.
    fileprivate static func inspectDescriptor<R>(
        _ url: URL,
        onShim: (Int32, Darwin.stat, CommandLineShim.Parsed, Bool) -> R,
        onOther: (CommandLineEntry) -> R
    ) -> R {
        let path = url.path
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            return onOther(code == ENOENT ? .absent : .unreadable(code))
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return onOther(.unrelated(.symbolicLink))
        case S_IFDIR: return onOther(.unrelated(.directory))
        case S_IFREG: break
        default: return onOther(.unrelated(.other))
        }
        guard info.st_size <= CommandLineShim.largestShim else { return onOther(.unrelated(.file)) }
        // O_NOFOLLOW: a link put in the file's place since the lstat is refused, never read.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return onOther(.absent) }
            if code == ELOOP { return onOther(.unrelated(.symbolicLink)) }
            return onOther(.unreadable(code))
        }
        defer { close(descriptor) }
        var opened = Darwin.stat()
        guard fstat(descriptor, &opened) == 0 else { return onOther(.unreadable(errno)) }
        guard opened.st_mode & S_IFMT == S_IFREG else {
            return onOther(.unrelated(occupant(for: opened.st_mode)))
        }
        guard opened.st_size <= CommandLineShim.largestShim else {
            return onOther(.unrelated(.file))
        }
        var bytes = [UInt8](repeating: 0, count: CommandLineShim.largestShim + 1)
        var count = 0
        while count < bytes.count {
            let read = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress! + count, buffer.count - count)
            }
            if read < 0 {
                if errno == EINTR { continue }
                return onOther(.unreadable(errno))
            }
            if read == 0 { break }
            count += read
        }
        guard count <= CommandLineShim.largestShim, let text = String(bytes: bytes[..<count], encoding: .utf8),
            let parsed = CommandLineShim.parse(text)
        else { return onOther(.unrelated(.file)) }
        let hasExecuteBit = (opened.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0
        var before = Darwin.stat()
        let sameBefore =
            lstat(path, &before) == 0 && before.st_dev == opened.st_dev && before.st_ino == opened.st_ino
        let canExecute = hasExecuteBit && sameBefore && access(path, X_OK) == 0
        var after = Darwin.stat()
        let sameAfter =
            lstat(path, &after) == 0 && after.st_dev == opened.st_dev && after.st_ino == opened.st_ino
        let executable = canExecute && sameAfter
        return onShim(descriptor, opened, parsed, executable)
    }

    private static func inspectDescriptor(
        _ url: URL, onShim: (Int32, Darwin.stat, CommandLineShim.Parsed, Bool) -> CommandLineEntry
    ) -> CommandLineEntry {
        inspectDescriptor(url, onShim: onShim, onOther: { $0 })
    }
}

/// Why an install wrote nothing. Every case leaves what was at the command's place untouched.
enum CommandLineInstallProblem: Error, Equatable {
    /// Something that is not a Knot shim holds the command's name in that folder.
    case occupied(CommandLineEntry.Occupant, path: String)
    /// The folder cannot be written. It carries the `errno`.
    case unwritable(folder: String, code: Int32)
    /// The folder is gone, or is not a folder.
    case missingFolder(String)
    /// This build has no tool to run.
    case noTool
    /// Knot wrote the command but could not keep its access to the folder.
    case bookmarkFailed(folder: String)
    /// Knot wrote the command and kept folder access, but macOS refuses to execute it there.
    case notExecutable(path: String)
    /// Another process changed the command during update; Knot stopped and preserved any extra
    /// file at `preservedAt` (when confirmed present) rather than unlinking by pathname during an
    /// active race.
    case interrupted(path: String, preservedAt: String?)

    /// The sentence Settings shows. It names no shell command.
    func message(command: String) -> String {
        switch self {
        case .occupied(.directory, let path):
            "\(path) is a folder, so Knot left it untouched. Choose another folder."
        case .occupied(.symbolicLink, let path):
            "\(path) is a link that Knot didn’t make, so Knot left it untouched. Choose another folder."
        case .occupied(_, let path):
            "\(path) already exists and wasn’t installed by Knot, so Knot left it untouched. Choose another folder."
        case .unwritable(let folder, let code) where code == EACCES || code == EPERM || code == EROFS:
            "Knot can’t write to \(folder). Choose a folder you can write to."
        case .unwritable(let folder, _):
            "Knot couldn’t install \(command) in \(folder). Choose another folder."
        case .missingFolder(let folder):
            "\(folder) isn’t a folder Knot can find. Choose another folder."
        case .noTool:
            "This build has no command-line tool to install."
        case .bookmarkFailed(let folder):
            "Knot put \(command) in \(folder) but couldn’t keep access to that folder to check it. Choose another folder."
        case .notExecutable(let path):
            "Knot put \(command) at \(path), but macOS won’t run it from that folder. Choose another folder."
        case .interrupted(let path, let preservedAt?):
            "Something else changed \(path) while Knot was updating it, so Knot stopped and kept the extra file at \(preservedAt). Choose another folder."
        case .interrupted(let path, nil):
            "Something else changed \(path) while Knot was updating it, so Knot stopped before finishing. Check the folder before trying again."
        }
    }
}

/// Writes the shim into a folder, after reading what is there without following a link.
enum CommandLineInstaller {
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private enum InspectionPlan {
        case installFresh
        case keepCurrent(Result<URL, CommandLineInstallProblem>)
        case replaceVerified(FileIdentity)
        case fail(CommandLineInstallProblem)
    }

    /// Installs `command` in `folder` to run `toolPath`, and returns the command's path.
    ///
    /// Nothing there: the shim is written beside it and moved into place with `RENAME_EXCL`,
    /// refusing anything that appeared meanwhile. Current marked executable `0755` shim: left
    /// untouched. Wrong-mode, non-executable, stale, or legacy Knot shim: swapped atomically with
    /// a freshly written `0755` shim via `RENAME_SWAP`, verifying the swapped-out inode and shim
    /// contents before unlinking and rolling back if the destination changed meanwhile. Anything
    /// else: nothing is written.
    static func install(
        command: String, toolPath: String, in folder: URL,
        beforeReplace: () -> Void = {},
        beforeRollback: () -> Void = {}
    ) -> Result<URL, CommandLineInstallProblem> {
        let destination = folder.appending(path: command, directoryHint: .notDirectory)
        let shim = CommandLineShim.text(toolPath: toolPath)
        let plan: InspectionPlan = CommandLineEntry.inspectDescriptor(
            destination,
            onShim: { _, opened, parsed, executable in
                if parsed.marked, parsed.target == toolPath, executable, (opened.st_mode & 0o7777) == 0o755 {
                    return .keepCurrent(.success(destination))
                }
                return .replaceVerified(FileIdentity(device: opened.st_dev, inode: opened.st_ino))
            },
            onOther: { entry in
                switch entry {
                case .absent:
                    return .installFresh
                case .unrelated(let occupant):
                    return .fail(.occupied(occupant, path: destination.path))
                case .unreadable(let code):
                    return .fail(
                        code == ENOTDIR ? .missingFolder(folder.path) : .unwritable(folder: folder.path, code: code))
                case .shim:
                    return .fail(.unwritable(folder: folder.path, code: EIO))
                }
            })
        switch plan {
        case .installFresh:
            return write(
                shim, to: destination, in: folder, replacing: nil,
                beforeReplace: beforeReplace, beforeRollback: beforeRollback)
        case .keepCurrent(let result):
            return result
        case .replaceVerified(let identity):
            return write(
                shim, to: destination, in: folder, replacing: identity,
                beforeReplace: beforeReplace, beforeRollback: beforeRollback)
        case .fail(let problem):
            return .failure(problem)
        }
    }

    private static func write(
        _ text: String, to destination: URL, in folder: URL, replacing expected: FileIdentity?,
        beforeReplace: () -> Void,
        beforeRollback: () -> Void
    ) -> Result<URL, CommandLineInstallProblem> {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            return .failure(.missingFolder(folder.path))
        }
        let temporary = folder.appending(
            path: ".\(destination.lastPathComponent).knot-install-\(UUID().uuidString)", directoryHint: .notDirectory)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .failure(.unwritable(folder: folder.path, code: errno)) }
        var failure: Int32?
        let bytes = Array(text.utf8)
        var written = 0
        while written < bytes.count, failure == nil {
            let count = bytes.withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress! + written, buffer.count - written)
            }
            if count < 0 {
                if errno != EINTR { failure = errno }
            } else {
                written += count
            }
        }
        if failure == nil, fchmod(descriptor, 0o755) != 0 { failure = errno }
        if failure == nil, fsync(descriptor) != 0 { failure = errno }
        if close(descriptor) != 0, failure == nil { failure = errno }
        if let failure {
            unlink(temporary.path)
            return .failure(.unwritable(folder: folder.path, code: failure))
        }

        beforeReplace()

        if let expected {
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
                var swapped = Darwin.stat()
                let sameIdentity =
                    lstat(temporary.path, &swapped) == 0 && (swapped.st_mode & S_IFMT) == S_IFREG
                    && swapped.st_dev == expected.device && swapped.st_ino == expected.inode
                let stillShim: Bool
                if sameIdentity, case .shim = CommandLineEntry.inspect(temporary) {
                    stillShim = true
                } else {
                    stillShim = false
                }
                if stillShim {
                    unlink(temporary.path)
                    return .success(destination)
                }
                // Destination changed after inspection: restore what was swapped out. Because
                // POSIX has no descriptor-bound unlink, never unlink `temporary` once a
                // concurrent race has been observed — preserve it and report its recovery path
                // only when `lstat` confirms it is still present there.
                let occupant = CommandLineEntry.occupant(for: swapped.st_mode)
                beforeRollback()
                if renamex_np(temporary.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
                    var check = Darwin.stat()
                    let preservedAt = lstat(temporary.path, &check) == 0 ? temporary.path : nil
                    return .failure(.interrupted(path: destination.path, preservedAt: preservedAt))
                }
                if errno == ENOENT,
                    renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0
                {
                    return .failure(.occupied(occupant, path: destination.path))
                }
                var check = Darwin.stat()
                let preservedAt = lstat(temporary.path, &check) == 0 ? temporary.path : nil
                return .failure(.interrupted(path: destination.path, preservedAt: preservedAt))
            }
            let swapError = errno
            if swapError == ENOENT {
                if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                    return .success(destination)
                }
                let exclError = errno
                unlink(temporary.path)
                return mapMoveFailure(exclError, destination: destination, folder: folder)
            }
            // Fail closed when destination identity cannot be guaranteed (e.g. ENOTSUP).
            unlink(temporary.path)
            return .failure(.unwritable(folder: folder.path, code: swapError))
        }

        // A fresh install never replaces: an entry that appeared since the check stays.
        if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
            return .success(destination)
        }
        let exclError = errno
        unlink(temporary.path)
        return mapMoveFailure(exclError, destination: destination, folder: folder)
    }

    private static func mapMoveFailure(
        _ code: Int32, destination: URL, folder: URL
    ) -> Result<URL, CommandLineInstallProblem> {
        if code == EEXIST {
            let occupant: CommandLineEntry.Occupant =
                if case .unrelated(let found) = CommandLineEntry.inspect(destination) { found } else { .file }
            return .failure(.occupied(occupant, path: destination.path))
        }
        if code == EISDIR { return .failure(.occupied(.directory, path: destination.path)) }
        return .failure(.unwritable(folder: folder.path, code: code))
    }
}

/// The ordered search path a new login shell starts with, and where the command sits on it.
enum CommandLineSearchPath {
    /// Why the installed command may not be what a new shell runs.
    enum Note: Equatable {
        /// The folder is not on the search path.
        case offPath
        /// An earlier folder on the search path holds an executable of the same name.
        case shadowed(by: String)

        /// The sentence Settings shows. It names no shell command.
        func message(command: String) -> String {
            switch self {
            case .offPath:
                "This folder isn’t on the system’s default PATH, so a new Terminal window may not find \(command)."
            case .shadowed(let path):
                "Another \(command) at \(path) comes earlier on PATH, so a new Terminal window runs that one instead."
            }
        }
    }

    /// `/usr/libexec/path_helper`'s order of the files of `/etc/paths.d` (path_helper.c): when
    /// both names begin with a decimal number, the numbers first and, on a tie, the rest of each
    /// name by `strcoll`; otherwise the whole names by `strcoll`.
    static func pathHelperOrder(_ first: String, _ second: String) -> Bool {
        pathHelperCompare(first, second) < 0
    }

    static func pathHelperCompare(_ first: String, _ second: String) -> Int32 {
        first.withCString { a in
            second.withCString { b in
                var endA: UnsafeMutablePointer<CChar>?
                var endB: UnsafeMutablePointer<CChar>?
                let numberA = strtol(a, &endA, 10)
                let numberB = strtol(b, &endB, 10)
                if let endA, let endB, UnsafePointer(endA) != a, UnsafePointer(endB) != b {
                    if numberA != numberB { return numberA < numberB ? -1 : 1 }
                    return strcoll(endA, endB)
                }
                return strcoll(a, b)
            }
        }
    }

    /// The search path from `/etc/paths`, then each regular file of `/etc/paths.d` in
    /// `path_helper`'s order, then the process's PATH: non-empty lines preserved verbatim
    /// (matching `/usr/libexec/path_helper`), each once, in that order.
    static func ordered(etcPaths: String?, pathsD: [(name: String, contents: String)], processPATH: String?) -> [String]
    {
        var found: [String] = []
        var seen: Set<String> = []
        func add(_ entry: Substring) {
            let value = String(entry)
            guard !value.isEmpty, seen.insert(value).inserted else { return }
            found.append(value)
        }
        func addLines(_ contents: String) {
            for line in contents.split(separator: "\n", omittingEmptySubsequences: false) {
                line.split(separator: ":", omittingEmptySubsequences: false).forEach(add)
            }
        }
        if let etcPaths { addLines(etcPaths) }
        for file in pathsD.sorted(by: { pathHelperOrder($0.name, $1.name) }) {
            addLines(file.contents)
        }
        processPATH?.split(separator: ":", omittingEmptySubsequences: false).forEach(add)
        return found
    }

    /// This Mac's search path. Regular files only in `paths.d` (matching `path_helper`, ignoring
    /// symbolic links and directories without calling timestamp APIs).
    static func live(
        etcPathsPath: String = "/etc/paths",
        pathsDDirectory: String = "/etc/paths.d",
        processPATH: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> [String] {
        let manager = FileManager.default
        var files: [(name: String, contents: String)] = []
        for name in (try? manager.contentsOfDirectory(atPath: pathsDDirectory)) ?? [] {
            let url = URL(fileURLWithPath: pathsDDirectory, isDirectory: true).appending(
                path: name, directoryHint: .notDirectory)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                values.isRegularFile == true, values.isSymbolicLink != true,
                let contents = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            files.append((name, contents))
        }
        return ordered(
            etcPaths: try? String(contentsOfFile: etcPathsPath, encoding: .utf8), pathsD: files,
            processPATH: processPATH)
    }

    /// Whether a shell would run the file at `path`: an executable that is not a folder.
    static func isExecutable(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && !isFolder.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// Where `command` in `folder` stands on `searchPath`: nil when a new shell finds it first.
    static func classify(
        folder: URL, command: String, searchPath: [String], isExecutable: (String) -> Bool = isExecutable
    ) -> Note? {
        let target = normalized(folder.path)
        guard let index = searchPath.firstIndex(where: { normalized($0) == target }) else { return .offPath }
        for earlier in searchPath[..<index] {
            let candidate = URL(fileURLWithPath: earlier, isDirectory: true).appending(path: command).path
            if isExecutable(candidate) { return .shadowed(by: candidate) }
        }
        return nil
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// The folder the picker opens at.
enum CommandLineSuggestedFolder {
    /// `/opt/homebrew/bin` when it is a folder the person owns, then `/usr/local/bin` on the
    /// same terms, then `<home>/.local/bin` when it is a folder, else `<home>` (or nil if the
    /// user database gave no real home, never suggesting the sandbox container).
    static func suggested(
        home: String?, isOwnedFolder: (String) -> Bool = isOwnedFolder, isFolder: (String) -> Bool = isFolder
    ) -> URL? {
        for candidate in ["/opt/homebrew/bin", "/usr/local/bin"] where isOwnedFolder(candidate) {
            return URL(fileURLWithPath: candidate, isDirectory: true)
        }
        guard let home, !home.isEmpty else { return nil }
        let local = URL(fileURLWithPath: home, isDirectory: true).appending(
            path: ".local/bin", directoryHint: .isDirectory)
        return isFolder(local.path) ? local : URL(fileURLWithPath: home, isDirectory: true)
    }

    /// The person's real home folder from the user database, never the sandbox container's.
    static func realHome() -> String? {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            let path = String(cString: directory)
            return path.isEmpty ? nil : path
        }
        return nil
    }

    /// True when `path` is a real directory (not a symlink) owned by the current user, checked
    /// without any file-timestamp API so pre-picker probes never rely on timestamp reasons.
    static func isOwnedFolder(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSecurityKey]),
            values.isDirectory == true, values.isSymbolicLink != true,
            let security = values.fileSecurity
        else { return false }
        var owner = uid_t.max
        return CFFileSecurityGetOwner(security, &owner) && owner == getuid()
    }

    static func isFolder(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
    }
}

/// An accepted folder picker selection with an explicit owner for its incoming sandbox scope.
@MainActor
struct CommandLinePickedFolder {
    let url: URL
    let release: @MainActor () -> Void

    init(url: URL, release: @escaping @MainActor () -> Void = {}) {
        self.url = url
        self.release = release
    }
}

/// How the folder picker is set up.
struct CommandLinePickerOptions: Equatable {
    var directoryURL: URL?
    var message: String
    let prompt = "Install"
    let canChooseDirectories = true
    let canChooseFiles = false
    let allowsMultipleSelection = false
    let canCreateDirectories = true
    let showsHiddenFiles = true

    init(command: String, directoryURL: URL?) {
        self.directoryURL = directoryURL
        message = "Choose a folder on your PATH that you can write to. Knot puts the \(command) command there."
    }

    @MainActor
    func apply(to panel: NSOpenPanel) {
        panel.canChooseDirectories = canChooseDirectories
        panel.canChooseFiles = canChooseFiles
        panel.allowsMultipleSelection = allowsMultipleSelection
        panel.canCreateDirectories = canCreateDirectories
        panel.showsHiddenFiles = showsHiddenFiles
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = directoryURL
    }

    /// Asks with the system's folder picker. Nil when the person cancels. The returned value owns
    /// the incoming sandbox grant and releases it when `release()` is called.
    @MainActor
    static func runPanel(_ options: CommandLinePickerOptions) -> CommandLinePickedFolder? {
        let panel = NSOpenPanel()
        options.apply(to: panel)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return CommandLinePickedFolder(url: url) {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

/// Where the bookmark of the command's folder is kept.
@MainActor
protocol CommandLineBookmarkStore: AnyObject {
    var bookmark: Data? { get set }
}

/// The live store: one key of the build's named settings suite, never the standard domain.
@MainActor
final class DefaultsCommandLineBookmarkStore: CommandLineBookmarkStore {
    static let key = "command_line_install_folder"
    private let defaults: UserDefaults

    init?(suiteName: String) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        self.defaults = defaults
    }

    var bookmark: Data? {
        get { defaults.data(forKey: Self.key) }
        set { defaults.set(newValue, forKey: Self.key) }
    }
}

/// The store of `.preview`, test launches and unit tests.
@MainActor
final class MemoryCommandLineBookmarkStore: CommandLineBookmarkStore {
    var bookmark: Data?

    init(bookmark: Data? = nil) {
        self.bookmark = bookmark
    }
}

/// Makes and resolves the folder's bookmark, and opens its security scope.
@MainActor
protocol CommandLineFolderAccess {
    func bookmark(for folder: URL) throws -> Data
    func resolve(_ bookmark: Data) throws -> (folder: URL, isStale: Bool)
    func startAccessing(_ folder: URL) -> Bool
    func stopAccessing(_ folder: URL)
}

/// The live access: security-scoped bookmarks, as the sandbox requires.
struct SecurityScopedFolderAccess: CommandLineFolderAccess {
    func bookmark(for folder: URL) throws -> Data {
        try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func resolve(_ bookmark: Data) throws -> (folder: URL, isStale: Bool) {
        var isStale = false
        let folder = try URL(
            resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil,
            bookmarkDataIsStale: &isStale)
        return (folder, isStale)
    }

    func startAccessing(_ folder: URL) -> Bool { folder.startAccessingSecurityScopedResource() }
    func stopAccessing(_ folder: URL) { folder.stopAccessingSecurityScopedResource() }
}

/// The Settings row's model: what is installed, and installing it.
@MainActor
@Observable
final class CommandLineInstallModel {
    enum Status: Equatable {
        /// This build has no tool to run.
        case unavailable
        /// No verified shim of this build is installed.
        case notInstalled
        /// The bookmarked folder holds a Knot shim that runs another tool, or cannot be run.
        case needsUpdate(path: String)
        /// The bookmarked folder holds an executable Knot shim that runs this app's tool.
        case installed(path: String, note: CommandLineSearchPath.Note?)
    }

    let tool: CommandLineTool
    /// This running app's tool, the exact path the shim must run.
    let toolPath: String?
    /// Whether turning command-line access on asks to install. Off in test launches.
    let promptsOnTurnOn: Bool
    private(set) var status: Status = .notInstalled
    /// Why the last attempt wrote nothing. Nil after a success or a cancel.
    private(set) var problem: String?
    /// The folder of the saved bookmark, while it resolves.
    private(set) var folder: URL?

    @ObservationIgnored private let store: any CommandLineBookmarkStore
    @ObservationIgnored private let access: any CommandLineFolderAccess
    @ObservationIgnored private let searchPath: () -> [String]
    @ObservationIgnored private let suggestedFolder: () -> URL?
    @ObservationIgnored private var isChoosing = false
    @ObservationIgnored private var applyingAccess = false
    @ObservationIgnored private var desiredAccess: Bool?

    init(
        tool: CommandLineTool, toolPath: String?, store: any CommandLineBookmarkStore,
        access: any CommandLineFolderAccess = SecurityScopedFolderAccess(), promptsOnTurnOn: Bool,
        searchPath: @escaping () -> [String] = { CommandLineSearchPath.live() },
        suggestedFolder: @escaping () -> URL? = {
            CommandLineSuggestedFolder.suggested(home: CommandLineSuggestedFolder.realHome())
        }
    ) {
        self.tool = tool
        self.toolPath = toolPath
        self.store = store
        self.access = access
        self.promptsOnTurnOn = promptsOnTurnOn
        self.searchPath = searchPath
        self.suggestedFolder = suggestedFolder
    }

    var isInstalled: Bool {
        if case .installed = status { true } else { false }
    }

    /// Reads the bookmarked folder again. A stale bookmark is replaced only after the renewed
    /// bookmark resolves and grants access on its own.
    func refresh() {
        guard let toolPath else {
            status = .unavailable
            folder = nil
            return
        }
        guard let bookmark = store.bookmark, let resolved = try? access.resolve(bookmark),
            access.startAccessing(resolved.folder)
        else {
            status = .notInstalled
            folder = nil
            return
        }
        let currentFolder = resolved.folder
        let currentStatus = Self.status(in: currentFolder, tool: tool, toolPath: toolPath, searchPath: searchPath)
        let candidateRenewal: Data? = resolved.isStale ? (try? access.bookmark(for: currentFolder)) : nil
        access.stopAccessing(currentFolder)

        let requiresInstalled: Bool =
            if case .installed = currentStatus { true } else { false }
        if let candidateRenewal,
            case .verified = verifyBookmark(
                candidateRenewal, requiresInstalled: requiresInstalled, toolPath: toolPath)
        {
            store.bookmark = candidateRenewal
        }
        folder = currentFolder
        status = currentStatus
    }

    /// The status of the command in `folder`, read without following a link.
    static func status(
        in folder: URL, tool: CommandLineTool, toolPath: String, searchPath: () -> [String]
    ) -> Status {
        let command = folder.appending(path: tool.command, directoryHint: .notDirectory)
        switch CommandLineEntry.inspect(command) {
        case .shim(let parsed, let executable) where parsed.target == toolPath && executable:
            let note = CommandLineSearchPath.classify(folder: folder, command: tool.command, searchPath: searchPath())
            return .installed(path: command.path, note: note)
        case .shim:
            return .needsUpdate(path: command.path)
        case .absent, .unrelated, .unreadable:
            return .notInstalled
        }
    }

    /// Installs into `folder`. When `incomingGrant` is supplied (from `NSOpenPanel`), it is
    /// released before resolving and verifying the candidate bookmark so verification proves the
    /// bookmark itself grants access. The saved bookmark changes only after verification succeeds.
    @discardableResult
    func install(into chosen: URL, incomingGrant: (@MainActor () -> Void)? = nil) -> Bool {
        var releasedIncoming = false
        func releaseIncoming() {
            guard !releasedIncoming else { return }
            releasedIncoming = true
            incomingGrant?()
        }
        defer { releaseIncoming() }

        guard let toolPath else {
            problem = CommandLineInstallProblem.noTool.message(command: tool.command)
            refresh()
            return false
        }
        let started = incomingGrant == nil ? access.startAccessing(chosen) : false
        let installed: Result<URL, CommandLineInstallProblem>
        let candidateBookmark: Data?
        do {
            defer {
                if started { access.stopAccessing(chosen) }
                releaseIncoming()
            }
            installed = CommandLineInstaller.install(command: tool.command, toolPath: toolPath, in: chosen)
            if case .success = installed {
                candidateBookmark = try? access.bookmark(for: chosen)
            } else {
                candidateBookmark = nil
            }
        }
        switch installed {
        case .failure(let failure):
            problem = failure.message(command: tool.command)
        case .success:
            if let candidateBookmark {
                switch verifyBookmark(candidateBookmark, requiresInstalled: true, toolPath: toolPath) {
                case .verified:
                    store.bookmark = candidateBookmark
                    problem = nil
                case .commandNotExecutable(let path):
                    problem = CommandLineInstallProblem.notExecutable(path: path).message(command: tool.command)
                case .commandChanged(let path):
                    problem = CommandLineInstallProblem.interrupted(path: path, preservedAt: nil).message(
                        command: tool.command)
                case .bookmarkUnusable:
                    problem = CommandLineInstallProblem.bookmarkFailed(folder: chosen.path).message(
                        command: tool.command)
                }
            } else {
                problem = CommandLineInstallProblem.bookmarkFailed(folder: chosen.path).message(command: tool.command)
            }
        }
        refresh()
        return problem == nil
    }

    private enum BookmarkVerification {
        case verified
        case bookmarkUnusable
        case commandNotExecutable(path: String)
        case commandChanged(path: String)
    }

    private func verifyBookmark(
        _ bookmark: Data, requiresInstalled: Bool = true, toolPath: String
    ) -> BookmarkVerification {
        guard let resolved = try? access.resolve(bookmark),
            access.startAccessing(resolved.folder)
        else { return .bookmarkUnusable }
        defer { access.stopAccessing(resolved.folder) }
        guard requiresInstalled else { return .verified }
        let command = resolved.folder.appending(path: tool.command, directoryHint: .notDirectory)
        switch CommandLineEntry.inspect(command) {
        case .shim(let parsed, let executable) where parsed.target == toolPath && executable:
            return .verified
        case .shim(let parsed, _) where parsed.target == toolPath:
            return .commandNotExecutable(path: command.path)
        case .shim:
            return .commandChanged(path: command.path)
        case .absent, .unrelated, .unreadable:
            return .bookmarkUnusable
        }
    }

    /// The picker's setup: at the current folder, or at the suggested one.
    func pickerOptions() -> CommandLinePickerOptions {
        CommandLinePickerOptions(command: tool.command, directoryURL: folder ?? suggestedFolder())
    }

    /// Asks for a folder and installs there. Re-entrant calls while a picker is active are ignored.
    /// The returned folder's incoming sandbox grant is always released, on success or failure.
    func choose(pick: @MainActor (CommandLinePickerOptions) -> CommandLinePickedFolder?) {
        guard !isChoosing else { return }
        guard toolPath != nil else {
            refresh()
            return
        }
        isChoosing = true
        defer { isChoosing = false }
        guard let picked = pick(pickerOptions()) else {
            problem = nil
            return
        }
        install(into: picked.url, incomingGrant: picked.release)
    }

    /// Command-line access was just turned on: ask to install unless this build's command works.
    func accessTurnedOn(pick: @MainActor (CommandLinePickerOptions) -> CommandLinePickedFolder?) {
        refresh()
        guard promptsOnTurnOn, toolPath != nil, !isInstalled else { return }
        choose(pick: pick)
    }

    /// Serializes command-line access toggles so overlapping enables cannot prompt twice and a
    /// prompt runs only when that save turned access from off to on without error.
    func applyAccessChange(
        _ enabled: Bool,
        isEnabled: @MainActor () -> Bool,
        save: @MainActor (Bool) async -> Bool,
        pick: @MainActor (CommandLinePickerOptions) -> CommandLinePickedFolder?
    ) async {
        desiredAccess = enabled
        guard !applyingAccess else { return }
        applyingAccess = true
        defer { applyingAccess = false }
        while let target = desiredAccess {
            desiredAccess = nil
            let wasOn = isEnabled()
            let saved = await save(target)
            if desiredAccess == target { desiredAccess = nil }
            guard target, !wasOn, saved, desiredAccess == nil else { continue }
            accessTurnedOn(pick: pick)
        }
    }

    /// The row's status line.
    var statusText: String {
        switch status {
        case .unavailable:
            "This build has no command-line tool to install."
        case .notInstalled:
            "The \(tool.command) command isn’t installed."
        case .needsUpdate(let path):
            "The \(tool.command) command at \(path) doesn’t run this copy of Knot."
        case .installed(let path, _):
            "Installed at \(path)"
        }
    }

    /// The warning beside an installed command, when a new shell may not run it.
    var noteText: String? {
        if case .installed(_, let note?) = status { note.message(command: tool.command) } else { nil }
    }

    /// The row's button, or nil when there is nothing to install.
    var actionTitle: String? {
        switch status {
        case .unavailable: nil
        case .notInstalled: "Install…"
        case .needsUpdate: "Update…"
        case .installed: "Change folder…"
        }
    }
}
