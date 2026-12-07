import Testing

@testable import KnotUI

@Suite struct SegmentMarkdownTests {
    @Test func rendersHeadingsAndInlineBoldWithoutMarkup() {
        let markdown = SegmentMarkdown("# First\n## Second\nA **bold** word and **another**.")
        #expect(markdown.isStyled)
        #expect(markdown.lines.map(\.role) == [.markdownHeading1, .markdownHeading2, .body])
        #expect(markdown.lines[0].runs == [.init(text: "First")])
        #expect(markdown.lines[1].runs == [.init(text: "Second")])
        #expect(
            markdown.lines[2].runs == [
                .init(text: "A "), .init(text: "bold", emphasized: true), .init(text: " word and "),
                .init(text: "another", emphasized: true), .init(text: "."),
            ])
    }

    @Test func keepsUnsupportedAndUnmatchedMarkupLiteral() {
        let source = "### Third\n\n- list\n**unclosed\n***triple***\n\\**escaped**"
        let markdown = SegmentMarkdown(source)
        #expect(!markdown.isStyled)
        #expect(markdown.lines.map { $0.runs.map(\.text).joined() }.joined(separator: "\n") == source)
    }
}
