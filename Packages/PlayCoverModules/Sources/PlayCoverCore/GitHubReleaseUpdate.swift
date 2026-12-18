import Foundation

public struct GitHubReleaseInfo: Codable, Equatable, Sendable {
    public let tagName: String
    public let version: String
    public let title: String
    public let body: String
    public let htmlURL: URL
    public let dmgDownloadURL: URL?
    public let publishedAt: Date?
    public let isPrerelease: Bool
    public let isDraft: Bool

    public init(
        tagName: String,
        version: String,
        title: String,
        body: String,
        htmlURL: URL,
        dmgDownloadURL: URL?,
        publishedAt: Date?,
        isPrerelease: Bool,
        isDraft: Bool
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.body = body
        self.htmlURL = htmlURL
        self.dmgDownloadURL = dmgDownloadURL
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease
        self.isDraft = isDraft
    }
}

public enum MacOverReleaseChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case stable
    case prerelease

    public var id: String { rawValue }

    public var sparkleAllowedChannels: Set<String> {
        switch self {
        case .stable:
            return []
        case .prerelease:
            return ["prerelease"]
        }
    }

    public static func defaultChannel(forVersion version: String) -> MacOverReleaseChannel {
        MacOverVersionComparator.isPrerelease(version) ? .prerelease : .stable
    }
}

public enum MacOverVersionComparator {
    private enum PrereleaseSegment: Equatable {
        case number(Int)
        case text(String)
    }

    public static func normalizeVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        if let suffixIdx = trimmed.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            trimmed = String(trimmed[..<suffixIdx])
        }
        return trimmed
    }

    public static func normalizeFullVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        if let buildIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<buildIdx])
        }
        return trimmed
    }

    public static func isPrerelease(_ raw: String) -> Bool {
        let full = normalizeFullVersion(raw)
        guard let dashIdx = full.firstIndex(of: "-") else {
            return false
        }
        return !full[full.index(after: dashIdx)...].isEmpty
    }

    public static func isValidVersion(_ candidate: String) -> Bool {
        parseNumericComponents(candidate) != nil
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let lhsCore = parseNumericComponents(lhs),
              let rhsCore = parseNumericComponents(rhs) else {
            return nil
        }
        let maxCount = max(lhsCore.count, rhsCore.count)
        for idx in 0..<maxCount {
            let lVal = idx < lhsCore.count ? lhsCore[idx] : 0
            let rVal = idx < rhsCore.count ? rhsCore[idx] : 0
            if lVal != rVal {
                return lVal < rVal ? .orderedAscending : .orderedDescending
            }
        }
        return comparePrerelease(extractPrerelease(lhs), extractPrerelease(rhs))
    }

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(candidate, current) == .orderedDescending
    }

    private static func extractPrerelease(_ raw: String) -> String? {
        let full = normalizeFullVersion(raw)
        guard let dashIdx = full.firstIndex(of: "-") else { return nil }
        let suffix = String(full[full.index(after: dashIdx)...])
        return suffix.isEmpty ? nil : suffix
    }

    private static func comparePrerelease(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedDescending
        case (.some, nil):
            return .orderedAscending
        case let (.some(lhsTag), .some(rhsTag)):
            let lhsSegments = tokenizePrerelease(lhsTag)
            let rhsSegments = tokenizePrerelease(rhsTag)
            let minLen = min(lhsSegments.count, rhsSegments.count)
            for idx in 0..<minLen {
                let cmp = compareSegment(lhsSegments[idx], rhsSegments[idx])
                if cmp != .orderedSame {
                    return cmp
                }
            }
            if lhsSegments.count == rhsSegments.count {
                return .orderedSame
            }
            return lhsSegments.count < rhsSegments.count ? .orderedAscending : .orderedDescending
        }
    }

    private static func tokenizePrerelease(_ prerelease: String) -> [PrereleaseSegment] {
        var result: [PrereleaseSegment] = []
        for dotPart in prerelease.split(whereSeparator: { $0 == "." || $0 == "-" }) {
            var idx = dotPart.startIndex
            while idx < dotPart.endIndex {
                let isDigits = dotPart[idx].isNumber
                var end = dotPart.index(after: idx)
                while end < dotPart.endIndex && dotPart[end].isNumber == isDigits {
                    end = dotPart.index(after: end)
                }
                let slice = String(dotPart[idx..<end])
                if isDigits, let num = Int(slice) {
                    result.append(.number(num))
                } else {
                    result.append(.text(slice.lowercased()))
                }
                idx = end
            }
        }
        return result
    }

    private static func compareSegment(_ lhs: PrereleaseSegment, _ rhs: PrereleaseSegment) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (.number(a), .number(b)):
            if a == b { return .orderedSame }
            return a < b ? .orderedAscending : .orderedDescending
        case (.number, .text):
            return .orderedAscending
        case (.text, .number):
            return .orderedDescending
        case let (.text(a), .text(b)):
            if a == b { return .orderedSame }
            return a < b ? .orderedAscending : .orderedDescending
        }
    }

    private static func parseNumericComponents(_ raw: String) -> [Int]? {
        let normalized = normalizeVersion(raw)
        guard !normalized.isEmpty else { return nil }
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var values: [Int] = []
        values.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let number = Int(part) else {
                return nil
            }
            values.append(number)
        }
        return values
    }
}

