//
//  GoogleDrive.swift
//  PlayCover
//
//  Created by Edoardo C. on 16/05/24.
//

import Foundation
import Synchronization

nonisolated final class RedirectHandler: NSObject, URLSessionDataDelegate {
    private static let maxInterstitialHTMLBytes = 256 * 1024
    private let redirectedGoogleDriveURL = Mutex<URL?>(nil)

    static func isTrustedGoogleHost(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return host == "google.com"
            || host.hasSuffix(".google.com")
            || host == "googleusercontent.com"
            || host.hasSuffix(".googleusercontent.com")
    }

    static func resolveDirectDownloadURL(
        for url: URL,
        session: URLSession? = nil,
        timeout: TimeInterval = 5
    ) async -> URL {
        let lowerHost = url.host?.lowercased()
        if lowerHost == "drive.google.com" && url.scheme?.lowercased() == "https" {
            if let converted = convertGoogleDriveLink(url.absoluteString) {
                return await scrapeDownloadLink(from: converted, session: session, timeout: timeout) ?? converted
            }
            return url
        }
        if lowerHost == "drive.usercontent.google.com" && url.scheme?.lowercased() == "https" {
            return await scrapeDownloadLink(from: url, session: session, timeout: timeout) ?? url
        }

        let handler = RedirectHandler()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let ownedSession = session == nil
        let activeSession = session ?? URLSession(configuration: configuration, delegate: handler, delegateQueue: nil)
        defer {
            if ownedSession {
                activeSession.finishTasksAndInvalidate()
            }
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        // For non-Google URLs, probe only headers/redirects; if a test session ignores delegate cancellation,
        // HEAD prevents buffering a multi-GB IPA payload in RAM.
        _ = try? await activeSession.data(for: request)

        if let redirected = handler.takeRedirectedGoogleDriveURL() {
            return await scrapeDownloadLink(from: redirected, session: session, timeout: timeout) ?? redirected
        }
        return url
    }

    static func convertGoogleDriveLink(_ originalLink: String) -> URL? {
        guard let originalURL = URL(string: originalLink),
              originalURL.scheme?.lowercased() == "https",
              originalURL.host?.lowercased() == "drive.google.com" else {
            return nil
        }
        let path = originalURL.path
        guard let fileIdRange = path.range(of: "/file/d/") else {
            return nil
        }
        let startIndex = fileIdRange.upperBound
        let tail = path[startIndex...]
        let fileIdSubstring = tail.firstIndex(of: "/").map { tail[..<$0] } ?? tail
        let fileId = String(fileIdSubstring)
        guard !fileId.isEmpty,
              fileId.count <= 256,
              fileId.unicodeScalars.allSatisfy({ scalar in
                  let v = scalar.value
                  return (v >= 0x30 && v <= 0x39)
                      || (v >= 0x41 && v <= 0x5A)
                      || (v >= 0x61 && v <= 0x7A)
                      || v == 0x2D || v == 0x5F
              }) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "drive.usercontent.google.com"
        components.path = "/download"
        components.queryItems = [
            URLQueryItem(name: "id", value: fileId),
            URLQueryItem(name: "export", value: "download"),
            URLQueryItem(name: "authuser", value: "0")
        ]
        return components.url
    }

    static func extractDownloadLink(from htmlContent: String) -> URL? {
        guard let formRange = findDownloadFormRange(in: htmlContent) else {
            return nil
        }
        let openingFormTag = String(htmlContent[formRange.openingTag])
        guard let actionRaw = htmlAttributeValue(named: "action", inTag: openingFormTag),
              !actionRaw.isEmpty else {
            return nil
        }
        let action = decodeHTMLEntities(actionRaw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let actionURL = URL(string: action),
              isTrustedGoogleHost(actionURL),
              var components = URLComponents(url: actionURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let formBody = htmlContent[formRange.body]

        var inputs: [String: String] = [:]
        let inputPattern = /<(?i:input)\b[^>]*>/
        for match in formBody.matches(of: inputPattern) {
            let tag = String(match.output)
            guard let name = htmlAttributeValue(named: "name", inTag: tag) else {
                continue
            }
            let normalizedName = decodeHTMLEntities(name).lowercased()
            if normalizedName == "id" || normalizedName == "confirm" || normalizedName == "uuid" {
                let value = htmlAttributeValue(named: "value", inTag: tag).map(decodeHTMLEntities) ?? ""
                inputs[normalizedName] = value
            }
        }

        let id = inputs["id"] ?? ""
        let confirm = inputs["confirm"] ?? ""
        let uuid = inputs["uuid"] ?? ""
        components.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "confirm", value: confirm),
            URLQueryItem(name: "uuid", value: uuid)
        ]
        guard let finalURL = components.url, isTrustedGoogleHost(finalURL) else {
            return nil
        }
        return finalURL
    }

    private static func findDownloadFormRange(
        in html: String
    ) -> (openingTag: Range<String.Index>, body: Range<String.Index>)? {
        let formStartPattern = /<(?i:form)\b[^>]*>/
        for match in html.matches(of: formStartPattern) {
            let tag = String(match.output)
            guard let idValue = htmlAttributeValue(named: "id", inTag: tag),
                  decodeHTMLEntities(idValue) == "download-form" else {
                continue
            }
            let bodyStart = match.range.upperBound
            let tail = html[bodyStart...]
            let bodyEnd = tail.firstMatch(of: /<\/(?i:form)\s*>/)?.range.lowerBound ?? html.endIndex
            return (match.range, bodyStart..<bodyEnd)
        }
        return nil
    }

    private static func htmlAttributeValue(named name: String, inTag tag: String) -> String? {
        let attrPattern = /([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/
        for match in tag.matches(of: attrPattern)
        where match.output.1.caseInsensitiveCompare(name) == .orderedSame {
            if let doubleQuoted = match.output.2 {
                return String(doubleQuoted)
            }
            if let singleQuoted = match.output.3 {
                return String(singleQuoted)
            }
            if let unquoted = match.output.4 {
                return String(unquoted)
            }
        }
        return nil
    }

    private static func decodeHTMLEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private static func scrapeDownloadLink(
        from url: URL,
        session: URLSession?,
        timeout: TimeInterval
    ) async -> URL? {
        guard isTrustedGoogleHost(url) else {
            return nil
        }
        let ownedSession = session == nil
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            activeSession = URLSession(configuration: config)
        }
        defer {
            if ownedSession {
                activeSession.finishTasksAndInvalidate()
            }
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (bytes, response) = try await activeSession.bytes(for: request)
            if let http = response as? HTTPURLResponse {
                if let finalURL = http.url, !isTrustedGoogleHost(finalURL) {
                    return nil
                }
                if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                   !contentType.contains("text/html"),
                   !contentType.contains("application/xhtml") {
                    // Direct binary IPA download — do not buffer into RAM.
                    return nil
                }
                if http.expectedContentLength > Int64(maxInterstitialHTMLBytes) {
                    return nil
                }
            }

            var buffer = Data()
            buffer.reserveCapacity(min(32_768, maxInterstitialHTMLBytes))
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count > maxInterstitialHTMLBytes {
                    return nil
                }
            }
            guard let html = String(data: buffer, encoding: .utf8) else {
                return nil
            }
            return extractDownloadLink(from: html)
        } catch {
            return nil
        }
    }

    private func takeRedirectedGoogleDriveURL() -> URL? {
        redirectedGoogleDriveURL.withLock { $0 }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        // Never buffer response body bytes while probing redirects.
        completionHandler(.cancel)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let redirectURL = request.url,
           let converted = Self.convertGoogleDriveLink(redirectURL.absoluteString) {
            redirectedGoogleDriveURL.withLock { $0 = converted }
        }
        completionHandler(nil)
    }
}
