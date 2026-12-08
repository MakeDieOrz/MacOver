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
        for dotPart in prerelease.split(separator: ".", omittingEmptySubsequences: true) {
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
        let isDraft = raw.draft ?? false
        let isPrerelease = raw.prerelease ?? false
        if isDraft || (isPrerelease && !allowPrerelease) {
            return nil
        }
        guard let htmlURL = URL(string: raw.htmlURL),
              htmlURL.scheme?.lowercased() == "https" else {
            return nil
        }

        let normalizedVersion = MacOverVersionComparator.normalizeFullVersion(raw.tagName)
        guard !normalizedVersion.isEmpty, MacOverVersionComparator.isValidVersion(normalizedVersion) else {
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
        let normalized = normalizeNewlines(markdown)
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [GitHubReleaseNotesBlock] = []
        var idx = 0

        while idx < lines.count {
            let rawLine = lines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                idx += 1
                continue
            }

            if let fence = parseFenceOpening(trimmed) {
                var codeLines: [String] = []
                idx += 1
                while idx < lines.count {
                    let candidate = lines[idx]
                    if isClosingFence(candidate.trimmingCharacters(in: .whitespaces), matching: fence.fence) {
                        idx += 1
                        break
                    }
                    codeLines.append(candidate)
                    idx += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            if isHorizontalRuleLine(trimmed) {
                blocks.append(.divider)
                idx += 1
                continue
            }

            if let heading = parseATXHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.title))
                idx += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while idx < lines.count {
                    let qTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard qTrimmed.hasPrefix(">") else { break }
                    var content = String(qTrimmed.dropFirst())
                    if content.hasPrefix(" ") {
                        content.removeFirst()
                    }
                    quoteLines.append(content)
                    idx += 1
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
                continue
            }

            if let bullet = parseBulletItemLine(rawLine) {
                var parts = [bullet.text]
                idx += 1
                while idx < lines.count {
                    let nextRaw = lines[idx]
                    let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty || startsDistinctBlock(nextRaw, trimmed: nextTrimmed) {
                        break
                    }
                    parts.append(nextTrimmed)
                    idx += 1
                }
                blocks.append(.bulletItem(indent: bullet.indent, text: parts.joined(separator: " ")))
                continue
            }

            if let ordered = parseOrderedItemLine(rawLine) {
                var parts = [ordered.text]
                idx += 1
                while idx < lines.count {
                    let nextRaw = lines[idx]
                    let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty || startsDistinctBlock(nextRaw, trimmed: nextTrimmed) {
                        break
                    }
                    parts.append(nextTrimmed)
                    idx += 1
                }
                blocks.append(.orderedItem(
                    indent: ordered.indent,
                    ordinal: ordered.ordinal,
                    text: parts.joined(separator: " ")
                ))
                continue
            }

            var paragraphParts: [String] = [trimmed]
            idx += 1
            while idx < lines.count {
                let nextRaw = lines[idx]
                let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty || startsDistinctBlock(nextRaw, trimmed: nextTrimmed) {
                    break
                }
                paragraphParts.append(nextTrimmed)
                idx += 1
            }
            blocks.append(.paragraph(paragraphParts.joined(separator: " ")))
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
            var lastBracket = -1
            var lastParen = -1
            for (idx, ch) in chars.enumerated() {
                if ch == "]" {
                    lastBracket = idx
                } else if ch == ")" {
                    lastParen = idx
                }
            }
            self.lastCloseBracket = lastBracket
            self.lastCloseParen = lastParen
        }
    }

    public static func renderInlineMarkdown(
        _ text: String,
        releaseTag: String? = nil,
        repositoryWebBaseURL: URL? = GitHubReleaseUpdateParser.repositoryWebBaseURL
    ) -> AttributedString {
        guard !text.isEmpty else { return AttributedString("") }
        let context = InlineRenderContext(
            chars: Array(text),
            releaseTag: releaseTag,
            repositoryWebBaseURL: repositoryWebBaseURL
        )
        var result = AttributedString()
        appendInlineRange(
            context: context,
            range: 0..<context.chars.count,
            intent: [],
            link: nil,
            into: &result
        )
        return result
    }

    // MARK: - Section Extraction & Safe Truncation

    private static func normalizeNewlines(_ input: String) -> String {
        input.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func splitSectionsOutsideCodeFences(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var sections: [String] = []
        var current: [String] = []
        var activeFence: FenceState?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) {
                    activeFence = nil
                }
                current.append(line)
                continue
            }

            if let opening = parseFenceOpening(trimmed) {
                activeFence = opening.fence
                current.append(line)
                continue
            }

            if isHorizontalRuleLine(trimmed) {
                sections.append(current.joined(separator: "\n"))
                current.removeAll(keepingCapacity: true)
                continue
            }

            current.append(line)
        }
        sections.append(current.joined(separator: "\n"))
        return sections
    }

    private static func sectionHasHeading(_ section: String, matchingAny keywords: [String]) -> Bool {
        let lines = section.components(separatedBy: "\n")
        var activeFence: FenceState?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) {
                    activeFence = nil
                }
                continue
            }
            if let opening = parseFenceOpening(trimmed) {
                activeFence = opening.fence
                continue
            }
            if let heading = parseATXHeading(trimmed), heading.level <= 3 {
                for keyword in keywords where heading.title.contains(keyword) {
                    return true
                }
            }
        }
        return false
    }

    private static func stripTrailingReleaseSections(_ section: String) -> String {
        let lines = section.components(separatedBy: "\n")
        var activeFence: FenceState?
        var cutoffLineIndex: Int?

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) {
                    activeFence = nil
                }
                continue
            }
            if let opening = parseFenceOpening(trimmed) {
                activeFence = opening.fence
                continue
            }
            if let heading = parseATXHeading(trimmed), heading.level <= 4 {
                let lowerTitle = heading.title.lowercased()
                if trailingStripHeadingPrefixes.contains(where: { lowerTitle.hasPrefix($0) }) {
                    cutoffLineIndex = index
                    break
                }
            }
        }

        if let cutoffLineIndex {
            return lines[..<cutoffLineIndex].joined(separator: "\n")
        }
        return section
    }

    private static func truncateSafelyAtLineBoundary(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let lines = text.components(separatedBy: "\n")
        var kept: [String] = []
        var totalChars = 0
        var activeFence: FenceState?
        var fenceOpenLineIndex: Int?

        for line in lines {
            let addition = kept.isEmpty ? line.count : line.count + 1
            if totalChars + addition > maxChars {
                break
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) {
                    activeFence = nil
                    fenceOpenLineIndex = nil
                }
            } else if let opening = parseFenceOpening(trimmed) {
                activeFence = opening.fence
                fenceOpenLineIndex = kept.count
            }
            kept.append(line)
            totalChars += addition
        }

        if let fenceOpenLineIndex, let openFence = activeFence {
            if fenceOpenLineIndex > 0 {
                kept = Array(kept[..<fenceOpenLineIndex])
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
        var count = 0
        for ch in trimmedLine {
            if ch == first {
                count += 1
            } else {
                break
            }
        }
        guard count >= 3 else { return nil }
        let info = String(trimmedLine.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") {
            return nil
        }
        let lang = info.isEmpty ? nil : info
        return (FenceState(character: first, length: count), lang)
    }

    private static func isClosingFence(_ trimmedLine: String, matching fence: FenceState) -> Bool {
        guard !trimmedLine.isEmpty else { return false }
        var count = 0
        for ch in trimmedLine {
            guard ch == fence.character else { return false }
            count += 1
        }
        return count >= fence.length
    }

    private static func isHorizontalRuleLine(_ trimmedLine: String) -> Bool {
        let compact = trimmedLine.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let marker = compact.first,
              marker == "-" || marker == "*" || marker == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == marker }
    }

    private static func parseATXHeading(_ trimmedLine: String) -> (level: Int, title: String)? {
        guard trimmedLine.hasPrefix("#") else { return nil }
        var level = 0
        for ch in trimmedLine {
            if ch == "#" {
                level += 1
            } else {
                break
            }
        }
        guard (1...6).contains(level) else { return nil }
        let afterHashes = trimmedLine.dropFirst(level)
        guard let sep = afterHashes.first, sep == " " || sep == "\t" else { return nil }
        var title = String(afterHashes.dropFirst()).trimmingCharacters(in: .whitespaces)
        var withoutTrailingHashes = title
        while withoutTrailingHashes.hasSuffix("#") {
            withoutTrailingHashes.removeLast()
        }
        if withoutTrailingHashes.count < title.count,
           withoutTrailingHashes.isEmpty
            || withoutTrailingHashes.hasSuffix(" ")
            || withoutTrailingHashes.hasSuffix("\t") {
            title = withoutTrailingHashes.trimmingCharacters(in: .whitespaces)
        }
        return (level, title)
    }

    private static func leadingIndentWidth(_ rawLine: String) -> (spaces: Int, contentStart: String.Index) {
        var spaces = 0
        var idx = rawLine.startIndex
        while idx < rawLine.endIndex {
            let ch = rawLine[idx]
            if ch == " " {
                spaces += 1
                idx = rawLine.index(after: idx)
            } else if ch == "\t" {
                spaces += 2
                idx = rawLine.index(after: idx)
            } else {
                break
            }
        }
        return (spaces, idx)
    }

    private static func parseBulletItemLine(_ rawLine: String) -> (indent: Int, text: String)? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if isHorizontalRuleLine(trimmed) {
            return nil
        }
        let (spaces, startIdx) = leadingIndentWidth(rawLine)
        let rest = rawLine[startIdx...]
        guard let marker = rest.first, marker == "*" || marker == "-" || marker == "+" else {
            return nil
        }
        let afterMarker = rest.dropFirst()
        guard let sep = afterMarker.first, sep == " " || sep == "\t" else {
            return nil
        }
        let text = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        return (spaces / 2, text)
    }

    private static func parseOrderedItemLine(_ rawLine: String) -> (indent: Int, ordinal: String, text: String)? {
        let (spaces, startIdx) = leadingIndentWidth(rawLine)
        let rest = rawLine[startIdx...]
        var idx = rest.startIndex
        var digitCount = 0
        while idx < rest.endIndex, rest[idx].isASCII, rest[idx].isNumber, digitCount < 9 {
            digitCount += 1
            idx = rest.index(after: idx)
        }
        guard digitCount > 0, idx < rest.endIndex else { return nil }
        let delimiter = rest[idx]
        guard delimiter == "." || delimiter == ")" else { return nil }
        let afterDelimiter = rest.index(after: idx)
        guard afterDelimiter < rest.endIndex else { return nil }
        let sep = rest[afterDelimiter]
        guard sep == " " || sep == "\t" else { return nil }
        let ordinal = String(rest[rest.startIndex..<idx])
        let textStart = rest.index(after: afterDelimiter)
        let text = String(rest[textStart...]).trimmingCharacters(in: .whitespaces)
        return (spaces / 2, ordinal, text)
    }

    private static func startsDistinctBlock(_ rawLine: String, trimmed: String) -> Bool {
        if parseFenceOpening(trimmed) != nil
            || isHorizontalRuleLine(trimmed)
            || parseATXHeading(trimmed) != nil
            || trimmed.hasPrefix(">")
            || parseBulletItemLine(rawLine) != nil
            || parseOrderedItemLine(rawLine) != nil {
            return true
        }
        return false
    }

    // MARK: - Inline Markdown Parser

    private static func isEscapableMarkdownChar(_ ch: Character) -> Bool {
        switch ch {
        case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "~", ">":
            return true
        default:
            return false
        }
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber
    }

    private static func appendSegment(
        _ str: String,
        intent: InlinePresentationIntent,
        link: URL?,
        into output: inout AttributedString
    ) {
        guard !str.isEmpty else { return }
        var segment = AttributedString(str)
        if !intent.isEmpty {
            segment.inlinePresentationIntent = intent
        }
        if let link {
            segment.link = link
        }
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

        while i < end {
            let ch = chars[i]

            // 1. Backslash escape
            if ch == "\\", i + 1 < end, isEscapableMarkdownChar(chars[i + 1]) {
                plainBuffer.append(chars[i + 1])
                i += 2
                continue
            }

            // 2. Inline code span
            if ch == "`" {
                if let match = matchCodeSpan(context: context, start: i, end: end) {
                    flushPlain()
                    appendSegment(
                        match.content,
                        intent: intent.union(.code),
                        link: link,
                        into: &output
                    )
                    i = match.nextIndex
                } else {
                    var btEnd = i
                    while btEnd < end && chars[btEnd] == "`" {
                        plainBuffer.append("`")
                        btEnd += 1
                    }
                    i = btEnd
                }
                continue
            }

            // 3. Inline image ![alt](target)
            if ch == "!", i + 1 < end, chars[i + 1] == "[",
               let parsedImage = matchMarkdownLink(context: context, start: i + 1, end: end) {
                flushPlain()
                let resolvedURL = link ?? resolveSafeLinkURL(
                    parsedImage.target,
                    releaseTag: context.releaseTag,
                    repositoryWebBaseURL: context.repositoryWebBaseURL
                )
                if parsedImage.labelStart < parsedImage.labelEnd {
                    appendInlineRange(
                        context: context,
                        range: parsedImage.labelStart..<parsedImage.labelEnd,
                        intent: intent,
                        link: resolvedURL,
                        into: &output
                    )
                } else if resolvedURL != nil {
                    appendSegment("Image", intent: intent, link: resolvedURL, into: &output)
                }
                i = parsedImage.nextIndex
                continue
            }

            // 4. Markdown link [label](target)
            if ch == "[", let parsedLink = matchMarkdownLink(context: context, start: i, end: end) {
                flushPlain()
                let resolvedURL = link ?? resolveSafeLinkURL(
                    parsedLink.target,
                    releaseTag: context.releaseTag,
                    repositoryWebBaseURL: context.repositoryWebBaseURL
                )
                appendInlineRange(
                    context: context,
                    range: parsedLink.labelStart..<parsedLink.labelEnd,
                    intent: intent,
                    link: resolvedURL,
                    into: &output
                )
                i = parsedLink.nextIndex
                continue
            }

            // 5. Strikethrough ~~...~~
            if ch == "~", i + 1 < end, chars[i + 1] == "~",
               let close = findClosingDoubleDelimiter(
                   context: context,
                   start: i + 2,
                   end: end,
                   delimiter: "~",
                   requireWordBoundary: false
               ) {
                flushPlain()
                appendInlineRange(
                    context: context,
                    range: (i + 2)..<close,
                    intent: intent.union(.strikethrough),
                    link: link,
                    into: &output
                )
                i = close + 2
                continue
            }

            // 6. Bold **...** or __...__
            if ch == "*", i + 1 < end, chars[i + 1] == "*",
               let close = findClosingDoubleDelimiter(
                   context: context,
                   start: i + 2,
                   end: end,
                   delimiter: "*",
                   requireWordBoundary: false
               ) {
                flushPlain()
                appendInlineRange(
                    context: context,
                    range: (i + 2)..<close,
                    intent: intent.union(.stronglyEmphasized),
                    link: link,
                    into: &output
                )
                i = close + 2
                continue
            }

            if ch == "_", i + 1 < end, chars[i + 1] == "_" {
                let startsAtBoundary = i == start || !isASCIIWordChar(chars[i - 1])
                if startsAtBoundary,
                   let close = findClosingDoubleDelimiter(
                       context: context,
                       start: i + 2,
                       end: end,
                       delimiter: "_",
                       requireWordBoundary: true
                   ) {
                    flushPlain()
                    appendInlineRange(
                        context: context,
                        range: (i + 2)..<close,
                        intent: intent.union(.stronglyEmphasized),
                        link: link,
                        into: &output
                    )
                    i = close + 2
                    continue
                }
            }

            // 7. Italic *...* or _..._
            if ch == "*",
               i + 1 >= end || chars[i + 1] != "*",
               let close = findClosingSingleDelimiter(
                   context: context,
                   start: i + 1,
                   end: end,
                   delimiter: "*",
                   requireWordBoundary: false
               ) {
                flushPlain()
                appendInlineRange(
                    context: context,
                    range: (i + 1)..<close,
                    intent: intent.union(.emphasized),
                    link: link,
                    into: &output
                )
                i = close + 1
                continue
            }

            if ch == "_", i + 1 >= end || chars[i + 1] != "_" {
                let startsAtBoundary = i == start || !isASCIIWordChar(chars[i - 1])
                if startsAtBoundary,
                   let close = findClosingSingleDelimiter(
                       context: context,
                       start: i + 1,
                       end: end,
                       delimiter: "_",
                       requireWordBoundary: true
                   ) {
                    flushPlain()
                    appendInlineRange(
                        context: context,
                        range: (i + 1)..<close,
                        intent: intent.union(.emphasized),
                        link: link,
                        into: &output
                    )
                    i = close + 1
                    continue
                }
            }

            // 7. Bare http(s):// autolink
            if link == nil, ch == "h" {
                let validPrefixBoundary = i == start || (!isASCIIWordChar(chars[i - 1]) && chars[i - 1] != "`")
                if validPrefixBoundary,
                   let autolink = matchBareAutolink(chars: chars, start: i, end: end) {
                    flushPlain()
                    appendSegment(
                        autolink.text,
                        intent: intent,
                        link: autolink.url,
                        into: &output
                    )
                    i = autolink.nextIndex
                    continue
                }
            }

            plainBuffer.append(ch)
            i += 1
        }

        flushPlain()
    }

    private static func matchCodeSpan(
        context: InlineRenderContext,
        start: Int,
        end: Int
    ) -> (content: String, nextIndex: Int)? {
        let chars = context.chars
        var openCount = 0
        var idx = start
        while idx < end && chars[idx] == "`" {
            openCount += 1
            idx += 1
        }
        guard openCount > 0 else { return nil }

        let memoKey = "bt_\(openCount)_\(end)"
        if let floor = context.noMatchFloor[memoKey], start >= floor {
            return nil
        }

        var scan = idx
        while scan < end {
            if chars[scan] == "`" {
                var closeCount = 0
                var closeEnd = scan
                while closeEnd < end && chars[closeEnd] == "`" {
                    closeCount += 1
                    closeEnd += 1
                }
                if closeCount == openCount {
                    var content = String(chars[idx..<scan])
                        .replacingOccurrences(of: "\n", with: " ")
                    if content.count >= 2,
                       content.first == " ",
                       content.last == " ",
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
        let existing = context.noMatchFloor[memoKey] ?? Int.max
        if start < existing {
            context.noMatchFloor[memoKey] = start
        }
        return nil
    }

    private static func findClosingDoubleDelimiter(
        context: InlineRenderContext,
        start: Int,
        end: Int,
        delimiter: Character,
        requireWordBoundary: Bool
    ) -> Int? {
        let chars = context.chars
        guard start < end, !chars[start].isWhitespace else { return nil }
        let memoKey = "dbl_\(delimiter)_\(requireWordBoundary ? 1 : 0)_\(end)"
        if let floor = context.noMatchFloor[memoKey], start >= floor {
            return nil
        }

        var idx = start
        var sawUnmatchedSingle = false
        var skippedInner = false
        while idx + 1 < end {
            if chars[idx] == "\\", idx + 1 < end, isEscapableMarkdownChar(chars[idx + 1]) {
                idx += 2
                continue
            }
            if chars[idx] == "`", let span = matchCodeSpan(context: context, start: idx, end: end) {
                skippedInner = true
                idx = span.nextIndex
                continue
            }
            if chars[idx] == "[", let parsedLink = matchMarkdownLink(context: context, start: idx, end: end) {
                skippedInner = true
                idx = parsedLink.nextIndex
                continue
            }
            if chars[idx] == delimiter {
                if chars[idx + 1] == delimiter {
                    let isTripleOrLonger = idx + 2 < end && chars[idx + 2] == delimiter
                    if isTripleOrLonger && sawUnmatchedSingle {
                        idx += 1
                        sawUnmatchedSingle = false
                        continue
                    }
                    let boundaryOK = !requireWordBoundary
                        || idx + 2 == end
                        || !isASCIIWordChar(chars[idx + 2])
                    if idx > start && !chars[idx - 1].isWhitespace && boundaryOK {
                        return idx
                    }
                    if isTripleOrLonger {
                        idx += 1
                        continue
                    }
                } else {
                    sawUnmatchedSingle.toggle()
                }
            }
            idx += 1
        }
        if !skippedInner {
            let existing = context.noMatchFloor[memoKey] ?? Int.max
            if start < existing {
                context.noMatchFloor[memoKey] = start
            }
        }
        return nil
    }

    private static func findClosingSingleDelimiter(
        context: InlineRenderContext,
        start: Int,
        end: Int,
        delimiter: Character,
        requireWordBoundary: Bool
    ) -> Int? {
        let chars = context.chars
        guard start < end, !chars[start].isWhitespace else { return nil }
        let memoKey = "sgl_\(delimiter)_\(requireWordBoundary ? 1 : 0)_\(end)"
        if let floor = context.noMatchFloor[memoKey], start >= floor {
            return nil
        }

        var idx = start
        var skippedInner = false
        while idx < end {
            if chars[idx] == "\\", idx + 1 < end, isEscapableMarkdownChar(chars[idx + 1]) {
                idx += 2
                continue
            }
            if chars[idx] == "`", let span = matchCodeSpan(context: context, start: idx, end: end) {
                skippedInner = true
                idx = span.nextIndex
                continue
            }
            if chars[idx] == "[", let parsedLink = matchMarkdownLink(context: context, start: idx, end: end) {
                skippedInner = true
                idx = parsedLink.nextIndex
                continue
            }
            if chars[idx] == delimiter {
                if idx + 1 < end && chars[idx + 1] == delimiter {
                    if let innerClose = findClosingDoubleDelimiter(
                        context: context,
                        start: idx + 2,
                        end: end,
                        delimiter: delimiter,
                        requireWordBoundary: requireWordBoundary
                    ) {
                        skippedInner = true
                        idx = innerClose + 2
                        continue
                    }
                    idx += 2
                    continue
                }
                let boundaryOK = !requireWordBoundary
                    || idx + 1 == end
                    || !isASCIIWordChar(chars[idx + 1])
                if idx > start && !chars[idx - 1].isWhitespace && boundaryOK {
                    return idx
                }
            }
            idx += 1
        }
        if !skippedInner {
            let existing = context.noMatchFloor[memoKey] ?? Int.max
            if start < existing {
                context.noMatchFloor[memoKey] = start
            }
        }
        return nil
    }

    private static func unescapeMarkdownTarget(_ raw: String) -> String {
        var result = ""
        let chars = Array(raw)
        var idx = 0
        while idx < chars.count {
            if chars[idx] == "\\", idx + 1 < chars.count, isEscapableMarkdownChar(chars[idx + 1]) {
                result.append(chars[idx + 1])
                idx += 2
            } else {
                result.append(chars[idx])
                idx += 1
            }
        }
        return result
    }

    private static func matchMarkdownLink(
        context: InlineRenderContext,
        start: Int,
        end: Int
    ) -> (labelStart: Int, labelEnd: Int, target: String, nextIndex: Int)? {
        if start > context.lastCloseBracket || start > context.lastCloseParen {
            return nil
        }
        let memoKey = "lnk_\(end)"
        if let floor = context.noMatchFloor[memoKey], start >= floor {
            return nil
        }

        let chars = context.chars
        var idx = start + 1
        var bracketDepth = 1
        var labelEnd: Int?

        while idx < end {
            if chars[idx] == "\\", idx + 1 < end, isEscapableMarkdownChar(chars[idx + 1]) {
                idx += 2
                continue
            }
            if chars[idx] == "`", let span = matchCodeSpan(context: context, start: idx, end: end) {
                idx = span.nextIndex
                continue
            }
            if chars[idx] == "[" {
                bracketDepth += 1
            } else if chars[idx] == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 {
                    labelEnd = idx
                    break
                }
            }
            idx += 1
        }

        guard let closeBracket = labelEnd else {
            if context.lastCloseBracket < end {
                let existing = context.noMatchFloor[memoKey] ?? Int.max
                if start < existing && bracketDepth > 0 {
                    // Only safe to memoize if no `]` existed at or beyond `start` inside this range
                }
            }
            return nil
        }
        guard closeBracket > start + 1,
              closeBracket + 1 < end,
              chars[closeBracket + 1] == "(" else {
            return nil
        }

        var urlIdx = closeBracket + 2
        var parenDepth = 1
        var closeParen: Int?
        while urlIdx < end {
            if chars[urlIdx] == "\\", urlIdx + 1 < end, isEscapableMarkdownChar(chars[urlIdx + 1]) {
                urlIdx += 2
                continue
            }
            if chars[urlIdx] == "(" {
                parenDepth += 1
            } else if chars[urlIdx] == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    closeParen = urlIdx
                    break
                }
            }
            urlIdx += 1
        }

        guard let endParen = closeParen else { return nil }
        var rawTarget = String(chars[(closeBracket + 2)..<endParen])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTarget.isEmpty else { return nil }

        if rawTarget.hasPrefix("<"), let angleEnd = rawTarget.firstIndex(of: ">") {
            rawTarget = String(rawTarget[rawTarget.index(after: rawTarget.startIndex)..<angleEnd])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let spaceIdx = rawTarget.firstIndex(where: \.isWhitespace) {
            let remainder = rawTarget[spaceIdx...].trimmingCharacters(in: .whitespaces)
            guard remainder.hasPrefix("\"") || remainder.hasPrefix("'") else {
                return nil
            }
            rawTarget = String(rawTarget[..<spaceIdx])
        }

        rawTarget = unescapeMarkdownTarget(rawTarget)
        guard !rawTarget.isEmpty, !rawTarget.contains(where: \.isWhitespace) else {
            return nil
        }

        return (start + 1, closeBracket, rawTarget, endParen + 1)
    }

    private static func matchBareAutolink(
        chars: [Character],
        start: Int,
        end: Int
    ) -> (text: String, url: URL, nextIndex: Int)? {
        let remainingCount = end - start
        guard remainingCount >= 8 else { return nil }
        let prefix = String(chars[start..<min(end, start + 8)])
        guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://") else {
            return nil
        }

        var urlEnd = start
        while urlEnd < end {
            let ch = chars[urlEnd]
            if !ch.isASCII || ch.isWhitespace || ch == "<" || ch == ">" || ch == "\"" || ch == "'" {
                break
            }
            urlEnd += 1
        }

        let trailingPunctuation: Set<Character> = [
            ".", ",", ";", ":", "!", "?"
        ]
        var candidate = Array(chars[start..<urlEnd])
        while let last = candidate.last {
            if trailingPunctuation.contains(last) {
                candidate.removeLast()
                urlEnd -= 1
                continue
            }
            if last == ")" || last == "]" {
                let opener: Character = (last == ")") ? "(" : "["
                let openCount = candidate.filter { $0 == opener }.count
                let closeCount = candidate.filter { $0 == last }.count
                if closeCount > openCount {
                    candidate.removeLast()
                    urlEnd -= 1
                    continue
                }
            }
            break
        }

        let rawURLString = String(candidate)
        guard let url = URL(string: rawURLString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }

        return (rawURLString, url, urlEnd)
    }

    private static func isRFC3986SchemeName(_ candidate: String) -> Bool {
        guard let first = candidate.first, first.isASCII, first.isLetter else {
            return false
        }
        return candidate.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "." || ch == "-")
        }
    }

    private static func resolveSafeLinkURL(
        _ rawTarget: String,
        releaseTag: String?,
        repositoryWebBaseURL: URL?
    ) -> URL? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let colonIndex = trimmed.firstIndex(of: ":") {
            let beforeColon = String(trimmed[..<colonIndex])
            if isRFC3986SchemeName(beforeColon) {
                guard let url = URL(string: trimmed),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http" || scheme == "mailto" else {
                    return nil
                }
                return url
            }
        }

        if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") {
            return nil
        }

        guard let baseURL = repositoryWebBaseURL,
              let releaseTag = releaseTag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !releaseTag.isEmpty,
              releaseTag != "." && releaseTag != ".." && !releaseTag.contains("/") else {
            return nil
        }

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

        var relative = pathPart
        while relative.hasPrefix("./") {
            relative = String(relative.dropFirst(2))
        }
        while relative.hasPrefix("/") {
            relative = String(relative.dropFirst())
        }
        guard !relative.isEmpty else { return nil }

        let segments = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty,
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }

        var resolved = baseURL.appendingPathComponent("blob", isDirectory: true)
            .appendingPathComponent(releaseTag, isDirectory: true)
        for (index, segment) in segments.enumerated() {
            let isDirectory = index < segments.count - 1
            resolved.appendPathComponent(segment, isDirectory: isDirectory)
        }
        if queryPart == nil && fragmentPart == nil {
            return resolved
        }
        var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = queryPart
        components?.percentEncodedFragment = fragmentPart
        return components?.url
    }
}
