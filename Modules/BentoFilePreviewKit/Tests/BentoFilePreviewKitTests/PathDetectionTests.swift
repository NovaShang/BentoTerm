import Foundation
import Testing
import BentoFoundationKit
// @testable: the kit exposes PathDetector / PathHitTester as public, but the
// Span memberwise init and PathDetector.spaceJoins are internal.
@testable import BentoFilePreviewKit

// MARK: - Visual-row hit testing

@Suite struct PathHitTesterTests {
    @Test func simpleUnwrapped() throws {
        let text = "first line\nls /var/tmp/thing\nlast"
        let t = PathHitTester(screenText: text, cols: 80)
        #expect(t.totalVisualRows == 3)
        // Row 1, col 3 = inside "/var/tmp/thing".
        let h = try #require(t.hit(absRow: 1, col: 4))
        #expect(h.candidate.path == "/var/tmp/thing")
        #expect(h.spans == [.init(row: 1, startCol: 3, endCol: 17)])
    }

    @Test func wrappedPathSpansRows() throws {
        // cols=10: the 24-cell line wraps to 3 visual rows; the path
        // "/aaaa/bbbb/cc" occupies cells 4..17 → crosses rows 1 and 2.
        let text = "head\nxxx /aaaa/bbbb/cc tail"
        let t = PathHitTester(screenText: text, cols: 10)
        #expect(t.totalVisualRows == 1 + 3)
        // Tap on the SECOND visual row of the wrapped line (absRow 2, col 3 =
        // cell 13 = inside the path).
        let h = try #require(t.hit(absRow: 2, col: 3))
        #expect(h.candidate.path == "/aaaa/bbbb/cc")
        #expect(h.spans == [
            .init(row: 1, startCol: 4, endCol: 10),
            .init(row: 2, startCol: 0, endCol: 7),
        ])
    }

    @Test func missOnBlankRow() {
        let t = PathHitTester(screenText: "a\n\n/x/y\n", cols: 40)
        #expect(t.hit(absRow: 1, col: 0) == nil)
        #expect(t.hit(absRow: 5, col: 0) == nil)   // past the end
        #expect(t.hit(absRow: 2, col: 1) != nil)
    }

    @Test func cjkWrapAccounting() throws {
        // 6 CJK chars = 12 cells → wraps at cols 10 into 2 rows; the following
        // line's rows shift down accordingly.
        let text = "多字符宽度测试\n/etc/fstab"
        let t = PathHitTester(screenText: text, cols: 10)
        #expect(t.totalVisualRows == 3)
        let h = try #require(t.hit(absRow: 2, col: 2))
        #expect(h.candidate.path == "/etc/fstab")
    }
}

// MARK: - Wrap-chain tap candidates (TUI hard-wrapped paths)

@Suite struct TapCandidateChainTests {
    /// tapCandidates at the display cell of `sub`'s first occurrence in the
    /// given LOGICAL line index.
    private func candidates(_ text: String, cols: Int, lineIdx: Int, at sub: String)
        -> [PathHitTester.TapCandidate] {
        let t = PathHitTester(screenText: text, cols: cols)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line = lines[lineIdx]
        guard let r = line.range(of: sub) else { return [] }
        let cell = PathDetector.cellSpan(inLine: line, of: r).start
        // Convert (lineIdx, cell) → (absRow, col) with the same wrap math.
        var absRow = 0
        for l in lines[0..<lineIdx] { absRow += TerminalGeometry.visualRows(l, cols: cols) }
        return t.tapCandidates(absRow: absRow + cell / cols, col: cell % cols)
    }

