import Foundation
import KnotAgent
import KnotCore

#if os(macOS)
    import KnotStore
#endif

let info = Bundle.main.infoDictionary ?? [:]
let arguments = Array(CommandLine.arguments.dropFirst())
let tool = ToolInfo(
    name: CommandLine.arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "knot",
    version: info["CFBundleShortVersionString"] as? String ?? "unversioned",
    flavour: info["KnotFlavour"] as? String ?? "dev")
let output = StandardOutput()
let environment = ProcessInfo.processInfo.environment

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
