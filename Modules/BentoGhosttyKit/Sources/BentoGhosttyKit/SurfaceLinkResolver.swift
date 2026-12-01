import Foundation
import os

/// The order both surfaces answer "is there a link here?" in.
///
/// The ENGINE first: an OSC 8 hyperlink's target lives in the cell attributes,
/// never on screen — Claude Code emits `ESC]8;;URL ESC\ anchor ESC]8;; ESC\` and
/// its anchor is often prose in another language — so no scrape can recover it;
/// only ghostty, which parsed the sequence, has it. How the engine is asked
/// differs per platform (the Mac remembers the last hover, anchored to a cell;
/// a touch has no hover, so iOS provokes one at the tapped cell), which is why
/// the caller hands the answer in rather than this asking.
///
/// Then a scrape of the logical line under the point, from the same screen
/// snapshot path detection reads — one picture of the screen for both, so a URL
/// can't be invisible to one detector and fuzzy-matched as a path by the other.
public enum SurfaceLinkResolver {
    public struct FileLinkTarget: Equatable, Sendable {
        public let path: String
        public let line: Int?

        public init(path: String, line: Int? = nil) {
            self.path = path
            self.line = line
        }
    }

    /// Parses a `file://` URI (with empty or `localhost` host) into a file path
    /// and optional line number (`#L10`, `#L10-L20`, `#10`). Returns nil for
    /// non-`file` schemes, remote authority hosts, or non-absolute paths.
    public static func fileTarget(from urlString: String) -> FileLinkTarget? {
        guard let components = URLComponents(string: urlString),
              components.scheme?.lowercased() == "file" else {
            return nil
        }
        if let host = components.host, !host.isEmpty, host.lowercased() != "localhost" {
            return nil
        }
        let path = components.path
        guard !path.isEmpty, path.hasPrefix("/") else { return nil }
        return FileLinkTarget(path: path, line: parseLineFragment(components.fragment))
    }

    private static func parseLineFragment(_ fragment: String?) -> Int? {
        guard let fragment, !fragment.isEmpty else { return nil }
        let startToken = fragment.split(separator: "-", maxSplits: 1)[0]
        let digits = (startToken.first == "L" || startToken.first == "l")
            ? startToken.dropFirst()
            : startToken[...]
        guard let line = Int(digits), line > 0 else { return nil }
        return line
    }

    public static func url(engine: String?,
                           logicalLine: () -> (line: String, cell: Int)?) -> String? {
        if let engine {
            linkLog.log("link via engine (OSC 8) ⟨\(engine, privacy: .public)⟩")
            return engine
        }
        guard let (line, cell) = logicalLine() else { return nil }
        return TerminalLinkDetector.urlHit(inLine: line, atCell: cell)
    }
}
