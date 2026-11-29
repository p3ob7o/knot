import Darwin
import Foundation
import KnotCore

extension MCPServer {
    /// Serves one newline-delimited JSON-RPC message at a time, until standard input closes.
    public static func run(
        tool: ToolInfo, schemaVersion: Int,
        input: FileHandle = .standardInput, output: FileHandle = .standardOutput,
        open: () throws(KnotError) -> AgentContext
    ) async {
        var server = MCPServer(tool: tool, schemaVersion: schemaVersion)
        var frames = MCPFrames(descriptor: input.fileDescriptor)
        while let frame = frames.next() {
            let reply: [String: Any]?
            switch frame {
            case .message(let data): reply = await server.reply(to: data, open: open)
            case .oversized: reply = error(-32700, "MCP frame exceeds the size limit")
            }
            if let reply {
                do {
                    var bytes = try JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
                    if bytes.count >= MCPResultBudget.frameBytes {
                        let bounded = error(-32603, "Response exceeds the size limit", id: reply["id"] ?? NSNull())
                        bytes = try JSONSerialization.data(withJSONObject: bounded, options: [.withoutEscapingSlashes])
                        if bytes.count >= MCPResultBudget.frameBytes {
                            bytes = try JSONSerialization.data(
                                withJSONObject: error(-32603, "Response exceeds the size limit"))
                        }
                    }
                    bytes.append(0x0A)
                    try output.write(contentsOf: bytes)
                } catch {
                    return
                }
            }
        }
    }
}

/// Bounds the bytes retained for one line, then drains an oversized line up to the next newline.
struct MCPFrames {
    enum Frame {
        case message(Data)
        case oversized
    }

    /// Room for the full capture text limit even if each byte takes a six-byte JSON escape.
    static let limit = 32 * 1024 * 1024
    let descriptor: Int32
    private var chunk = [UInt8](repeating: 0, count: 16 * 1024)
    private var unread = 0..<0

    init(descriptor: Int32) { self.descriptor = descriptor }

    mutating func next() -> Frame? {
        var frame = Data()
        var oversized = false
        while true {
            if unread.isEmpty {
                let file = descriptor
                let count = chunk.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    if oversized { return .oversized }
                    return frame.isEmpty ? nil : .message(frame)
                }
                unread = 0..<count
            }
            let newline = chunk[unread].firstIndex(of: 0x0A)
            let end = newline ?? unread.upperBound
            let bytes = chunk[unread.lowerBound..<end]
            if !oversized {
                if frame.count + bytes.count > Self.limit {
                    oversized = true
                    frame.removeAll()
                } else {
                    frame.append(contentsOf: bytes)
                }
            }
            unread = (newline.map { $0 + 1 } ?? end)..<unread.upperBound
            if newline != nil { return oversized ? .oversized : .message(frame) }
        }
    }
}