    @Test func twoLineWrapJoins() throws {
        // 44 cols: the tool-call line runs to the width and continues.
        let text = "⏺ Read(bento-core/Sources/Core/GhosttyTermi\n"
                 + "  nalSurface.swift)\ndone"
        for (lineIdx, sub) in [(0, "Sources"), (1, "nalSurface")] {
            let c = candidates(text, cols: 44, lineIdx: lineIdx, at: sub)
            #expect(c.first?.path == "bento-core/Sources/Core/GhosttyTerminalSurface.swift",
                    "tap on line \(lineIdx)")
            #expect(c.first?.fastPath == false)
        }
    }

    @Test func threeLineWrapWithMidExtensionBreak() throws {
        // Break lands INSIDE ".swift" — the tail fragment alone matches no
        // regex, only the chain finds it.
        let text = "⏺ Update(bento-core/Sources/Core/PathDetect\n"
                 + "  ion_and_more_padding_to_reach_the_width.sw\n"
                 + "  ift)"
        let c = candidates(text, cols: 44, lineIdx: 2, at: "ift")
        #expect(c.first?.path
                == "bento-core/Sources/Core/PathDetection_and_more_padding_to_reach_the_width.swift")
    }

    @Test func shortLineDoesNotJoin() throws {
        // First line ends well short of the wrap width — no wrap continuation
        // onto the next line. (Same-line space-joins may still guess prose-
        // glued variants; the stat oracle discards those.)
        let text = "saved to src/out.log\nnext.txt is unrelated"
        let c = candidates(text, cols: 60, lineIdx: 0, at: "out.log")
        #expect(c.contains { $0.path == "src/out.log" })
        #expect(!c.contains { $0.path.contains("next.txt") })   // no cross-line glue
    }

    @Test func selfContainedExplicitIsFastPath() throws {
        let text = "cat /etc/hosts\nmore"
        let c = candidates(text, cols: 60, lineIdx: 0, at: "/etc")
        #expect(c.count == 1)
        #expect(c.first?.fastPath == true)
        #expect(c.first?.path == "/etc/hosts")
    }

    @Test func explicitFragmentAtLineStartLosesFastPath() throws {
        // A wrapped path that breaks right before a "/" looks absolute on its
        // own line — the join must come first and nothing is fastPath.
        let line0 = "note bento-core/Sources/BentoTerminalCore"   // 41 chars ≥ 44-8
        let text = line0 + "\n/GhosttySurface.swift here"
        let c = candidates(text, cols: 44, lineIdx: 1, at: "/Ghostty")
        #expect(c.first?.path == "bento-core/Sources/BentoTerminalCore/GhosttySurface.swift")
        #expect(c.allSatisfy { !$0.fastPath })
        // The fragment itself stays available as a fallback candidate.
        #expect(c.contains { $0.path == "/GhosttySurface.swift" })
    }

    @Test func proseTailDoesNotGlueOntoRootedPath() throws {
        // Previous line ends in a plain word (no slash/dot) — an absolute
        // path at the next line's start must NOT join backward onto it.
        let line0 = "The following file was just now written"     // 40 chars, ≥ 36
        let text = line0 + "\n/tmp/out.log written ok"
        let c = candidates(text, cols: 44, lineIdx: 1, at: "/tmp")
        #expect(c.first?.path == "/tmp/out.log")
        #expect(c.count == 1)
    }

    @Test func joinedSpansCoverBothLines() throws {
        // ASCII-only so cell widths are deterministic for the span asserts.
        let text = "x Read(bento-core/Sources/Core/GhosttyTermi\n"
                 + "  nalSurface.swift)"
        let c = candidates(text, cols: 44, lineIdx: 0, at: "Sources")
        let spans = try #require(c.first?.spans)
        let rows = Set(spans.map(\.row))
        #expect(rows == [0, 1])
        // Trailing ")" is stripped from the highlight on the last line.
        let last = try #require(spans.last)
        #expect(last.startCol == 2)
        #expect(last.endCol == 2 + "nalSurface.swift".count)
    }

    @Test func truncatedAndWrappedCombine() throws {
        // "…/long/tail" wrapped across two lines → relative suffix query.
        let line0 = "⎿ wrote …/Sources/Views/Terminal/PathPrevi"  // 43 cells
        let text = line0 + "\n  ewUI.swift"
        let c = candidates(text, cols: 44, lineIdx: 0, at: "Views")
        #expect(c.first?.path == "Sources/Views/Terminal/PathPreviewUI.swift")
    }

    @Test func tapOnProseYieldsOnlyTheRawFragment() {
        // Prose taps now hand the resolver the bare word (last-resort fragment
        // matching against the index) — never a fast path, and the resolver
        // finding no such file means nothing opens.
        let text = "plain words only here\nand here too"
        let c = candidates(text, cols: 44, lineIdx: 0, at: "words")
        #expect(c.map(\.path) == ["words"])
        #expect(!c.contains { $0.fastPath })
    }
}

