import Foundation
import KnotCore
import KnotExport

/// An export report's outcome when it cannot account for every asset.
enum IncompleteExport: String, CaseIterable {
    case refused = "export_missing_assets"
    case changed = "export_became_incomplete"

    var issue: CommandIssue {
        CommandIssue(
            code: ErrorCode(rawValue: rawValue), message: message, errorClass: .failure,
            next: self == .refused ? .seeUsage : .retry, retry: .safe,
            written: self == .refused ? .nothing : .keptUpToFailure, exitStatus: .incomplete, context: .empty)
    }

    private var message: String {
        switch self {
        case .refused: "Some assets could not be read. Pass --skip-missing to export the available files."
        case .changed: "An asset became unavailable during export. Run the export again."
        }
    }
}

extension Session {
    func export(_ arguments: Arguments) async throws(Failure) {
        let exporter = Exporter(notes: notes, assets: context.assets, timeZone: context.timeZone)
        let preview = try await store { () async throws(KnotError) in try await exporter.preview() }
        let alreadyMissing = preview.missing.filter(\.isMissing)
        if !alreadyMissing.isEmpty, !arguments.flags.contains("--skip-missing") {
            throw Failure(IncompleteExport.refused.issue, command: CommandTable.export, leftOut: alreadyMissing)
        }

        let sink = StdoutExportSink(output: context.output)
        let report = try await store { () async throws(KnotError) in try await exporter.export(to: sink) }
        let known = Set(alreadyMissing)
        if report.leftOut.contains(where: { $0.isMissing && !known.contains($0) }) {
            throw Failure(IncompleteExport.changed.issue, leftOut: report.leftOut)
        }

        let summary = JSON.object(
            [
                ("schema", .int(CommandTable.schema)), ("type", .string("complete")),
                ("notes", .int(report.notes)), ("files", .int(report.written.count)),
            ] + Render.freshness(freshness))
        do {
            try context.output.payload(summary.compact + "\n")
        } catch {
            let written: WriteOutcome = report.written.isEmpty ? .nothing : .keptUpToFailure
            throw Failure(
                KnotError(
                    code: error.code, errorClass: error.errorClass, next: error.next, retry: .safe,
                    written: written, exitStatus: error.exitStatus, context: error.context))
        }
        if !report.leftOut.isEmpty { context.output.message(render.exportDiagnostics(report.leftOut)) }
    }
}

/// One JSON record per file, with an explicit completion record after the export.
struct StdoutExportSink: ExportSink {
    let output: any TextOutput

    func write(_ data: Data, at path: ExportPath) throws(KnotError) {
        let file = JSON.object([
            ("schema", .int(CommandTable.schema)), ("type", .string("file")),
            ("note_text", .string("data")), ("path", .string(path.relativePath)),
            ("base64", .string(data.base64EncodedString())),
        ])
        try output.payload(file.compact + "\n")
    }
}

extension Render {
    func exportDiagnostics(_ entries: [LeftOut]) -> String {
        if json {
            return JSON.object([
                ("schema", .int(CommandTable.schema)), ("left_out", .array(entries.map(Self.leftOut))),
            ]).compact + "\n"
        }
        return Self.exportLines(entries).joined(separator: "\n") + "\n"
    }

    static func leftOut(_ entry: LeftOut) -> JSON {
        .object([
            ("note_id", .string(entry.note.description)), ("segment_id", .string(entry.segment.description)),
            ("asset_id", .string(entry.asset.description)), ("reason", .string(reason(entry.reason))),
        ])
    }

    static func exportLines(_ entries: [LeftOut]) -> [String] {
        entries.map { "  asset \($0.asset), segment \($0.segment) in note \($0.note): \(reason($0.reason))" }
    }

    private static func reason(_ reason: LeftOut.Reason) -> String {
        switch reason {
        case .notOnThisDevice: "not_on_this_device"
        case .unreadable: "unreadable"
        case .unknownKind: "unknown_kind"
        case .drawingWithoutImage: "drawing_data_written"
        }
    }
}
