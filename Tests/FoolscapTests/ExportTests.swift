import Testing
@testable import FoolscapCore

@Suite struct ExportTests {
    @Test func htmlCoversTasksTagsAndCode() {
        let md = "# Day\n\n- [ ] Todo #work\n- [/] Doing\n- [>] Later\n- [x] Done\n\n```swift\nlet x = 1\n```\n\nhttps://example.com\n"
        let html = MarkdownExporter.html(fromMarkdown: md, title: "Day")
        #expect(html.contains("<h1>Day</h1>"))
        #expect(html.contains("<li class=\"task todo\">☐ <p>Todo <span class=\"tag\">#work</span></p>"))
        #expect(html.contains("<li class=\"task doing\">◐ <p>Doing</p>"))
        #expect(html.contains("<li class=\"task someday\">◌ <p>Later</p>"))
        #expect(html.contains("<li class=\"task done\">☑ <p>Done</p>"))
        #expect(html.contains("<pre><code class=\"language-swift\">let x = 1"))
        #expect(html.contains("<a href=\"https://example.com\">https://example.com</a>"))
    }

    @Test func htmlCoversTablesAndTheirAlignment() {
        let html = MarkdownExporter.html(fromMarkdown: "| Item | Cost |\n| :-- | --: |\n| Tea | **4** |\n", title: "Day")
        #expect(html.contains("<table>"))
        #expect(html.contains("<th style=\"text-align: left\">Item</th><th style=\"text-align: right\">Cost</th>"))
        #expect(html.contains("<td style=\"text-align: left\">Tea</td><td style=\"text-align: right\"><strong>4</strong></td>"))
    }
}