// MARK: - Spaced filenames (space-join candidates)

@Suite struct SpaceJoinTests {
    private func joins(_ line: String, at sub: String) -> [String] {
        let r = line.range(of: sub)!
        return PathDetector.spaceJoins(in: line, anchor: r).map(\.path)
    }

    @Test func spacedNameFromNonExtensionWord() {
        let paths = joins("已更新 装饰材料数据标准和要求 V2.0.docx。", at: "装饰")
        #expect(paths.contains("装饰材料数据标准和要求 V2.0.docx"))
        // Longest (prose-glued) guess first; the stat oracle discards it.
        #expect(paths.first == "已更新 装饰材料数据标准和要求 V2.0.docx")
    }

    @Test func spacedNameFromExtensionWordExtendsLeft() {
        let paths = joins("已更新 装饰材料数据标准和要求 V2.0.docx", at: "V2.0.docx")
        #expect(paths.contains("装饰材料数据标准和要求 V2.0.docx"))
    }

    @Test func toolCallParenVariant() {
        let paths = joins("⏺ Read(装饰材料数据标准和要求 V2.0.docx)", at: "装饰")
        #expect(paths.contains("装饰材料数据标准和要求 V2.0.docx"))
    }

    @Test func rootedAnchorNeverGluesLeftProse() {
        #expect(joins("删除了 /Users/nova/report.txt", at: "/Users").isEmpty)
    }

    @Test func rootedPathWithSpaceExtendsRight() {
        let paths = joins("见 /Users/nova/我的 文档/说明.docx", at: "/Users")
        #expect(paths == ["/Users/nova/我的 文档/说明.docx"])
    }

    @Test func doubleSpaceIsColumnGapNotName() {
        let paths = joins("结果  报告 V2.0.docx", at: "报告")
        #expect(paths == ["报告 V2.0.docx"])
    }

    @Test func englishSpacedName() {
        let paths = joins("saved My Report v3.pdf just now", at: "Report")
        #expect(paths.contains("My Report v3.pdf"))
        // Nothing right of the extension run joins.
        #expect(!paths.contains { $0.hasSuffix("just") || $0.hasSuffix("now") })
    }

    @Test func tapCandidatesIncludeSpacedJoin() {
        let line = "已更新 装饰材料数据标准和要求 V2.0.docx。"
        let tester = PathHitTester(screenText: line, cols: 200)
        let col = PathDetector.cellSpan(inLine: line, of: line.range(of: "材料")!).start
        let cands = tester.tapCandidates(absRow: 0, col: col)
        #expect(cands.contains { $0.path == "装饰材料数据标准和要求 V2.0.docx" })
        #expect(!cands.contains { $0.fastPath })
    }

    @Test func hoverFallbackCoversSpacedName() {
        let line = "已更新 装饰材料数据标准和要求 V2.0.docx"
        let tester = PathHitTester(screenText: line, cols: 200)
        let col = PathDetector.cellSpan(inLine: line, of: line.range(of: "标准")!).start
        let hit = tester.hit(absRow: 0, col: col)
        #expect(hit?.candidate.path == "装饰材料数据标准和要求 V2.0.docx")
        #expect(hit?.candidate.explicit == false)
    }

    // A markdown / CLI bullet is made of characters that are legal inside a
    // name, so the left-extension used to swallow it and — being the longest
    // guess — offer "- docs/…md" as candidate #1, which is the name the panel
    // then showed.
    @Test func leadingBulletNeverJoinsIntoName() {
        #expect(joins("- docs/流程引擎-技术文档.md —— 给接手的人", at: "docs/").isEmpty)
        #expect(joins("* README.md 是入口", at: "README.md").isEmpty)
        #expect(joins("1. docs/design.md 先读", at: "docs/").isEmpty)
        #expect(joins("⏺ - docs/design.md", at: "docs/").isEmpty)
    }

