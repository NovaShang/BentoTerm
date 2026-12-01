import Foundation
import BentoFoundationKit

/// Per-line layout analysis separating TUI chrome (left borders, line-number
/// gutters, accent bars, right box borders, scrollbars, and line-continuation
/// markers) from real textual content.
struct TerminalLineFrame {
    let contentStart: String.Index
    let contentEnd: String.Index
    /// Display cell column where `contentStart` begins.
    let leftCol: Int
    /// Display cell column where `contentEnd` ends.
    let rightCol: Int
    /// Display cell column of the detected right border or scrollbar, if any.
    let rightWallCol: Int?
    /// True if a vertical box-drawing or block border glyph was stripped on the left.
    let hasLeftBorder: Bool
    /// True if an explicit continuation marker (`↩`, `↪`, `↵`, `⏎`, or bare `\`)
    /// was stripped from the right end of content.
    let hasExplicitContinuation: Bool

    var isBlank: Bool { contentStart >= contentEnd }

    private static let leftBorderGlyphs = "│┃║┆┊▏▎▍▌▋▊▉█|"
    private static let rightBorderGlyphs = "│┃║┆┊▕▐█▓▒░"
    private static let gutterSeparatorGlyphs = "│┃║┆┊|▏▎"
    private static let explicitContinuationGlyphs = "\u{21A9}\u{21AA}\u{21B5}\u{23CE}" // ↩ ↪ ↵ ⏎

    static func analyze(_ line: String, cols: Int) -> TerminalLineFrame {
        var start = line.startIndex
        var hasLeftBorder = false

        func skipLeadingDecorations(from idx: inout String.Index) {
            while idx < line.endIndex, PathDetector.isDecoration(line[idx]) {
                if leftBorderGlyphs.contains(line[idx]) { hasLeftBorder = true }
                idx = line.index(after: idx)
            }
        }

        skipLeadingDecorations(from: &start)

        // Optional line-number gutter: 1..6 ASCII digits, optional spaces, then
        // a vertical separator (` 42 │ `). Does not consume `1. ` list markers.
        if start < line.endIndex, line[start].isASCII, line[start].isNumber {
            var cursor = start
            var digitCount = 0
            while cursor < line.endIndex, line[cursor].isASCII, line[cursor].isNumber {
                digitCount += 1
                if digitCount > 6 { break }
                cursor = line.index(after: cursor)
            }
            if (1...6).contains(digitCount) {
                while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
                    cursor = line.index(after: cursor)
                }
                if cursor < line.endIndex, gutterSeparatorGlyphs.contains(line[cursor]) {
                    hasLeftBorder = true
                    start = line.index(after: cursor)
                    skipLeadingDecorations(from: &start)
                }
            }
        }

        var end = line.endIndex
        var wallStart: String.Index? = nil
        var hasExplicitContinuation = false

        func trimTrailingWhitespace() {
            while end > start {
                let prev = line.index(before: end)
                guard line[prev].isWhitespace else { break }
                end = prev
            }
        }

        trimTrailingWhitespace()

        // Strip right-side box borders / scrollbars (and trailing ASCII `|`
        // when padded or flush at the right margin, so `cmd |` is untouched).
        while end > start {
            let prev = line.index(before: end)
            let ch = line[prev]
            if rightBorderGlyphs.contains(ch) {
                wallStart = prev
                end = prev
                trimTrailingWhitespace()
            } else if ch == "|" {
                let pipeCol = PathDetector.cellSpan(inLine: line, of: line.startIndex..<prev).end
                var spaceCount = 0
                var check = prev
                while check > start {
                    let before = line.index(before: check)
                    guard line[before] == " " || line[before] == "\t" else { break }
                    spaceCount += 1
                    check = before
                }
                if spaceCount >= 2 || pipeCol >= max(0, cols - 2) {
                    wallStart = prev
                    end = prev
                    trimTrailingWhitespace()
                } else {
                    break
                }
            } else {
                break
            }
        }

        if end > start {
            let prev = line.index(before: end)
            let ch = line[prev]
            if explicitContinuationGlyphs.contains(ch) {
                hasExplicitContinuation = true
                end = prev
                trimTrailingWhitespace()
            } else if ch == "\\", prev == start || line[line.index(before: prev)] != "\\" {
                hasExplicitContinuation = true
                end = prev
            }
        }