private struct GitHubRawAsset: Decodable {
    let name: String
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}

private struct GitHubRawRelease: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let draft: Bool?
    let prerelease: Bool?
    let publishedAt: String?
    let assets: [GitHubRawAsset]?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case publishedAt = "published_at"
        case assets
    }
}

public enum GitHubReleaseNotesBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletItem(indent: Int, text: String)
    case orderedItem(indent: Int, ordinal: String, text: String)
    case codeBlock(language: String?, code: String)
    case blockquote(String)
    case divider
}

public enum GitHubReleaseUpdateParser {
    public static let latestReleaseAPIURLString =
        "https://api.github.com/repos/MakeDieOrz/MacOver/releases/latest"
    public static let allReleasesAPIURLString =
        "https://api.github.com/repos/MakeDieOrz/MacOver/releases?per_page=30"

    public static let repositoryWebBaseURL =
        URL(string: "https://github.com/MakeDieOrz/MacOver")

    public static var latestReleaseAPIURL: URL? {
        URL(string: latestReleaseAPIURLString)
    }

    public static var allReleasesAPIURL: URL? {
        URL(string: allReleasesAPIURLString)
    }

    private struct FenceState {
        let character: Character
        let length: Int
    }

    private static let trailingStripHeadingPrefixes: [String] = [
        "installation & verification",
        "install & checksum verification",
        "install & verification",
        "installation",
        "インストールと検証",
        "安装与校验",
        "安装说明",
        "full changelog",
        "license",
        "许可证",
        "ライセンス"
    ]

    public static func parseLatestRelease(from data: Data) throws -> GitHubReleaseInfo? {
        let raw = try JSONDecoder().decode(GitHubRawRelease.self, from: data)
        return parseRawRelease(raw, allowPrerelease: false)
    }

    public static func parseReleases(
        from data: Data,
        channel: MacOverReleaseChannel
    ) throws -> [GitHubReleaseInfo] {
        let rawList = try JSONDecoder().decode([GitHubRawRelease].self, from: data)
        let allowPre = (channel == .prerelease)
        let parsed = rawList.compactMap { parseRawRelease($0, allowPrerelease: allowPre) }
        return parsed.sorted { lhs, rhs in
            if let cmp = MacOverVersionComparator.compare(lhs.version, rhs.version), cmp != .orderedSame {
                return cmp == .orderedDescending
            }
            let lDate = lhs.publishedAt ?? .distantPast
            let rDate = rhs.publishedAt ?? .distantPast
            return lDate > rDate
        }
    }

    public static func selectBestUpdate(
        from releases: [GitHubReleaseInfo],
        channel: MacOverReleaseChannel,
        currentVersion: String
    ) -> GitHubReleaseInfo? {
        let eligible = releases.filter { !$0.isDraft && (channel == .prerelease || !$0.isPrerelease) }
        guard let highest = eligible.max(by: { lhs, rhs in
            let cmp = MacOverVersionComparator.compare(lhs.version, rhs.version)
            if let cmp, cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return (lhs.publishedAt ?? .distantPast) < (rhs.publishedAt ?? .distantPast)
        }) else {
            return nil
        }
        return MacOverVersionComparator.isNewer(highest.version, than: currentVersion) ? highest : nil
    }