    @Test func bulletLineTapYieldsCleanPath() {
        let line = "- docs/流程引擎-技术文档.md —— 给接手的人"
        let tester = PathHitTester(screenText: line, cols: 200)
        let col = PathDetector.cellSpan(inLine: line, of: line.range(of: "流程")!).start
        #expect(tester.tapCandidates(absRow: 0, col: col).map(\.path)
                == ["docs/流程引擎-技术文档.md"])
    }

    // The head-of-line restriction: mid-line a lone hyphen is name material.
    @Test func midLineHyphenStillJoins() {
        let paths = joins("saved Report - Final v2.pdf ok", at: "Report")
        #expect(paths.contains("Report - Final v2.pdf"))
    }

    // A bullet opening the next line is the next list item, not the tail of
    // the path above it.
    @Test func wrapChainStopsAtNextBullet() {
        let line = "见 /Users/nova/code/bento-term/Modules/Kit/Sources/Long"
        let tester = PathHitTester(screenText: line + "\n- 下一条", cols: 56)
        let col = PathDetector.cellSpan(inLine: line, of: line.range(of: "/Users")!).start
        #expect(tester.tapCandidates(absRow: 0, col: col)
                .allSatisfy { !$0.path.contains("-") || !$0.path.hasSuffix("-") })
    }

    @Test func plainAbsoluteTapKeepsFastPath() {
        let line = "⏺ Read(/Users/nova/code/App.swift)"
        let tester = PathHitTester(screenText: line, cols: 200)
        let col = PathDetector.cellSpan(inLine: line, of: line.range(of: "/Users")!).start
        let cands = tester.tapCandidates(absRow: 0, col: col)
        #expect(cands.first?.fastPath == true)
        #expect(cands.first?.path == "/Users/nova/code/App.swift")
    }

    @Test func wrapAtSpaceOffersSpaceRestoredJoin() {
        // The TUI word-wrapped a spaced filename AT its space (space eaten at
        // the boundary): first logical line ends with the CJK half near the
        // wrap width, next line starts with the extension half.
        // "已更新 装饰材料数据标准和要求" = 31 cells; cols 36 → reaches 36-8=28. ✓
        let text = "已更新 装饰材料数据标准和要求\nV2.0.docx"
        let tester = PathHitTester(screenText: text, cols: 36)
        // Tap the extension half on the second line (visual row 1, col 0).
        let cands = tester.tapCandidates(absRow: 1, col: 0)
        let paths = cands.map(\.path)
        #expect(paths.contains("装饰材料数据标准和要求 V2.0.docx"))   // space restored
        #expect(paths.contains("装饰材料数据标准和要求V2.0.docx"))    // direct join kept
    }

    @Test func tapOnLoneFragmentOffersItRaw() {
        // The front half of a spaced name with no extension anywhere nearby:
        // no pattern matches, but the tap must still hand the resolver the
        // fragment (its index fragment-matching finds the real file).
        let line = "装饰材料数据标准和要求"
        let tester = PathHitTester(screenText: line, cols: 200)
        let cands = tester.tapCandidates(absRow: 0, col: 2)
        #expect(cands.map(\.path) == ["装饰材料数据标准和要求"])
        #expect(cands.first?.fastPath == false)
    }
}

// MARK: - Link lines (TUI hard-wrapped URLs)

@Suite struct LinkLineChainTests {
    /// logicalLine at the display cell of `sub`'s first occurrence in the
    /// given LOGICAL line index.
    private func linkLine(_ text: String, cols: Int, lineIdx: Int, at sub: String)
        -> (line: String, cell: Int)? {
        let t = PathHitTester(screenText: text, cols: cols)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line = lines[lineIdx]
        guard let r = line.range(of: sub) else { return nil }
        let cell = PathDetector.cellSpan(inLine: line, of: r).start
        var absRow = 0
        for l in lines[0..<lineIdx] { absRow += TerminalGeometry.visualRows(l, cols: cols) }
        return t.logicalLine(absRow: absRow + cell / cols, col: cell % cols)
    }