        let leftCol = PathDetector.cellSpan(inLine: line, of: line.startIndex..<start).end
        let rightCol = PathDetector.cellSpan(inLine: line, of: line.startIndex..<end).end
        let rightWallCol = wallStart.map {
            PathDetector.cellSpan(inLine: line, of: line.startIndex..<$0).end
        }
        return TerminalLineFrame(
            contentStart: start,
            contentEnd: end,
            leftCol: leftCol,
            rightCol: rightCol,
            rightWallCol: rightWallCol,
            hasLeftBorder: hasLeftBorder,
            hasExplicitContinuation: hasExplicitContinuation
        )
    }
}

/// Estimates the effective right wrap column for a block of lines inside an agent
/// TUI (e.g. a bordered card or narrow markdown column inside a wide pane).
enum BlockMarginEstimator {
    private static let neighborWindow = 8
    private static let minInferredColumn = 36
    private static let clusterTolerance = 4

    static func effectiveLimit(for lineIdx: Int, frames: [TerminalLineFrame], cols: Int) -> Int {
        if let wall = frames[lineIdx].rightWallCol {
            return max(1, wall)
        }
        let targetBorder = frames[lineIdx].hasLeftBorder
        var otherRights: [Int] = []

        var up = lineIdx - 1
        while up >= max(0, lineIdx - neighborWindow) {
            let f = frames[up]
            if f.isBlank || f.hasLeftBorder != targetBorder { break }
            otherRights.append(f.rightCol)
            up -= 1
        }
        var down = lineIdx + 1
        while down <= min(frames.count - 1, lineIdx + neighborWindow) {
            let f = frames[down]
            if f.isBlank || f.hasLeftBorder != targetBorder { break }
            otherRights.append(f.rightCol)
            down += 1
        }

        guard let localMax = otherRights.max(),
              localMax >= minInferredColumn,
              localMax < cols else {
            return cols
        }
        let clustered = otherRights.filter { $0 >= localMax - clusterTolerance }.count
        return clustered >= 2 ? localMax : cols
    }
}

/// Reassembles tokens wrapped across adjacent physical/logical terminal lines
/// inside dirty agent TUI output (cards, gutters, early delimiter breaks,
/// multi-line OAuth URLs) using one shared boundary/continuation model.
enum TerminalWrapStitcher {
    static let maxChainLines = 12

    enum Mode {
        case path
        case url
    }

    static func stitch(
        anchorLine: Int,
        anchorRange: Range<String.Index>,
        lines: [String],
        frames: [TerminalLineFrame],
        cols: Int,
        mode: Mode
    ) -> (pieces: [(li: Int, range: Range<String.Index>)], anchorIdx: Int) {
        var pieces: [(li: Int, range: Range<String.Index>)] = [(anchorLine, anchorRange)]
        var anchorIdx = 0

        while pieces.count < maxChainLines {
            let head = pieces[0]
            let headLine = lines[head.li]
            let headFrame = frames[head.li]
            guard head.li > 0,
                  head.range.lowerBound == headFrame.contentStart,
                  head.range.lowerBound < headFrame.contentEnd else { break }
            let prevLi = head.li - 1
            let prevLine = lines[prevLi]
            guard let tail = tailRange(in: prevLine, frame: frames[prevLi], mode: mode),
                  canJoin(prevIdx: prevLi,
                          prevTail: prevLine[tail],
                          nextIdx: head.li,
                          nextHead: headLine[head.range],
                          lines: lines,
                          frames: frames,
                          cols: cols,
                          mode: mode) else { break }
            pieces.insert((prevLi, tail), at: 0)
            anchorIdx += 1
        }

        while pieces.count < maxChainLines {
            let last = pieces[pieces.count - 1]
            let lastLine = lines[last.li]
            let lastFrame = frames[last.li]
            guard last.range.upperBound == lastFrame.contentEnd,
                  last.li + 1 < lines.count else { break }
            let nextLi = last.li + 1
            let nextLine = lines[nextLi]
            guard let next = headRange(in: nextLine, frame: frames[nextLi], mode: mode),
                  canJoin(prevIdx: last.li,
                          prevTail: lastLine[last.range],
                          nextIdx: nextLi,
                          nextHead: nextLine[next],
                          lines: lines,
                          frames: frames,
                          cols: cols,
                          mode: mode) else { break }
            pieces.append((nextLi, next))
        }

        return (pieces, anchorIdx)
    }

