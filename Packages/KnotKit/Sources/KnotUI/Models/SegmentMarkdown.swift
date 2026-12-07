import Foundation

/// The display-only Markdown supported by a segment. The editor keeps the source string.
struct SegmentMarkdown {
    struct Line: Equatable {
        let role: TypeRole
        let runs: [Run]
    }

    struct Run: Equatable {
        let text: String
        var emphasized = false
    }

    let lines: [Line]

    init(_ source: String) {
        lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            if line.hasPrefix("## "), line.count > 3 {
                Line(role: .markdownHeading2, runs: Self.parseRuns(line.dropFirst(3)))
            } else if line.hasPrefix("# "), line.count > 2 {
                Line(role: .markdownHeading1, runs: Self.parseRuns(line.dropFirst(2)))
            } else {
                Line(role: .body, runs: Self.parseRuns(line))
            }
        }
    }

    var isStyled: Bool {
        lines.contains { $0.role != .body || $0.runs.contains(where: \.emphasized) }
    }

    private static func parseRuns(_ line: Substring) -> [Run] {
        let bold = /\*\*([^*]+)\*\*/
        var runs: [Run] = []
        var cursor = line.startIndex
        for match in line.matches(of: bold) {
            if match.range.lowerBound > line.startIndex {
                let previous = line[line.index(before: match.range.lowerBound)]
                if previous == "*" || previous == "\\" { continue }
            }
            if match.range.upperBound < line.endIndex, line[match.range.upperBound] == "*" { continue }
            if cursor < match.range.lowerBound {
                runs.append(Run(text: String(line[cursor..<match.range.lowerBound])))
            }
            runs.append(Run(text: String(match.1), emphasized: true))
            cursor = match.range.upperBound
        }
        if cursor < line.endIndex {
            runs.append(Run(text: String(line[cursor...])))
        }
        return runs
    }
}