    /// Captured from a 49-column phone pane: Claude Code word-wrapped the
    /// artifact URL onto a second, indented line six columns short of the
    /// width. Tapping either fragment must yield the whole URL.
    @Test func claudeCodeWrappedURLJoinsFromEitherLine() throws {
        let text = "  ⎿  Published ⧉\n"
                 + "     https://claude.ai/code/artifact/b0d3c96\n"
                 + "     8-7bef-43e4-8ccc-6916367f306b\n"
                 + "\n  Read 1 file"
        let whole = "https://claude.ai/code/artifact/b0d3c968-7bef-43e4-8ccc-6916367f306b"
        let a = try #require(linkLine(text, cols: 49, lineIdx: 1, at: "artifact"))
        #expect(a.line == whole)
        #expect(a.cell == "https://claude.ai/code/".count)
        let b = try #require(linkLine(text, cols: 49, lineIdx: 2, at: "43e4"))
        #expect(b.line == whole)
        #expect(b.cell == "https://claude.ai/code/artifact/b0d3c968-7bef-".count)
    }

    /// The other shape from the same pane: the first line fills the width
    /// exactly and the tail is short.
    @Test func fullWidthLineJoinsShortTail() throws {
        let text = "⏺ 方案我写成了一页可读的设计文档：\n"
                 + "  https://claude.ai/code/artifact/b0d3c968-7bef-4\n"
                 + "  3e4-8ccc-6916367f306b\n"
        let r = try #require(linkLine(text, cols: 49, lineIdx: 2, at: "8ccc"))
        #expect(r.line == "https://claude.ai/code/artifact/b0d3c968-7bef-43e4-8ccc-6916367f306b")
    }

    /// A URL that ends a line near the width, followed by a sentence: the
    /// next word would have fitted after it, so it is not a continuation.
    @Test func nextSentenceIsNotAContinuation() throws {
        let text = "  see https://example.com/docs/getting-star\n"
                 + "  and then run the build"
        // 43 cells used, "and" needs 4 more: fits in 48.
        let r = try #require(linkLine(text, cols: 48, lineIdx: 0, at: "example"))
        #expect(r.line == "  see https://example.com/docs/getting-star")
        #expect(r.cell == 14)
    }

    /// Sentence punctuation on the URL ends the chain even when the next
    /// word is too long to have fitted.
    @Test func punctuationEndsTheChain() throws {
        let text = "  see https://example.com/docs/getting-star.\n"
                 + "  implementation-details follow"
        let r = try #require(linkLine(text, cols: 46, lineIdx: 0, at: "example"))
        #expect(r.line == "  see https://example.com/docs/getting-star.")
    }

    /// A bullet on the next line is the next list item.
    @Test func listMarkerEndsTheChain() throws {
        let text = "- https://example.com/a/very/long/path/here\n"
                 + "- https://example.com/b"
        let r = try #require(linkLine(text, cols: 44, lineIdx: 0, at: "example"))
        #expect(r.line == "- https://example.com/a/very/long/path/here")
    }

    /// Plain lines are returned untouched, cell included.
    @Test func unwrappedLineUnchanged() throws {
        let r = try #require(linkLine("visit https://x.com now\nnext", cols: 80, lineIdx: 0, at: "x.com"))
        #expect(r.line == "visit https://x.com now")
        #expect(r.cell == 14)
    }
}

// MARK: - Dirty Agent TUI wraps (boxes, narrow columns, early structural breaks, multi-line URLs)

@Suite struct DirtyTUIWrapTests {
    private func tap(_ text: String, cols: Int, lineIdx: Int, at sub: String)
        -> [PathHitTester.TapCandidate] {
        let t = PathHitTester(screenText: text, cols: cols)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line = lines[lineIdx]
        guard let r = line.range(of: sub) else { return [] }
        let cell = PathDetector.cellSpan(inLine: line, of: r).start
        var absRow = 0
        for l in lines[0..<lineIdx] { absRow += TerminalGeometry.visualRows(l, cols: cols) }
        return t.tapCandidates(absRow: absRow + cell / cols, col: cell % cols)
    }

    private func hover(_ text: String, cols: Int, lineIdx: Int, at sub: String) -> PathHitTester.Hit? {
        let t = PathHitTester(screenText: text, cols: cols)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line = lines[lineIdx]
        guard let r = line.range(of: sub) else { return nil }
        let cell = PathDetector.cellSpan(inLine: line, of: r).start
        var absRow = 0
        for l in lines[0..<lineIdx] { absRow += TerminalGeometry.visualRows(l, cols: cols) }
        return t.hit(absRow: absRow + cell / cols, col: cell % cols)
    }