    static func headRange(in line: String, frame: TerminalLineFrame, mode: Mode) -> Range<String.Index>? {
        guard frame.contentStart < frame.contentEnd else { return nil }
        switch mode {
        case .path:
            guard PathDetector.isPathLegal(line[frame.contentStart]) else { return nil }
            var hi = line.index(after: frame.contentStart)
            while hi < frame.contentEnd, PathDetector.isPathLegal(line[hi]) {
                hi = line.index(after: hi)
            }
            return frame.contentStart..<hi
        case .url:
            guard !line[frame.contentStart].isWhitespace else { return nil }
            var hi = line.index(after: frame.contentStart)
            while hi < frame.contentEnd, !line[hi].isWhitespace {
                hi = line.index(after: hi)
            }
            return frame.contentStart..<hi
        }
    }

    static func tailRange(in line: String, frame: TerminalLineFrame, mode: Mode) -> Range<String.Index>? {
        guard frame.contentStart < frame.contentEnd else { return nil }
        switch mode {
        case .path:
            let content = frame.contentStart..<frame.contentEnd
            let innerMatches = PathDetector.matches(in: line).filter {
                $0.quotedInner == nil
                    && $0.range.lowerBound >= content.lowerBound
                    && $0.range.upperBound == content.upperBound
            }
            if let best = innerMatches.min(by: {
                ($0.priority, $0.range.lowerBound) < ($1.priority, $1.range.lowerBound)
            }) {
                return best.range
            }
            let last = line.index(before: frame.contentEnd)
            guard PathDetector.isPathLegal(line[last]) else { return nil }
            var lo = last
            while lo > frame.contentStart {
                let prev = line.index(before: lo)
                guard PathDetector.isPathLegal(line[prev]) else { break }
                lo = prev
            }
            // Strip tool-call chrome (`Read(foo_bar` → `foo_bar`) by trimming
            // through the last unmatched opening bracket in the fallback run.
            lo = trimAfterUnmatchedOpener(in: line, range: lo..<frame.contentEnd)
            return lo < frame.contentEnd ? lo..<frame.contentEnd : nil
        case .url:
            let last = line.index(before: frame.contentEnd)
            guard !line[last].isWhitespace else { return nil }
            var lo = last
            while lo > frame.contentStart {
                let prev = line.index(before: lo)
                guard !line[prev].isWhitespace else { break }
                lo = prev
            }
            return lo..<frame.contentEnd
        }
    }

    private static func trimAfterUnmatchedOpener(
        in line: String,
        range: Range<String.Index>
    ) -> String.Index {
        let pairs: [Character: Character] = [
            "(": ")", "[": "]", "{": "}",
            "（": "）", "【": "】", "「": "」", "《": "》",
        ]
        var stack: [(opener: Character, idx: String.Index)] = []
        var idx = range.lowerBound
        while idx < range.upperBound {
            let ch = line[idx]
            if pairs[ch] != nil {
                stack.append((ch, idx))
            } else if let top = stack.last, pairs[top.opener] == ch {
                stack.removeLast()
            }
            idx = line.index(after: idx)
        }
        guard let unmatched = stack.last else { return range.lowerBound }
        let after = line.index(after: unmatched.idx)
        return after < range.upperBound ? after : range.lowerBound
    }

