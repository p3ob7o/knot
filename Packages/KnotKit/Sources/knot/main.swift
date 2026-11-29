import Foundation
import KnotAgent
import KnotCore

#if os(macOS)
    import KnotStore
#endif

let info = Bundle.main.infoDictionary ?? [:]
let environment = ProcessInfo.processInfo.environment
let arguments = commandArguments(info: info, environment: environment)
let tool = ToolInfo(
    name: CommandLine.arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "knot",
    version: info["CFBundleShortVersionString"] as? String ?? "unversioned",
    flavour: info["KnotFlavour"] as? String ?? "dev")
let output = StandardOutput()

if let refusal = Agent.refusal(flavour: tool.flavour, environment: environment) {
    exit(Agent.refuse(refusal, arguments: arguments, tool: tool, output: output).rawValue)
}

#if os(macOS)
    let configuration = LiveTool(info: info, tool: tool, environment: environment)
    if arguments == [CommandTable.mcp.name] {
        await MCPServer.run(tool: tool, schemaVersion: StoreSchema.currentVersion) { () throws(KnotError) in
            try configuration.open(output: output, refreshAccess: true)
        }
        exit(0)
    }
    exit(
        await Agent.run(arguments, tool: tool, output: output) { () throws(KnotError) in
            try configuration.open(output: output)
        }.rawValue)
#else
    exit(
        await Agent.run(arguments, tool: tool, output: output) { () throws(KnotError) in
            throw KnotError.portUnavailable
        }.rawValue)
#endif

private func commandArguments(info: [String: Any], environment: [String: String]) -> [String] {
    let arguments = Array(CommandLine.arguments.dropFirst())
    #if DEBUG
        // Foundation reads this pair in the argument domain of the shared defaults suite.
        // Only the dedicated gate build accepts it as a prefix to a CLI command.
        let prefix = "two-process-"
        if info["KnotFlavour"] as? String == "dev",
            let folder = info["KnotDevStoreFolder"] as? String, folder.hasPrefix(prefix),
            UUID(uuidString: String(folder.dropFirst(prefix.count))) != nil,
            environment["KNOT_TWO_PROCESS_GATE"] == folder, ProcessSigns.isAgent(environment),
            arguments.starts(with: ["-\(SettingKey.commandLineAccess.rawValue)", "YES"])
        {
            return Array(arguments.dropFirst(2))
        }
    #endif
    return arguments
}