    private func link(_ text: String, cols: Int, lineIdx: Int, at sub: String) -> (line: String, cell: Int)? {
        let t = PathHitTester(screenText: text, cols: cols)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line = lines[lineIdx]
        guard let r = line.range(of: sub) else { return nil }
        let cell = PathDetector.cellSpan(inLine: line, of: r).start
        var absRow = 0
        for l in lines[0..<lineIdx] { absRow += TerminalGeometry.visualRows(l, cols: cols) }
        return t.logicalLine(absRow: absRow + cell / cols, col: cell % cols)
    }

    @Test func boxedTUIPanelJoinsPathAndHoverInWidePane() throws {
        let expected = "~/.gemini/antigravity-cli/brain/b952472d-f561-4bae-a850-a6ae237440c2/scratch/bento-ui-spec.html"
        let text = "╭──────────────────────────────────────────────────────────────────╮\n"
                 + "│  ~/.gemini/antigravity-cli/brain/b952472d-f561-4bae-a850-        │\n"
                 + "│  a6ae237440c2/scratch/bento-ui-spec.html                         │\n"
                 + "╰──────────────────────────────────────────────────────────────────╯"
        for (idx, sub) in [(1, "antigravity"), (2, "bento-ui-spec")] {
            let cands = tap(text, cols: 140, lineIdx: idx, at: sub)
            #expect(cands.first?.path == expected)
            let h = try #require(hover(text, cols: 140, lineIdx: idx, at: sub))
            #expect(h.candidate.path == expected)
            #expect(Set(h.spans.map(\.row)) == [1, 2])
        }
    }

    @Test func boxedTUIPanelJoinsHTTPAndFileURLs() throws {
        let httpText = "│  https://shangs-macbook-air.tail4abc9b.ts.net/bento-term/        │\n"
                     + "│  install-dev.sh                                                  │"
        let r1 = try #require(link(httpText, cols: 140, lineIdx: 1, at: "install-dev"))
        #expect(r1.line == "https://shangs-macbook-air.tail4abc9b.ts.net/bento-term/install-dev.sh")

        let fileText = "│  file:///Users/nova/.gemini/antigravity-cli/brain/b952472d-      │\n"
                     + "│  f561-4bae-a850-a6ae237440c2/scratch/bento-ui-spec.html          │"
        let r2 = try #require(link(fileText, cols: 140, lineIdx: 0, at: "antigravity"))
        #expect(r2.line == "file:///Users/nova/.gemini/antigravity-cli/brain/b952472d-f561-4bae-a850-a6ae237440c2/scratch/bento-ui-spec.html")
    }

