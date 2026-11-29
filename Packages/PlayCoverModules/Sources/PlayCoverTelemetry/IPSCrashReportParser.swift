import Foundation

/// Parses Apple 2-part JSON `.ips` crash reports from DiagnosticReports and attributes fault blame.
public enum IPSCrashReportParser {
    public static func defaultReportsDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    }

    public static func scanRecentReports(
        for bundleID: String? = nil,
        in directory: URL = defaultReportsDirectory(),
        limit: Int = 20
    ) -> [IPSCrashSummary] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let ipsFiles = urls
            .filter { $0.pathExtension.lowercased() == "ips" }
            .sorted { lhs, rhs in
                let lRes = try? lhs.resourceValues(forKeys: [.contentModificationDateKey])
                let rRes = try? rhs.resourceValues(forKeys: [.contentModificationDateKey])
                let lDate = lRes?.contentModificationDate ?? .distantPast
                let rDate = rRes?.contentModificationDate ?? .distantPast
                return lDate > rDate
            }

        var results: [IPSCrashSummary] = []
        let scanCap = max(limit * 4, 40)
        for url in ipsFiles.prefix(scanCap) {
            guard let summary = parseReport(at: url) else { continue }
            if let bundleID, !bundleID.isEmpty, summary.bundleID != bundleID {
                continue
            }
            results.append(summary)
            if results.count >= max(1, limit) {
                break
            }
        }
        return results
    }

    public static func parseReport(at url: URL) -> IPSCrashSummary? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              let rawText = String(data: data, encoding: .utf8) else {
            return nil
        }
        return parseReport(text: rawText, filePath: url.path)
    }

    public static func parseReport(text: String, filePath: String) -> IPSCrashSummary? {
        let (header, body) = splitTwoPartIPS(text)
        guard !body.isEmpty else { return nil }

        let headerBundle = header["bundleID"] as? String
        let procName = (body["procName"] as? String)
            ?? (header["app_name"] as? String)
            ?? (header["name"] as? String)
            ?? "Unknown"
        let bundleInfo = body["bundleInfo"] as? [String: Any]
        let resolvedBundleID = headerBundle
            ?? (bundleInfo?["CFBundleIdentifier"] as? String)
            ?? procName

        let exceptionDict = body["exception"] as? [String: Any] ?? [:]
        let terminationDict = body["termination"] as? [String: Any] ?? [:]

        let exceptionType = (exceptionDict["type"] as? String) ?? "UNKNOWN"
        let signal = (exceptionDict["signal"] as? String) ?? ""
        let termNamespace = (terminationDict["namespace"] as? String) ?? ""
        let termIndicator = (terminationDict["indicator"] as? String) ?? ""
        let termCode = (terminationDict["code"] as? NSNumber)?.stringValue ?? ""
        let termReason = [termIndicator, termCode.isEmpty ? nil : "code=\(termCode)"]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let timestamp = parseTimestamp(
            (header["timestamp"] as? String) ?? (body["captureTime"] as? String)
        ) ?? Date()

        let (blamedBinary, blamedPath, topFrames) = extractFaultingFrames(from: body, procName: procName)
        let category = categorizeCrash(CrashClassificationContext(
            exceptionType: exceptionType,
            signal: signal,
            terminationNamespace: termNamespace,
            terminationReason: termReason,
            blamedBinary: blamedBinary,
            blamedPath: blamedPath,
            procName: procName
        ))

        return IPSCrashSummary(
            id: URL(fileURLWithPath: filePath).lastPathComponent,
            bundleID: resolvedBundleID,
            processName: procName,
            timestamp: timestamp,
            exceptionType: exceptionType,
            signal: signal,
            terminationNamespace: termNamespace,
            terminationReason: termReason,
            blamedBinary: blamedBinary,
            category: category,
            topFrames: topFrames,
            filePath: filePath
        )
    }

    private static func splitTwoPartIPS(_ text: String) -> ([String: Any], [String: Any]) {
        if let newlineIndex = text.firstIndex(of: "\n") {
            let firstLine = String(text[..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let afterNewline = text.index(after: newlineIndex)
            let remainder = String(text[afterNewline...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let headerData = firstLine.data(using: .utf8),
               let bodyData = remainder.data(using: .utf8),
               let headerObj = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
               let bodyObj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                return (headerObj, bodyObj)
            }
        }
        if let wholeData = text.data(using: .utf8),
           let wholeObj = try? JSONSerialization.jsonObject(with: wholeData) as? [String: Any] {
            return ([:], wholeObj)
        }
        return ([:], [:])
    }

    private static func extractFaultingFrames(
        from body: [String: Any],
        procName: String
    ) -> (blamedBinary: String, blamedPath: String, topFrames: [String]) {
        let usedImages = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faultIdx = (body["faultingThread"] as? Int) ?? 0

        guard faultIdx >= 0, faultIdx < threads.count else {
            return (procName, "", [])
        }
        let frames = threads[faultIdx]["frames"] as? [[String: Any]] ?? []
        var formatted: [String] = []
        formatted.reserveCapacity(min(8, frames.count))

        var firstNonSystemBinary: (name: String, path: String)?
        var firstAnyBinary: (name: String, path: String)?

        for frame in frames.prefix(16) {
            let imageIdx = (frame["imageIndex"] as? Int) ?? -1
            let offset = (frame["imageOffset"] as? UInt64) ?? UInt64((frame["imageOffset"] as? Int) ?? 0)
            let symbol = frame["symbol"] as? String
            let imageInfo = (imageIdx >= 0 && imageIdx < usedImages.count) ? usedImages[imageIdx] : nil
            let imgName = (imageInfo?["name"] as? String) ?? "unknown"
            let imgPath = (imageInfo?["path"] as? String) ?? ""

            if formatted.count < 8 {
                if let symbol, !symbol.isEmpty {
                    formatted.append("\(imgName) \(symbol) + \(offset)")
                } else {
                    formatted.append("\(imgName) + \(offset)")
                }
            }
            if firstAnyBinary == nil, imgName != "unknown" {
                firstAnyBinary = (imgName, imgPath)
            }
            if firstNonSystemBinary == nil,
               imgName != "unknown",
               !isSystemImage(path: imgPath) {
                firstNonSystemBinary = (imgName, imgPath)
            }
        }

        let blamed = firstNonSystemBinary ?? firstAnyBinary ?? (procName, "")
        return (blamed.name, blamed.path, formatted)
    }

    private static func isSystemImage(path: String) -> Bool {
        path.hasPrefix("/System/") || path.hasPrefix("/usr/lib/")
    }

    private struct CrashClassificationContext {
        let exceptionType: String
        let signal: String
        let terminationNamespace: String
        let terminationReason: String
        let blamedBinary: String
        let blamedPath: String
        let procName: String
    }

    private static func categorizeCrash(_ ctx: CrashClassificationContext) -> CrashCategory {
        let upperTerm = (ctx.terminationNamespace + " " + ctx.terminationReason + " " + ctx.exceptionType).uppercased()
        if upperTerm.contains("JETSAM") || upperTerm.contains("MEMORY") {
            return .jetsamMemory
        }
        let isCodeSigKill = ctx.signal.uppercased().contains("SIGKILL") && upperTerm.contains("CODE")
        if upperTerm.contains("CODESIGNING") || isCodeSigKill {
            return .codesigning
        }
        let lowerBlamed = (ctx.blamedBinary + " " + ctx.blamedPath).lowercased()
        if lowerBlamed.contains("playtools") || lowerBlamed.contains("coverusebridge") {
            return .playToolsHook
        }
        if lowerBlamed.contains("/plugins/") || lowerBlamed.contains("/tweaks/") || lowerBlamed.contains("/dylibs/") {
            return .userPlugin
        }
        if ctx.blamedBinary == ctx.procName || lowerBlamed.contains(".app/") {
            return .guestApp
        }
        return .unknown
    }

    private static func parseTimestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: raw) { return date }

        let appleFormatter = DateFormatter()
        appleFormatter.locale = Locale(identifier: "en_US_POSIX")
        appleFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS ZZZZZ"
        if let date = appleFormatter.date(from: raw) { return date }
        appleFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
        return appleFormatter.date(from: raw)
    }
}