    static func canJoin(
        prevIdx: Int,
        prevTail: Substring,
        nextIdx: Int,
        nextHead: Substring,
        lines: [String],
        frames: [TerminalLineFrame],
        cols: Int,
        mode: Mode
    ) -> Bool {
        guard !prevTail.isEmpty, !nextHead.isEmpty else { return false }

        // A bullet or a brand-new URL on the next line always starts a new item.
        if PathDetector.isLeadingListMarker(nextHead, before: lines[nextIdx][..<nextHead.startIndex]) {
            return false
        }
        if startsWithURLScheme(nextHead) { return false }

        let prevFrame = frames[prevIdx]
        let nextFrame = frames[nextIdx]
        if let wallA = prevFrame.rightWallCol, let wallB = nextFrame.rightWallCol,
           abs(wallA - wallB) > 2 {
            return false
        }

        switch mode {
        case .path:
            if let first = nextHead.first, "/~".contains(first),
               !prevTail.contains("/") && !prevTail.contains(".") {
                return false
            }
        case .url:
            if let end = prevTail.last {
                if ",;!)".contains(end) { return false }
                if end == "." {
                    guard allowsHostDotContinuation(prevTail: prevTail, nextHead: nextHead) else {
                        return false
                    }
                } else if end == ":" {
                    guard allowsColonContinuation(prevTail: prevTail, nextHead: nextHead) else {
                        return false
                    }
                }
            }
        }

        if prevFrame.hasExplicitContinuation { return true }

        let limit = BlockMarginEstimator.effectiveLimit(for: prevIdx, frames: frames, cols: cols)
        let used = prevFrame.rightCol
        let headCells = TerminalGeometry.displayCells(String(nextHead))
        let margin = min(8, max(1, limit / 4))
        let nearLimit = used >= limit - margin
        let overflows = used + 1 + headCells > limit

        if isStructuralBreak(prevTail: prevTail, nextHead: nextHead, mode: mode) {
            return true
        }

        switch mode {
        case .url:
            return (nearLimit && overflows)
                || (overflows && used >= limit / 2 && prevTail.contains("://"))
        case .path:
            return nearLimit || (overflows && used >= limit / 2)
        }
    }

    private static func startsWithURLScheme(_ text: Substring) -> Bool {
        let lower = text.prefix(10).lowercased()
        return lower.hasPrefix("https://")
            || lower.hasPrefix("http://")
            || lower.hasPrefix("file://")
            || lower.hasPrefix("ftp://")
            || lower.hasPrefix("ftps://")
            || lower.hasPrefix("mailto:")
    }

    private static func allowsHostDotContinuation(prevTail: Substring, nextHead: Substring) -> Bool {
        guard let schemeSep = prevTail.range(of: "://") else { return false }
        let afterScheme = prevTail[schemeSep.upperBound...]
        guard !afterScheme.contains("/"),
              let first = nextHead.first,
              first.isASCII && first.isLetter && first.isLowercase else {
            return false
        }
        return true
    }

    private static func allowsColonContinuation(prevTail: Substring, nextHead: Substring) -> Bool {
        let lower = prevTail.lowercased()
        if lower.hasSuffix("http:") || lower.hasSuffix("https:")
            || lower.hasSuffix("file:") || lower.hasSuffix("ftp:")
            || lower.hasSuffix("ftps:") {
            return nextHead.hasPrefix("//")
        }
        if lower.hasSuffix("mailto:") { return true }
        guard prevTail.contains("://"), let first = nextHead.first else { return false }
        return first.isASCII && first.isNumber
    }

    private static func isStructuralBreak(
        prevTail: Substring,
        nextHead: Substring,
        mode: Mode
    ) -> Bool {
        let looksLikePathOrURL = prevTail.contains("://")
            || prevTail.contains("/")
            || prevTail.hasPrefix("~/")
            || prevTail.hasPrefix("./")
            || prevTail.hasPrefix("../")
        guard looksLikePathOrURL, let end = prevTail.last else { return false }

        switch mode {
        case .url:
            if end == "." {
                return allowsHostDotContinuation(prevTail: prevTail, nextHead: nextHead)
            }
            if end == ":" {
                return allowsColonContinuation(prevTail: prevTail, nextHead: nextHead)
            }
            guard "/-_?&=%".contains(end) else { return false }
            if let first = nextHead.first, first.isUppercase,
               let tailChar = nextHead.last, ".!".contains(tailChar) {
                return false
            }
            return true
        case .path:
            if let first = nextHead.first, "/~".contains(first) { return false }
            if end == "." {
                guard let first = nextHead.first,
                      first.isASCII && (first.isLetter || first.isNumber) else { return false }
            } else {
                guard "/-_".contains(end) else { return false }
            }
            if let first = nextHead.first, first.isUppercase,
               let tailChar = nextHead.last, ".!?".contains(tailChar) {
                return false
            }
            return true
        }
    }
}