    @Test func narrowTUIColumnInfersBlockMarginWithoutBorders() throws {
        let text = "  Here is a summary of the module architecture and files changed during this\n"
                 + "  refactor, formatted to a fixed column width inside a much wider terminal.\n"
                 + "  Please inspect Modules/BentoFilePreviewKit/Sources/BentoFilePreviewKit/Ter\n"
                 + "  minalWrapStitcher.swift carefully before running the test suite again.\n"
                 + "  Everything in the workspace compiles and passes cleanly now after rebuild."
        let cands = tap(text, cols: 130, lineIdx: 3, at: "minalWrap")
        #expect(cands.first?.path
                == "Modules/BentoFilePreviewKit/Sources/BentoFilePreviewKit/TerminalWrapStitcher.swift")
    }

    @Test func structuralEarlyBreakAtDelimiterInWidePane() throws {
        let p1 = "~/.gemini/antigravity-cli/brain/b952472d-f561-4bae-a850-\n"
               + "a6ae237440c2/scratch/bento-ui-spec.html"
        #expect(tap(p1, cols: 140, lineIdx: 0, at: "antigravity").first?.path
                == "~/.gemini/antigravity-cli/brain/b952472d-f561-4bae-a850-a6ae237440c2/scratch/bento-ui-spec.html")

        let p2 = "/Users/nova/code/bento-term/Modules/\n"
               + "BentoFilePreviewKit/Sources/PathDetection.swift"
        #expect(tap(p2, cols: 140, lineIdx: 1, at: "PathDetection").first?.path
                == "/Users/nova/code/bento-term/Modules/BentoFilePreviewKit/Sources/PathDetection.swift")
    }

    @Test func quoteBarScrollbarAndLineNumberGutter() throws {
        let quoteText = "▎ /Users/nova/code/bento-term/Modules/                              █\n"
                      + "▎ BentoFilePreviewKit/Sources/BentoFilePreviewKit/PathDetection.swi █\n"
                      + "▎ ft                                                                █"
        #expect(tap(quoteText, cols: 120, lineIdx: 2, at: "ft").first?.path
                == "/Users/nova/code/bento-term/Modules/BentoFilePreviewKit/Sources/BentoFilePreviewKit/PathDetection.swift")

        let gutterText = "  12 │   https://example.com/v1/projects/\n"
                       + "  13 │   bento-term/releases/latest"
        let r = try #require(link(gutterText, cols: 120, lineIdx: 0, at: "projects"))
        #expect(r.line == "https://example.com/v1/projects/bento-term/releases/latest")
    }

    @Test func urlBreaksAfterHostDotQueryPortAndSixLines() throws {
        let hostDot = "Open https://shangs-macbook-air.\ntail4abc9b.ts.net/bento-term/install-dev.sh"
        #expect(try #require(link(hostDot, cols: 120, lineIdx: 0, at: "shangs")).line
                == "https://shangs-macbook-air.tail4abc9b.ts.net/bento-term/install-dev.sh")

        let query = "GET https://example.com/api?\ntoken=abc&next=1"
        #expect(try #require(link(query, cols: 120, lineIdx: 1, at: "token")).line
                == "https://example.com/api?token=abc&next=1")

        let port = "Server http://localhost:\n8766/version.txt"
        #expect(try #require(link(port, cols: 120, lineIdx: 1, at: "8766")).line
                == "http://localhost:8766/version.txt")

        let oauth = "  https://accounts.example.com/o/oauth2/v2/\n"
                  + "  auth?client_id=1234567890abcdef&redirect_\n"
                  + "  uri=http%3A%2F%2F127.0.0.1%3A54321%2Fcb&\n"
                  + "  response_type=code&scope=openid%20profile&\n"
                  + "  state=xyz987654321&code_challenge=abcdefg\n"
                  + "  hijklmnop&code_challenge_method=S256"
        let joined = try #require(link(oauth, cols: 45, lineIdx: 5, at: "S256"))
        #expect(joined.line == "https://accounts.example.com/o/oauth2/v2/auth?client_id=1234567890abcdef&redirect_uri=http%3A%2F%2F127.0.0.1%3A54321%2Fcb&response_type=code&scope=openid%20profile&state=xyz987654321&code_challenge=abcdefghijklmnop&code_challenge_method=S256")
    }

    @Test func negativeGuardsAndExplicitContinuations() throws {
        let twoURLs = "https://a.example/some/very/long/path/here/\n"
                    + "https://b.example/other/file.html"
        #expect(try #require(link(twoURLs, cols: 45, lineIdx: 0, at: "a.example")).line
                == "https://a.example/some/very/long/path/here/")
        #expect(try #require(link(twoURLs, cols: 45, lineIdx: 1, at: "b.example")).line
                == "https://b.example/other/file.html")

        let proseHyphen = "This is a well-\nknown caveat."
        #expect(tap(proseHyphen, cols: 80, lineIdx: 1, at: "known").map(\.path) == ["known"])

        let toolWrapped = "⏺ Read(very_long_directory_prefix\n_baz/file.swift)"
        #expect(tap(toolWrapped, cols: 36, lineIdx: 0, at: "very_long").first?.path == "very_long_directory_prefix_baz/file.swift")
        #expect(tap(toolWrapped, cols: 36, lineIdx: 1, at: "file.swift").first?.path == "very_long_directory_prefix_baz/file.swift")

        let backslashPath = "/Users/nova/code/\\\nbento-term/Package.swift"
        #expect(tap(backslashPath, cols: 80, lineIdx: 1, at: "Package.swift").first?.path
                == "/Users/nova/code/bento-term/Package.swift")

        let unicodeCont = "https://example.com/alpha↩\nbeta/gamma"
        #expect(try #require(link(unicodeCont, cols: 80, lineIdx: 0, at: "alpha")).line
                == "https://example.com/alphabeta/gamma")
    }
}