    private static func parseRawRelease(
        _ raw: GitHubRawRelease,
        allowPrerelease: Bool
    ) -> GitHubReleaseInfo? {
        let normalizedVersion = MacOverVersionComparator.normalizeFullVersion(raw.tagName)
        guard !normalizedVersion.isEmpty, MacOverVersionComparator.isValidVersion(normalizedVersion) else {
            return nil
        }
        let isDraft = raw.draft ?? false
        let isPrerelease = (raw.prerelease ?? false) || MacOverVersionComparator.isPrerelease(normalizedVersion)
        if isDraft || (isPrerelease && !allowPrerelease) {
            return nil
        }
        guard let htmlURL = URL(string: raw.htmlURL),
              htmlURL.scheme?.lowercased() == "https" else {
            return nil
        }

        let dmgURL = (raw.assets ?? []).compactMap { asset -> URL? in
            guard asset.name.lowercased().hasSuffix(".dmg"),
                  let url = URL(string: asset.browserDownloadURL),
                  url.scheme?.lowercased() == "https" else {
                return nil
            }
            return url
        }.first

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackFormatter = ISO8601DateFormatter()
        let publishedDate = raw.publishedAt.flatMap {
            isoFormatter.date(from: $0) ?? fallbackFormatter.date(from: $0)
        }

        let title = (raw.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? raw.tagName

        return GitHubReleaseInfo(
            tagName: raw.tagName,
            version: normalizedVersion,
            title: title,
            body: raw.body ?? "",
            htmlURL: htmlURL,
            dmgDownloadURL: dmgURL,
            publishedAt: publishedDate,
            isPrerelease: isPrerelease,
            isDraft: isDraft
        )
    }

    public static func hasValidSemver(_ version: String) -> Bool {
        MacOverVersionComparator.isValidVersion(version)
    }

    public static func localizedNotesSummary(
        from body: String,
        localeIdentifier: String = Locale.preferredLanguages.first ?? Locale.current.identifier
    ) -> String {
        let normalized = normalizeNewlines(body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        let sections = splitSectionsOutsideCodeFences(normalized)
        guard !sections.isEmpty else { return "" }

        let lowerLocale = localeIdentifier.lowercased()
        let selected: String
        if lowerLocale.hasPrefix("zh") {
            let prefersTraditional = !lowerLocale.contains("hans") && (
                lowerLocale.contains("hant")
                    || lowerLocale.contains("_tw") || lowerLocale.contains("-tw")
                    || lowerLocale.contains("_hk") || lowerLocale.contains("-hk")
                    || lowerLocale.contains("_mo") || lowerLocale.contains("-mo")
            )
            if prefersTraditional,
               let hantSection = sections.first(where: { sectionHasHeading($0, matchingAny: ["繁體中文", "繁体中文"]) }) {
                selected = hantSection
            } else if let zhSection = sections.first(where: { sectionHasHeading($0, matchingAny: ["简体中文"]) }) {
                selected = zhSection
            } else if let anyChinese = sections.first(where: { sectionHasHeading($0, matchingAny: ["中文"]) }) {
                selected = anyChinese
            } else {
                let firstNonEmpty = sections.first {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                selected = firstNonEmpty ?? normalized
            }
        } else if lowerLocale.hasPrefix("ja"),
                  let jaSection = sections.first(where: { sectionHasHeading($0, matchingAny: ["日本語"]) }) {
            selected = jaSection
        } else {
            let firstNonEmpty = sections.first {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            selected = firstNonEmpty ?? normalized
        }

        let stripped = stripTrailingReleaseSections(selected)
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let maxChars = 4000
        return truncateSafelyAtLineBoundary(trimmed, maxChars: maxChars)
    }

    public static func parseMarkdownBlocks(from markdown: String) -> [GitHubReleaseNotesBlock] {
        let lines = normalizeNewlines(markdown).components(separatedBy: "\n")
        var blocks: [GitHubReleaseNotesBlock] = []
        var idx = 0

        func collectParagraph(initial: String) -> String {
            var parts = [initial]
            idx += 1
            while idx < lines.count {
                let nextRaw = lines[idx]
                let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty || startsDistinctBlock(nextRaw, trimmed: nextTrimmed) { break }
                parts.append(nextTrimmed)
                idx += 1
            }
            return parts.joined(separator: " ")
        }

        while idx < lines.count {
            let rawLine = lines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { idx += 1; continue }

            if let fence = parseFenceOpening(trimmed) {
                var codeLines: [String] = []
                idx += 1
                while idx < lines.count {
                    let candidate = lines[idx]
                    idx += 1
                    if isClosingFence(candidate.trimmingCharacters(in: .whitespaces), matching: fence.fence) { break }
                    codeLines.append(candidate)
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
            } else if isHorizontalRuleLine(trimmed) {
                blocks.append(.divider); idx += 1
            } else if let heading = parseATXHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.title)); idx += 1
            } else if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while idx < lines.count {
                    let qTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard qTrimmed.hasPrefix(">") else { break }
                    let rest = qTrimmed.dropFirst()
                    quoteLines.append(String(rest.first == " " ? rest.dropFirst() : rest))
                    idx += 1
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
            } else if let bullet = parseBulletItemLine(rawLine) {
                blocks.append(.bulletItem(indent: bullet.indent, text: collectParagraph(initial: bullet.text)))
            } else if let ordered = parseOrderedItemLine(rawLine) {
                blocks.append(.orderedItem(
                    indent: ordered.indent, ordinal: ordered.ordinal, text: collectParagraph(initial: ordered.text)
                ))
            } else {
                blocks.append(.paragraph(collectParagraph(initial: trimmed)))
            }
        }
        return blocks
    }

    private final class InlineRenderContext {
        let chars: [Character]
        let releaseTag: String?
        let repositoryWebBaseURL: URL?
        let lastCloseBracket: Int
        let lastCloseParen: Int
        var noMatchFloor: [String: Int] = [:]

        init(chars: [Character], releaseTag: String?, repositoryWebBaseURL: URL?) {
            self.chars = chars
            self.releaseTag = releaseTag
            self.repositoryWebBaseURL = repositoryWebBaseURL
            self.lastCloseBracket = chars.lastIndex(of: "]") ?? -1
            self.lastCloseParen = chars.lastIndex(of: ")") ?? -1
        }
    }

    public static func renderInlineMarkdown(
        _ text: String,
        releaseTag: String? = nil,
        repositoryWebBaseURL: URL? = GitHubReleaseUpdateParser.repositoryWebBaseURL
    ) -> AttributedString {
        guard !text.isEmpty else { return AttributedString("") }
        let context = InlineRenderContext(
            chars: Array(text), releaseTag: releaseTag, repositoryWebBaseURL: repositoryWebBaseURL
        )
        var result = AttributedString()
        appendInlineRange(context: context, range: 0..<context.chars.count, intent: [], link: nil, into: &result)
        return result
    }

    // MARK: - Section Extraction & Safe Truncation

    private static func normalizeNewlines(_ input: String) -> String {
        input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func splitSectionsOutsideCodeFences(_ text: String) -> [String] {
        var sections: [String] = []
        var current: [String] = []
        var activeFence: FenceState?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) { activeFence = nil }
            } else if let opening = parseFenceOpening(trimmed) {
                activeFence = opening.fence
            } else if isHorizontalRuleLine(trimmed) {
                sections.append(current.joined(separator: "\n"))
                current.removeAll(keepingCapacity: true)
                continue
            }
            current.append(line)
        }
        sections.append(current.joined(separator: "\n"))
        return sections
    }

