import Foundation

public struct SSHConfigEntry: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { alias }
    public var alias: String
    public var hostName: String
    public var port: UInt16
    public var user: String
    public var identityFile: String

    public init(
        alias: String = "",
        hostName: String = "",
        port: UInt16 = 22,
        user: String = "",
        identityFile: String = ""
    ) {
        self.alias = alias
        self.hostName = hostName
        self.port = port
        self.user = user
        self.identityFile = identityFile
    }

    public var isNew: Bool {
        alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public enum SSHConfigError: Error, LocalizedError, Equatable {
    case emptyAlias
    case emptyHostName
    case invalidAlias(String)
    case duplicateAlias(String)
    case hostNotFound(String)
    case nonMainFileEntry(String, URL)

    public var errorDescription: String? {
        switch self {
        case .emptyAlias:
            return "Alias cannot be empty."
        case .emptyHostName:
            return "HostName cannot be empty."
        case .invalidAlias(let value):
            return "Invalid alias '\(value)': wildcards and spaces are not allowed."
        case .duplicateAlias(let value):
            return "Host '\(value)' already exists in ~/.ssh/config."
        case .hostNotFound(let value):
            return "Host '\(value)' was not found in ~/.ssh/config."
        case .nonMainFileEntry(let alias, let url):
            return "Host '\(alias)' is defined in \(url.path); edit that file directly."
        }
    }
}

/// Lossless block-level reader and writer for OpenSSH `~/.ssh/config`.
///
/// Only the four basic directives (`HostName`, `Port`, `User`, `IdentityFile`)
/// are managed on `Host` blocks in the main config file; advanced directives
/// (`ProxyJump`, `ForwardAgent`, `Host *`, `Match`, `Include`, comments, etc.)
/// remain untouched.
public struct SSHConfigFile: Sendable {
    public struct ParsedEntry: Equatable, Sendable {
        public let entry: SSHConfigEntry
        public let sourceURL: URL
        public let isFromMainFile: Bool
        public let aliasCountInBlock: Int
    }

    public static var defaultURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false)
    }

    public let url: URL

    public init(url: URL = SSHConfigFile.defaultURL) {
        self.url = url
    }

    public static func loadAliases(from url: URL = SSHConfigFile.defaultURL) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for parsed in SSHConfigFile(url: url).loadAllParsedEntries() {
            let alias = parsed.entry.alias
            if seen.insert(alias).inserted {
                result.append(alias)
            }
        }
        return result
    }

    public static func loadEntries(from url: URL = SSHConfigFile.defaultURL) -> [SSHConfigEntry] {
        var seen = Set<String>()
        var result: [SSHConfigEntry] = []
        for parsed in SSHConfigFile(url: url).loadAllParsedEntries() {
            if seen.insert(parsed.entry.alias).inserted {
                result.append(parsed.entry)
            }
        }
        return result
    }

    public func loadEntries() -> [SSHConfigEntry] {
        var seen = Set<String>()
        var result: [SSHConfigEntry] = []
        for parsed in loadAllParsedEntries() {
            if seen.insert(parsed.entry.alias).inserted {
                result.append(parsed.entry)
            }
        }
        return result
    }

    public func loadAllParsedEntries() -> [ParsedEntry] {
        var visited = Set<String>()
        var result: [ParsedEntry] = []
        collectEntries(from: url, isMain: true, depth: 0, visited: &visited, into: &result)
        return result
    }

    public func entry(alias: String) -> ParsedEntry? {
        loadAllParsedEntries().first { $0.entry.alias == alias }
    }

    public func upsert(_ entry: SSHConfigEntry, replacingAlias oldAlias: String? = nil) throws {
        let trimmedAlias = entry.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHostName = entry.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = entry.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = entry.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedAlias.isEmpty else { throw SSHConfigError.emptyAlias }
        guard !trimmedHostName.isEmpty else { throw SSHConfigError.emptyHostName }
        guard !Self.isWildcardOrWhitespace(trimmedAlias) else {
            throw SSHConfigError.invalidAlias(trimmedAlias)
        }

        let target = SSHConfigEntry(
            alias: trimmedAlias,
            hostName: trimmedHostName,
            port: entry.port == 0 ? 22 : entry.port,
            user: trimmedUser,
            identityFile: trimmedIdentity
        )

        let existingText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var blocks = Self.parseBlocks(existingText)

        let lookupAlias = oldAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingOld = (lookupAlias?.isEmpty == false) ? lookupAlias : nil

        if let old = matchingOld {
            if old != target.alias, let collision = loadAllParsedEntries().first(where: { $0.entry.alias == target.alias }) {
                _ = collision
                throw SSHConfigError.duplicateAlias(target.alias)
            }
            guard let blockIndex = blocks.firstIndex(where: { $0.matchesHostAlias(old) }) else {
                if let external = loadAllParsedEntries().first(where: { $0.entry.alias == old && !$0.isFromMainFile }) {
                    throw SSHConfigError.nonMainFileEntry(old, external.sourceURL)
                }
                throw SSHConfigError.hostNotFound(old)
            }
            if blocks[blockIndex].aliases.count > 1 {
                blocks[blockIndex].removeAlias(old)
                blocks.append(Self.makeHostBlock(for: target, indent: Self.preferredIndent(in: blocks)))
            } else {
                blocks[blockIndex].update(with: target)
            }
        } else {
            if loadAllParsedEntries().contains(where: { $0.entry.alias == target.alias }) {
                throw SSHConfigError.duplicateAlias(target.alias)
            }
            blocks.append(Self.makeHostBlock(for: target, indent: Self.preferredIndent(in: blocks)))
        }

        let updatedText = Self.renderBlocks(blocks, trailingNewline: true)
        try writeAtomically(updatedText)
    }

    public func delete(alias: String) throws {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SSHConfigError.emptyAlias }

        let existingText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var blocks = Self.parseBlocks(existingText)

        guard let blockIndex = blocks.firstIndex(where: { $0.matchesHostAlias(trimmed) }) else {
            if let external = loadAllParsedEntries().first(where: { $0.entry.alias == trimmed && !$0.isFromMainFile }) {
                throw SSHConfigError.nonMainFileEntry(trimmed, external.sourceURL)
            }
            throw SSHConfigError.hostNotFound(trimmed)
        }

        if blocks[blockIndex].aliases.count > 1 {
            blocks[blockIndex].removeAlias(trimmed)
        } else {
            blocks.remove(at: blockIndex)
        }

        let updatedText = Self.renderBlocks(blocks, trailingNewline: !blocks.isEmpty)
        try writeAtomically(updatedText)
    }

    // MARK: - Recursive Parsing

    private func collectEntries(
        from fileURL: URL,
        isMain: Bool,
        depth: Int,
        visited: inout Set<String>,
        into result: inout [ParsedEntry]
    ) {
        guard depth < 3 else { return }
        let standardizedPath = fileURL.standardizedFileURL.path
        guard visited.insert(standardizedPath).inserted else { return }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return }

        let sshDir = fileURL.deletingLastPathComponent()
        let blocks = Self.parseBlocks(text)

        for block in blocks {
            switch block.kind {
            case .preamble, .match:
                for line in block.lines {
                    if let (keyword, value) = Self.parseDirective(line), keyword == "include" {
                        for pattern in Self.splitWhitespaceTokens(value) {
                            for included in Self.expandIncludePattern(pattern, relativeTo: sshDir) {
                                collectEntries(
                                    from: included,
                                    isMain: false,
                                    depth: depth + 1,
                                    visited: &visited,
                                    into: &result
                                )
                            }
                        }
                    }
                }
            case .host:
                for line in block.lines {
                    if let (keyword, value) = Self.parseDirective(line), keyword == "include" {
                        for pattern in Self.splitWhitespaceTokens(value) {
                            for included in Self.expandIncludePattern(pattern, relativeTo: sshDir) {
                                collectEntries(
                                    from: included,
                                    isMain: false,
                                    depth: depth + 1,
                                    visited: &visited,
                                    into: &result
                                )
                            }
                        }
                    }
                }
                let concreteAliases = block.aliases.filter { !Self.isWildcardPattern($0) }
                guard !concreteAliases.isEmpty else { continue }
                let details = block.extractedDirectives()
                for alias in concreteAliases {
                    let entry = SSHConfigEntry(
                        alias: alias,
                        hostName: details.hostName ?? "",
                        port: details.port ?? 22,
                        user: details.user ?? "",
                        identityFile: details.identityFile ?? ""
                    )
                    result.append(ParsedEntry(
                        entry: entry,
                        sourceURL: fileURL,
                        isFromMainFile: isMain,
                        aliasCountInBlock: concreteAliases.count
                    ))
                }
            }
        }
    }

    // MARK: - Block Representation

    private enum BlockKind: Equatable {
        case preamble
        case host
        case match
    }

    private struct Block: Equatable {
        var kind: BlockKind
        var lines: [String]

        var aliases: [String] {
            guard kind == .host, let firstLine = lines.first,
                  let (keyword, value) = SSHConfigFile.parseDirective(firstLine),
                  keyword == "host" else {
                return []
            }
            return SSHConfigFile.splitWhitespaceTokens(value)
        }

        func matchesHostAlias(_ alias: String) -> Bool {
            kind == .host && aliases.contains(alias)
        }

        mutating func removeAlias(_ alias: String) {
            guard kind == .host, !lines.isEmpty else { return }
            let remaining = aliases.filter { $0 != alias }
            lines[0] = "Host \(remaining.joined(separator: " "))"
        }

        mutating func update(with entry: SSHConfigEntry) {
            guard kind == .host, !lines.isEmpty else { return }
            let indent = detectedIndent()

            // Rewrite the Host line (preserving trailing comment if any).
            let trailingComment = SSHConfigFile.extractTrailingComment(from: lines[0])
            let suffix = trailingComment.map { " \($0)" } ?? ""
            lines[0] = "Host \(entry.alias)\(suffix)"

            upsertDirective(keyword: "HostName", value: entry.hostName, indent: indent)
            if entry.port == 22 {
                removeDirective(keyword: "Port")
            } else {
                upsertDirective(keyword: "Port", value: String(entry.port), indent: indent)
            }
            if entry.user.isEmpty {
                removeDirective(keyword: "User")
            } else {
                upsertDirective(keyword: "User", value: entry.user, indent: indent)
            }
            if entry.identityFile.isEmpty {
                removeDirective(keyword: "IdentityFile")
            } else {
                upsertDirective(keyword: "IdentityFile", value: SSHConfigFile.formatDirectiveValue(entry.identityFile), indent: indent)
            }
        }

        func extractedDirectives() -> (hostName: String?, port: UInt16?, user: String?, identityFile: String?) {
            var hostName: String?
            var port: UInt16?
            var user: String?
            var identityFile: String?

            for line in lines.dropFirst() {
                guard let (keyword, value) = SSHConfigFile.parseDirective(line) else { continue }
                switch keyword {
                case "hostname":
                    if hostName == nil { hostName = SSHConfigFile.unquote(value) }
                case "port":
                    if port == nil, let parsed = UInt16(SSHConfigFile.unquote(value)) { port = parsed }
                case "user":
                    if user == nil { user = SSHConfigFile.unquote(value) }
                case "identityfile":
                    if identityFile == nil { identityFile = SSHConfigFile.unquote(value) }
                default:
                    break
                }
            }
            return (hostName, port, user, identityFile)
        }

        private func detectedIndent() -> String {
            for line in lines.dropFirst() {
                guard SSHConfigFile.parseDirective(line) != nil else { continue }
                let leading = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                if !leading.isEmpty { return leading }
            }
            return "  "
        }

        private mutating func upsertDirective(keyword: String, value: String, indent: String) {
            let lowered = keyword.lowercased()
            for index in lines.indices.dropFirst() {
                if let (existingKey, _) = SSHConfigFile.parseDirective(lines[index]), existingKey == lowered {
                    let leading = String(lines[index].prefix(while: { $0 == " " || $0 == "\t" }))
                    let effectiveIndent = leading.isEmpty ? indent : leading
                    let separator = lines[index].contains("=") ? " = " : " "
                    let keyToken = SSHConfigFile.extractOriginalKeyword(lines[index]) ?? keyword
                    let comment = SSHConfigFile.extractTrailingComment(from: lines[index]).map { " \($0)" } ?? ""
                    lines[index] = "\(effectiveIndent)\(keyToken)\(separator)\(value)\(comment)"
                    return
                }
            }
            // Insert before trailing blank lines so blank separators stay between Host blocks.
            var insertAt = lines.count
            while insertAt > 1 && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                insertAt -= 1
            }
            lines.insert("\(indent)\(keyword) \(value)", at: insertAt)
        }

        private mutating func removeDirective(keyword: String) {
            let lowered = keyword.lowercased()
            lines = lines.enumerated().compactMap { index, line in
                if index > 0, let (existingKey, _) = SSHConfigFile.parseDirective(line), existingKey == lowered {
                    return nil
                }
                return line
            }
        }
    }

    private static func parseBlocks(_ text: String) -> [Block] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var rawLines = normalized.components(separatedBy: "\n")
        if rawLines.last == "" {
            rawLines.removeLast()
        }

        var blocks: [Block] = []
        var current = Block(kind: .preamble, lines: [])

        for line in rawLines {
            if let (keyword, _) = parseDirective(line), keyword == "host" || keyword == "match" {
                if !current.lines.isEmpty {
                    blocks.append(current)
                }
                current = Block(kind: keyword == "host" ? .host : .match, lines: [line])
            } else {
                current.lines.append(line)
            }
        }

        if !current.lines.isEmpty {
            blocks.append(current)
        }
        return blocks
    }

    private static func makeHostBlock(for entry: SSHConfigEntry, indent: String) -> Block {
        var lines = ["Host \(entry.alias)"]
        lines.append("\(indent)HostName \(entry.hostName)")
        if entry.port != 22 {
            lines.append("\(indent)Port \(entry.port)")
        }
        if !entry.user.isEmpty {
            lines.append("\(indent)User \(entry.user)")
        }
        if !entry.identityFile.isEmpty {
            lines.append("\(indent)IdentityFile \(formatDirectiveValue(entry.identityFile))")
        }
        return Block(kind: .host, lines: lines)
    }

    private static func preferredIndent(in blocks: [Block]) -> String {
        for block in blocks where block.kind == .host {
            for line in block.lines.dropFirst() where parseDirective(line) != nil {
                let leading = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                if !leading.isEmpty { return leading }
            }
        }
        return "  "
    }

    private static func renderBlocks(_ blocks: [Block], trailingNewline: Bool) -> String {
        guard !blocks.isEmpty else { return "" }
        var renderedLines: [String] = []
        for (index, block) in blocks.enumerated() {
            if index > 0 {
                let prevLast = renderedLines.last?.trimmingCharacters(in: .whitespaces) ?? ""
                let nextFirst = block.lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
                if !prevLast.isEmpty && !nextFirst.isEmpty {
                    renderedLines.append("")
                }
            }
            renderedLines.append(contentsOf: block.lines)
        }
        var output = renderedLines.joined(separator: "\n")
        if trailingNewline && !output.isEmpty && !output.hasSuffix("\n") {
            output.append("\n")
        }
        return output
    }

    // MARK: - File Writing (Atomic + Permissions)

    private func writeAtomically(_ text: String) throws {
        let fm = FileManager.default
        let dirURL = url.deletingLastPathComponent()
        try fm.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)

        let data = Data(text.utf8)
        let tempURL = dirURL.appendingPathComponent(".config.tmp.\(UUID().uuidString)")
        try data.write(to: tempURL, options: [])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        _ = try fm.replaceItemAt(url, withItemAt: tempURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Directive Parsing Helpers

    private static func parseDirective(_ rawLine: String) -> (keyword: String, value: String)? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        let stripped = stripTrailingComment(trimmed)

        let parts: [Substring]
        if let eqIndex = stripped.firstIndex(of: "="),
           let wsIndex = stripped.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            if eqIndex < wsIndex {
                parts = [stripped[..<eqIndex], stripped[stripped.index(after: eqIndex)...]]
            } else {
                parts = stripped.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            }
        } else if let eqIndex = stripped.firstIndex(of: "=") {
            parts = [stripped[..<eqIndex], stripped[stripped.index(after: eqIndex)...]]
        } else {
            parts = stripped.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        }

        guard parts.count == 2 else { return nil }
        let keyword = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        let value = parts[1].trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return nil }
        return (keyword, value)
    }

    private static func extractOriginalKeyword(_ rawLine: String) -> String? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        let token = trimmed.prefix(while: { $0 != " " && $0 != "\t" && $0 != "=" })
        return token.isEmpty ? nil : String(token)
    }

    private static func extractTrailingComment(from rawLine: String) -> String? {
        var inQuotes = false
        var prevEscape = false
        for idx in rawLine.indices {
            let ch = rawLine[idx]
            if prevEscape {
                prevEscape = false
                continue
            }
            if ch == "\\" {
                prevEscape = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if ch == "#" && !inQuotes {
                return String(rawLine[idx...])
            }
        }
        return nil
    }

    private static func stripTrailingComment(_ raw: String) -> String {
        var inQuotes = false
        var prevEscape = false
        for idx in raw.indices {
            let ch = raw[idx]
            if prevEscape {
                prevEscape = false
                continue
            }
            if ch == "\\" {
                prevEscape = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if ch == "#" && !inQuotes {
                return String(raw[..<idx]).trimmingCharacters(in: .whitespaces)
            }
        }
        return raw
    }

    private static func splitWhitespaceTokens(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
            } else if (ch == " " || ch == "\t") && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func formatDirectiveValue(_ value: String) -> String {
        if value.contains(" ") || value.contains("\t") {
            return "\"\(value)\""
        }
        return value
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func isWildcardPattern(_ token: String) -> Bool {
        token.contains("*") || token.contains("?") || token.hasPrefix("!")
    }

    private static func isWildcardOrWhitespace(_ token: String) -> Bool {
        isWildcardPattern(token) || token.contains(where: { $0.isWhitespace })
    }

    private static func expandIncludePattern(_ pattern: String, relativeTo baseDir: URL) -> [URL] {
        var expanded = pattern
        let homePath = NSHomeDirectory()
        if expanded.hasPrefix("~/") {
            expanded = homePath + "/" + expanded.dropFirst(2)
        } else if expanded == "~" {
            expanded = homePath
        } else if !expanded.hasPrefix("/") {
            expanded = baseDir.appendingPathComponent(expanded).path
        }

#if canImport(Darwin)
        var g = glob_t()
        defer { globfree(&g) }
        guard glob(expanded, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_pathc)).compactMap { idx in
            guard let ptr = g.gl_pathv[idx] else { return nil }
            return URL(fileURLWithPath: String(cString: ptr))
        }
#else
        let dirPath = (expanded as NSString).deletingLastPathComponent
        let filePattern = (expanded as NSString).lastPathComponent
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
            return []
        }

        return entries
            .filter { fnmatch(filePattern, $0, 0) == 0 }
            .sorted()
            .map { URL(fileURLWithPath: dirPath).appendingPathComponent($0) }
#endif
    }
}
