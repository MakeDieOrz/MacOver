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

public enum MacOverVersionComparator {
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

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidateParts = parseNumericComponents(candidate),
              let currentParts = parseNumericComponents(current) else {
            return false
        }
        let maxCount = max(candidateParts.count, currentParts.count)
        for idx in 0..<maxCount {
            let lhs = idx < candidateParts.count ? candidateParts[idx] : 0
            let rhs = idx < currentParts.count ? currentParts[idx] : 0
            if lhs != rhs {
                return lhs > rhs
            }
        }
        return false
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

public enum GitHubReleaseUpdateParser {
    public static let latestReleaseAPIURLString =
        "https://api.github.com/repos/MakeDieOrz/MacOver/releases/latest"

    public static var latestReleaseAPIURL: URL? {
        URL(string: latestReleaseAPIURLString)
    }

    public static func parseLatestRelease(from data: Data) throws -> GitHubReleaseInfo? {
        let raw = try JSONDecoder().decode(GitHubRawRelease.self, from: data)
        let isDraft = raw.draft ?? false
        let isPrerelease = raw.prerelease ?? false
        if isDraft || isPrerelease {
            return nil
        }
        guard let htmlURL = URL(string: raw.htmlURL),
              htmlURL.scheme?.lowercased() == "https" else {
            return nil
        }

        let normalizedVersion = MacOverVersionComparator.normalizeVersion(raw.tagName)
        guard !normalizedVersion.isEmpty else { return nil }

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

    public static func localizedNotesSummary(
        from body: String,
        localeIdentifier: String = Locale.current.identifier
    ) -> String {
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        let lowerLocale = localeIdentifier.lowercased()
        let sections = normalized.components(separatedBy: "\n---\n")

        var selected: String
        if lowerLocale.hasPrefix("zh"),
           let zhSection = sections.first(where: { $0.contains("## 简体中文") }) {
            selected = zhSection
        } else if lowerLocale.hasPrefix("ja"),
                  let jaSection = sections.first(where: { $0.contains("## 日本語") }) {
            selected = jaSection
        } else {
            selected = sections.first ?? normalized
        }

        let stripMarkers = [
            "### Installation & Verification",
            "### インストールと検証",
            "### 安装与校验",
            "### Full Changelog",
            "### License"
        ]
        for marker in stripMarkers {
            if let range = selected.range(of: marker) {
                selected = String(selected[..<range.lowerBound])
            }
        }

        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxChars = 1800
        guard trimmed.count > maxChars else { return trimmed }
        let endIdx = trimmed.index(trimmed.startIndex, offsetBy: maxChars)
        return String(trimmed[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "\n..."
    }
}