    private static func firstHeadingLineIndex(
        in lines: [String], maxLevel: Int, matching: (String) -> Bool
    ) -> Int? {
        var activeFence: FenceState?
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) { activeFence = nil }
                continue
            }
            if let opening = parseFenceOpening(trimmed) { activeFence = opening.fence; continue }
            if let heading = parseATXHeading(trimmed), heading.level <= maxLevel, matching(heading.title) {
                return index
            }
        }
        return nil
    }

    private static func sectionHasHeading(_ section: String, matchingAny keywords: [String]) -> Bool {
        firstHeadingLineIndex(in: section.components(separatedBy: "\n"), maxLevel: 3) { title in
            keywords.contains { title.contains($0) }
        } != nil
    }

    private static func stripTrailingReleaseSections(_ section: String) -> String {
        let lines = section.components(separatedBy: "\n")
        if let cutoff = firstHeadingLineIndex(in: lines, maxLevel: 4, matching: { title in
            let lower = title.lowercased()
            return trailingStripHeadingPrefixes.contains { lower.hasPrefix($0) }
        }) {
            return lines[..<cutoff].joined(separator: "\n")
        }
        return section
    }

    private static func truncateSafelyAtLineBoundary(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        var kept: [String] = []
        var totalChars = 0
        var activeFence: FenceState?
        var fenceOpenIdx: Int?
        for line in text.components(separatedBy: "\n") {
            let addition = kept.isEmpty ? line.count : line.count + 1
            if totalChars + addition > maxChars { break }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) { activeFence = nil; fenceOpenIdx = nil }
            } else if let opening = parseFenceOpening(trimmed) {
                activeFence = opening.fence; fenceOpenIdx = kept.count
            }
            kept.append(line)
            totalChars += addition
        }
        if let fenceOpenIdx, let openFence = activeFence {
            if fenceOpenIdx > 0 {
                kept = Array(kept[..<fenceOpenIdx])
            } else {
                kept.append(String(repeating: String(openFence.character), count: openFence.length))
            }
        }
        let joined = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.isEmpty {
            let endIdx = text.index(text.startIndex, offsetBy: min(maxChars, text.count))
            return String(text[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "\n..."
        }
        return joined + "\n..."
    }

    // MARK: - Block Helpers

    private static func parseFenceOpening(_ trimmedLine: String) -> (fence: FenceState, language: String?)? {
        guard let first = trimmedLine.first, first == "`" || first == "~" else { return nil }
        let count = trimmedLine.prefix { $0 == first }.count
        guard count >= 3 else { return nil }
        let info = String(trimmedLine.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") { return nil }
        return (FenceState(character: first, length: count), info.isEmpty ? nil : info)
    }

    private static func isClosingFence(_ trimmedLine: String, matching fence: FenceState) -> Bool {
        !trimmedLine.isEmpty && trimmedLine.count >= fence.length && trimmedLine.allSatisfy { $0 == fence.character }
    }

    private static func isHorizontalRuleLine(_ trimmedLine: String) -> Bool {
        let compact = trimmedLine.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let marker = compact.first,
              marker == "-" || marker == "*" || marker == "_" else { return false }
        return compact.allSatisfy { $0 == marker }
    }

    private static func parseATXHeading(_ trimmedLine: String) -> (level: Int, title: String)? {
        guard trimmedLine.hasPrefix("#") else { return nil }
        let level = trimmedLine.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let afterHashes = trimmedLine.dropFirst(level)
        guard let sep = afterHashes.first, sep == " " || sep == "\t" else { return nil }
        var title = String(afterHashes.dropFirst()).trimmingCharacters(in: .whitespaces)
        var stripped = title
        while stripped.hasSuffix("#") { stripped.removeLast() }
        if stripped.count < title.count,
           stripped.isEmpty || stripped.hasSuffix(" ") || stripped.hasSuffix("\t") {
            title = stripped.trimmingCharacters(in: .whitespaces)
        }
        return (level, title)
    }

    private static func leadingIndentWidth(_ rawLine: String) -> (spaces: Int, contentStart: String.Index) {
        var spaces = 0
        var idx = rawLine.startIndex
        while idx < rawLine.endIndex {
            let ch = rawLine[idx]
            if ch == " " { spaces += 1 } else if ch == "\t" { spaces += 2 } else { break }
            idx = rawLine.index(after: idx)
        }
        return (spaces, idx)
    }

    private static func parseBulletItemLine(_ rawLine: String) -> (indent: Int, text: String)? {
        if isHorizontalRuleLine(rawLine.trimmingCharacters(in: .whitespaces)) { return nil }
        let (spaces, startIdx) = leadingIndentWidth(rawLine)
        let rest = rawLine[startIdx...]
        guard let marker = rest.first, marker == "*" || marker == "-" || marker == "+",
              let sep = rest.dropFirst().first, sep == " " || sep == "\t" else { return nil }
        return (spaces / 2, String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces))
    }

    private static func parseOrderedItemLine(_ rawLine: String) -> (indent: Int, ordinal: String, text: String)? {
        let (spaces, startIdx) = leadingIndentWidth(rawLine)
        let rest = rawLine[startIdx...]
        let digits = rest.prefix(9).prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.endIndex < rest.endIndex else { return nil }
        let delimiter = rest[digits.endIndex]
        let afterDelim = rest.index(after: digits.endIndex)
        guard delimiter == "." || delimiter == ")", afterDelim < rest.endIndex,
              rest[afterDelim] == " " || rest[afterDelim] == "\t" else { return nil }
        let text = String(rest[rest.index(after: afterDelim)...]).trimmingCharacters(in: .whitespaces)
        return (spaces / 2, String(digits), text)
    }

    private static func startsDistinctBlock(_ rawLine: String, trimmed: String) -> Bool {
        parseFenceOpening(trimmed) != nil || isHorizontalRuleLine(trimmed) || parseATXHeading(trimmed) != nil
            || trimmed.hasPrefix(">") || parseBulletItemLine(rawLine) != nil || parseOrderedItemLine(rawLine) != nil
    }

    // MARK: - Inline Markdown Parser

    private static func isEscapableMarkdownChar(_ ch: Character) -> Bool {
        "\\`*_ {}[]()#+-.!~>".contains(ch) && ch != " "
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    private static func appendSegment(
        _ str: String, intent: InlinePresentationIntent, link: URL?, into output: inout AttributedString
    ) {
        guard !str.isEmpty else { return }
        var segment = AttributedString(str)
        if !intent.isEmpty { segment.inlinePresentationIntent = intent }
        if let link { segment.link = link }
        output.append(segment)
    }

    private static func appendInlineRange(
        context: InlineRenderContext,
        range: Range<Int>,
        intent: InlinePresentationIntent,
        link: URL?,
        into output: inout AttributedString
    ) {
        let chars = context.chars
        let start = range.lowerBound
        let end = range.upperBound
        var i = start
        var plainBuffer = ""

        func flushPlain() {
            if !plainBuffer.isEmpty {
                appendSegment(plainBuffer, intent: intent, link: link, into: &output)
                plainBuffer.removeAll(keepingCapacity: true)
            }
        }

        let delimiterRules: [(ch: Character, dbl: Bool, wordBoundary: Bool, add: InlinePresentationIntent)] = [
            ("~", true, false, .strikethrough),
            ("*", true, false, .stronglyEmphasized),
            ("_", true, true, .stronglyEmphasized),
            ("*", false, false, .emphasized),
            ("_", false, true, .emphasized)
        ]

        while i < end {
            let ch = chars[i]

            if ch == "\\", i + 1 < end, isEscapableMarkdownChar(chars[i + 1]) {
                plainBuffer.append(chars[i + 1])
                i += 2
                continue
            }

            if ch == "`" {
                if let match = matchCodeSpan(context: context, start: i, end: end) {
                    flushPlain()
                    appendSegment(match.content, intent: intent.union(.code), link: link, into: &output)
                    i = match.nextIndex
                } else {
                    while i < end && chars[i] == "`" { plainBuffer.append("`"); i += 1 }
                }
                continue
            }

            let isImage = ch == "!" && i + 1 < end && chars[i + 1] == "["
            if isImage || ch == "[",
               let parsed = matchMarkdownLink(context: context, start: isImage ? i + 1 : i, end: end) {
                flushPlain()
                let resolvedURL = link ?? resolveSafeLinkURL(
                    parsed.target, releaseTag: context.releaseTag, repositoryWebBaseURL: context.repositoryWebBaseURL
                )
                if parsed.labelStart < parsed.labelEnd {
                    appendInlineRange(
                        context: context, range: parsed.labelStart..<parsed.labelEnd,
                        intent: intent, link: resolvedURL, into: &output
                    )
                } else if isImage, resolvedURL != nil {
                    appendSegment("Image", intent: intent, link: resolvedURL, into: &output)
                }
                i = parsed.nextIndex
                continue
            }

            var matchedDelimiter = false
            for rule in delimiterRules where ch == rule.ch {
                let nextIsSame = i + 1 < end && chars[i + 1] == rule.ch
                guard rule.dbl ? nextIsSame : !nextIsSame else { continue }
                let delimWidth = rule.dbl ? 2 : 1
                let boundaryOK = !rule.wordBoundary || i == start || !isASCIIWordChar(chars[i - 1])
                if boundaryOK, let close = findClosingDelimiter(
                    context: context, range: (i + delimWidth)..<end,
                    delimiter: rule.ch, isDouble: rule.dbl, requireWordBoundary: rule.wordBoundary
                ) {
                    flushPlain()
                    appendInlineRange(
                        context: context, range: (i + delimWidth)..<close,
                        intent: intent.union(rule.add), link: link, into: &output
                    )
                    i = close + delimWidth
                    matchedDelimiter = true
                    break
                }
            }
            if matchedDelimiter { continue }

            if link == nil, ch == "h",
               i == start || (!isASCIIWordChar(chars[i - 1]) && chars[i - 1] != "`"),
               let autolink = matchBareAutolink(chars: chars, start: i, end: end) {
                flushPlain()
                appendSegment(autolink.text, intent: intent, link: autolink.url, into: &output)
                i = autolink.nextIndex
                continue
            }

            plainBuffer.append(ch)
            i += 1
        }
        flushPlain()
    }

    private static func matchCodeSpan(
        context: InlineRenderContext, start: Int, end: Int
    ) -> (content: String, nextIndex: Int)? {
        let chars = context.chars
        var idx = start
        while idx < end && chars[idx] == "`" { idx += 1 }
        let openCount = idx - start
        guard openCount > 0 else { return nil }

        let memoKey = "bt_\(openCount)_\(end)"
        if let floor = context.noMatchFloor[memoKey], start >= floor { return nil }

        var scan = idx
        while scan < end {
            if chars[scan] == "`" {
                var closeEnd = scan
                while closeEnd < end && chars[closeEnd] == "`" { closeEnd += 1 }
                if closeEnd - scan == openCount {
                    var content = String(chars[idx..<scan]).replacingOccurrences(of: "\n", with: " ")
                    if content.count >= 2, content.first == " ", content.last == " ",
                       content.contains(where: { $0 != " " }) {
                        content.removeFirst()
                        content.removeLast()
                    }
                    return (content, closeEnd)
                }
                scan = closeEnd
            } else {
                scan += 1
            }
        }
        context.noMatchFloor[memoKey] = min(start, context.noMatchFloor[memoKey] ?? Int.max)
        return nil
    }

    private static func findClosingDelimiter(
        context: InlineRenderContext,
        range: Range<Int>,
        delimiter: Character,
        isDouble: Bool,
        requireWordBoundary: Bool
    ) -> Int? {
        let (start, end) = (range.lowerBound, range.upperBound)
        let chars = context.chars
        let limit = isDouble ? end - 1 : end
        guard start < limit, !chars[start].isWhitespace else { return nil }
        let memoKey = "\(isDouble ? "dbl" : "sgl")_\(delimiter)_\(requireWordBoundary ? 1 : 0)_\(end)"
        if let floor = context.noMatchFloor[memoKey], start >= floor { return nil }

        var idx = start
        var sawUnmatchedSingle = false
        var skippedInner = false
        while idx < limit {
            if chars[idx] == "\\", idx + 1 < end, isEscapableMarkdownChar(chars[idx + 1]) {
                idx += 2
                continue
            }
            if chars[idx] == "`", let span = matchCodeSpan(context: context, start: idx, end: end) {
                skippedInner = true; idx = span.nextIndex; continue
            }
            if chars[idx] == "[", let parsedLink = matchMarkdownLink(context: context, start: idx, end: end) {
                skippedInner = true; idx = parsedLink.nextIndex; continue
            }
            if chars[idx] == delimiter {
                let hasPair = idx + 1 < end && chars[idx + 1] == delimiter
                if isDouble {
                    if hasPair {
                        let isTripleOrLonger = idx + 2 < end && chars[idx + 2] == delimiter
                        if isTripleOrLonger && sawUnmatchedSingle {
                            idx += 1; sawUnmatchedSingle = false; continue
                        }
                        let boundaryOK = !requireWordBoundary || idx + 2 == end || !isASCIIWordChar(chars[idx + 2])
                        if idx > start && !chars[idx - 1].isWhitespace && boundaryOK { return idx }
                        if isTripleOrLonger { idx += 1; continue }
                    } else {
                        sawUnmatchedSingle.toggle()
                    }
                } else if hasPair {
                    if let innerClose = findClosingDelimiter(
                        context: context, range: (idx + 2)..<end,
                        delimiter: delimiter, isDouble: true, requireWordBoundary: requireWordBoundary
                    ) {
                        skippedInner = true; idx = innerClose + 2; continue
                    }
                    idx += 2; continue
                } else {
                    let boundaryOK = !requireWordBoundary || idx + 1 == end || !isASCIIWordChar(chars[idx + 1])
                    if idx > start && !chars[idx - 1].isWhitespace && boundaryOK { return idx }
                }
            }
            idx += 1
        }
        if !skippedInner {
            context.noMatchFloor[memoKey] = min(start, context.noMatchFloor[memoKey] ?? Int.max)
        }
        return nil
    }

    private static func matchMarkdownLink(
        context: InlineRenderContext, start: Int, end: Int
    ) -> (labelStart: Int, labelEnd: Int, target: String, nextIndex: Int)? {
        if start > context.lastCloseBracket || start > context.lastCloseParen { return nil }
        let chars = context.chars

        func scanBalanced(from pos: Int, open: Character, close: Character, allowCodeSpan: Bool) -> Int? {
            var idx = pos
            var depth = 1
            while idx < end {
                if chars[idx] == "\\", idx + 1 < end, isEscapableMarkdownChar(chars[idx + 1]) { idx += 2; continue }
                if allowCodeSpan, chars[idx] == "`", let span = matchCodeSpan(context: context, start: idx, end: end) {
                    idx = span.nextIndex; continue
                }
                if chars[idx] == open { depth += 1 } else if chars[idx] == close {
                    depth -= 1; if depth == 0 { return idx }
                }
                idx += 1
            }
            return nil
        }

        guard let closeBracket = scanBalanced(from: start + 1, open: "[", close: "]", allowCodeSpan: true),
              closeBracket > start + 1, closeBracket + 1 < end, chars[closeBracket + 1] == "(",
              let endParen = scanBalanced(from: closeBracket + 2, open: "(", close: ")", allowCodeSpan: false) else {
            return nil
        }
        var rawTarget = String(chars[(closeBracket + 2)..<endParen]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTarget.isEmpty else { return nil }
        if rawTarget.hasPrefix("<"), let angleEnd = rawTarget.firstIndex(of: ">") {
            rawTarget = String(rawTarget[rawTarget.index(after: rawTarget.startIndex)..<angleEnd])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let spaceIdx = rawTarget.firstIndex(where: \.isWhitespace) {
            let rem = rawTarget[spaceIdx...].trimmingCharacters(in: .whitespaces)
            guard rem.hasPrefix("\"") || rem.hasPrefix("'") else { return nil }
            rawTarget = String(rawTarget[..<spaceIdx])
        }
        var unescaped = ""
        let targetChars = Array(rawTarget)
        var tIdx = 0
        while tIdx < targetChars.count {
            if targetChars[tIdx] == "\\", tIdx + 1 < targetChars.count, isEscapableMarkdownChar(targetChars[tIdx + 1]) {
                unescaped.append(targetChars[tIdx + 1]); tIdx += 2
            } else {
                unescaped.append(targetChars[tIdx]); tIdx += 1
            }
        }
        guard !unescaped.isEmpty, !unescaped.contains(where: \.isWhitespace) else { return nil }
        return (start + 1, closeBracket, unescaped, endParen + 1)
    }

    private static func matchBareAutolink(
        chars: [Character], start: Int, end: Int
    ) -> (text: String, url: URL, nextIndex: Int)? {
        guard end - start >= 8 else { return nil }
        let prefix = String(chars[start..<min(end, start + 8)])
        guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://") else { return nil }
        var urlEnd = start
        while urlEnd < end {
            let ch = chars[urlEnd]
            if !ch.isASCII || ch.isWhitespace || "<>\"'".contains(ch) { break }
            urlEnd += 1
        }
        var candidate = Array(chars[start..<urlEnd])
        while let last = candidate.last {
            if ".,;:!?".contains(last) {
                candidate.removeLast(); urlEnd -= 1; continue
            }
            if last == ")" || last == "]" {
                let opener: Character = (last == ")") ? "(" : "["
                if candidate.count(where: { $0 == last }) > candidate.count(where: { $0 == opener }) {
                    candidate.removeLast(); urlEnd -= 1; continue
                }
            }
            break
        }
        let raw = String(candidate)
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return (raw, url, urlEnd)
    }

    private static func resolveSafeLinkURL(
        _ rawTarget: String, releaseTag: String?, repositoryWebBaseURL: URL?
    ) -> URL? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let schemePrefix = trimmed[..<colonIndex]
            let isRFC3986 = schemePrefix.first.map { $0.isASCII && $0.isLetter } == true
                && schemePrefix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }
            if isRFC3986 {
                guard let url = URL(string: trimmed),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http" || scheme == "mailto" else { return nil }
                return url
            }
        }
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { return nil }
        guard let baseURL = repositoryWebBaseURL,
              let tag = releaseTag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty, tag != ".", tag != "..", !tag.contains("/") else { return nil }

        var pathPart = trimmed
        var fragmentPart: String?
        if let hashIdx = pathPart.firstIndex(of: "#") {
            fragmentPart = String(pathPart[pathPart.index(after: hashIdx)...])
            pathPart = String(pathPart[..<hashIdx])
        }
        var queryPart: String?
        if let queryIdx = pathPart.firstIndex(of: "?") {
            queryPart = String(pathPart[pathPart.index(after: queryIdx)...])
            pathPart = String(pathPart[..<queryIdx])
        }
        while pathPart.hasPrefix("./") { pathPart = String(pathPart.dropFirst(2)) }
        while pathPart.hasPrefix("/") { pathPart = String(pathPart.dropFirst()) }
        let segments = pathPart.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !pathPart.isEmpty, !segments.isEmpty,
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }

        var resolved = baseURL.appendingPathComponent("blob", isDirectory: true)
            .appendingPathComponent(tag, isDirectory: true)
        for (idx, seg) in segments.enumerated() {
            resolved.appendPathComponent(seg, isDirectory: idx < segments.count - 1)
        }
        guard queryPart != nil || fragmentPart != nil else { return resolved }
        var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false)
        components?.query = queryPart
        components?.fragment = fragmentPart
        return components?.url
    }
}
