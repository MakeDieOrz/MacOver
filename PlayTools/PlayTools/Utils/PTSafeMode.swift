//
//  PTSafeMode.swift
//  PlayTools
//
//  Post-mortem Safe Mode supervisor and diagnostic logger.
//

import Darwin
import Foundation

#if targetEnvironment(macCatalyst)
@_silgen_name("pt_enter_internal_scope")
private func pt_safemode_enter_internal_scope()

@_silgen_name("pt_leave_internal_scope")
private func pt_safemode_leave_internal_scope()
#endif

private func ptSafeModeWithInternalScope<T>(_ body: () -> T) -> T {
    #if targetEnvironment(macCatalyst)
    pt_safemode_enter_internal_scope()
    defer { pt_safemode_leave_internal_scope() }
    #endif
    return body()
}

public enum PTDiagnosticLogger {
    private static let lock = PTUnfairLock()
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    public static func sanitizedBundleID(_ raw: String?) -> String {
        let base: String
        if let raw, !raw.isEmpty {
            base = raw
        } else {
            base = Bundle.main.bundleIdentifier ?? "unknown"
        }
        let mapped = base.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == "_") {
                return ch
            }
            return "_"
        }
        return String(mapped)
    }

    public static func defaultLogURL(bundleIdentifier: String? = nil) -> URL {
        ptSafeModeWithInternalScope {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("PlayTools-\(sanitizedBundleID(bundleIdentifier)).log")
        }
    }

    public static func log(
        _ message: String,
        bundleIdentifier: String? = nil,
        fallbackDirectory: URL? = nil,
        force: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        explicitLogURL: URL? = nil
    ) {
        let debugEnabled = environment["PLAYTOOLS_DEBUG_LOG"] == "1"
        guard force || debugEnabled else { return }

        lock.withLock {
            ptSafeModeWithInternalScope {
                let timestamp = formatter.string(from: Date())
                let line = "[\(timestamp)] [PlayTools] \(message)\n"
                guard let data = line.data(using: .utf8) else { return }

                let primary = explicitLogURL ?? defaultLogURL(bundleIdentifier: bundleIdentifier)
                if append(data, to: primary) {
                    return
                }
                let effectiveFallbackDir = fallbackDirectory
                    ?? (explicitLogURL == nil ? PTSafeMode.defaultStateDirectory() : nil)
                if let fallbackDir = effectiveFallbackDir {
                    let fallbackURL = fallbackDir.appendingPathComponent("PlayTools.log")
                    _ = append(data, to: fallbackURL)
                }
            }
        }
    }

    private static let maxLogFileBytes: off_t = 5 * 1024 * 1024

    private static func openValidatedLogFD(atPath path: String) -> (fd: Int32, size: off_t)? {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return nil
        }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.geteuid() else {
            Darwin.close(fd)
            return nil
        }
        if (st.st_mode & 0o777) != 0o600 {
            _ = Darwin.fchmod(fd, 0o600)
        }
        return (fd, st.st_size)
    }

    @discardableResult
    private static func append(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard var opened = openValidatedLogFD(atPath: url.path) else {
            return false
        }
        if opened.size >= maxLogFileBytes || opened.size + off_t(data.count) > maxLogFileBytes {
            Darwin.close(opened.fd)
            let rotatedPath = url.path + ".1"
            _ = Darwin.unlink(rotatedPath)
            _ = Darwin.rename(url.path, rotatedPath)
            guard let reopened = openValidatedLogFD(atPath: url.path) else {
                return false
            }
            opened = reopened
            if opened.size >= maxLogFileBytes {
                _ = Darwin.ftruncate(opened.fd, 0)
                _ = Darwin.lseek(opened.fd, 0, SEEK_END)
            }
        }
        let fd = opened.fd
        defer { Darwin.close(fd) }

        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var totalWritten = 0
            while totalWritten < rawBuf.count {
                let remaining = rawBuf.count - totalWritten
                let written = Darwin.write(fd, base.advanced(by: totalWritten), remaining)
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

@objc public final class PTSafeMode: NSObject, @unchecked Sendable {
    @objc public static let shared = PTSafeMode()

    public static let breadcrumbFilename = ".launching_in_progress"
    public static let triggeredMarkerFilename = ".safe_mode_last_triggered"
    public static let defaultStabilityWindow: TimeInterval = 3.0
    public static let maxBreadcrumbAge: TimeInterval = 300.0

    private let lock = PTUnfairLock()
    private let stateDirectoryOverride: URL?
    private let bundleIdentifierOverride: String?
    private var _isSafeModeActive = false
    private var _hasEvaluatedProcessLaunch = false
    private var stabilityWorkItem: DispatchWorkItem?
    private var launchGeneration: UInt64 = 0

    @objc public static var isActive: Bool {
        shared.isSafeModeActive
    }

    @objc public var isSafeModeActive: Bool {
        lock.withLock { _isSafeModeActive }
    }

    public init(stateDirectory: URL? = nil, bundleIdentifier: String? = nil) {
        self.stateDirectoryOverride = stateDirectory
        self.bundleIdentifierOverride = bundleIdentifier
        super.init()
    }

    public static func defaultStateDirectory() -> URL {
        ptSafeModeWithInternalScope {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return base.appendingPathComponent("app.makedie.PlayTools", isDirectory: true)
        }
    }

    public var stateDirectoryURL: URL {
        stateDirectoryOverride ?? Self.defaultStateDirectory()
    }

    public var breadcrumbURL: URL {
        stateDirectoryURL.appendingPathComponent(Self.breadcrumbFilename)
    }

    public var lastTriggeredURL: URL {
        stateDirectoryURL.appendingPathComponent(Self.triggeredMarkerFilename)
    }

    @discardableResult
    @objc public func ensureEvaluatedForCurrentProcess() -> Bool {
        let shouldEvaluate: Bool = lock.withLock {
            if _hasEvaluatedProcessLaunch {
                return false
            }
            _hasEvaluatedProcessLaunch = true
            return true
        }
        if shouldEvaluate {
            return evaluateAndBeginLaunch()
        }
        return isSafeModeActive
    }

    @discardableResult
    @objc(evaluateAndBeginLaunch)
    public func evaluateAndBeginLaunchObjC() -> Bool {
        evaluateAndBeginLaunch()
    }

    @discardableResult
    public func evaluateAndBeginLaunch(
        bundleIdentifier: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stabilityWindow: TimeInterval = PTSafeMode.defaultStabilityWindow
    ) -> Bool {
        ptSafeModeWithInternalScope {
            let resolvedBundleID = bundleIdentifier
                ?? bundleIdentifierOverride
                ?? (Bundle.main.bundleIdentifier ?? "")
            let fm = FileManager.default
            let stateDir = stateDirectoryURL
            let crumbURL = breadcrumbURL
            let triggeredURL = lastTriggeredURL

            if let rawOverride = environment["PLAYTOOLS_SAFE_MODE"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
               !rawOverride.isEmpty {
                if rawOverride == "1" || rawOverride == "true" || rawOverride == "yes" {
                    lock.withLock {
                        launchGeneration &+= 1
                        stabilityWorkItem?.cancel()
                        stabilityWorkItem = nil
                        _isSafeModeActive = true
                    }
                    ensureDirectory(stateDir)
                    try? fm.removeItem(at: crumbURL)
                    let marker = "reason=env\nbundleIdentifier=\(resolvedBundleID)\npid=\(getpid())\n"
                    try? marker.data(using: .utf8)?.write(to: triggeredURL, options: .atomic)
                    PTDiagnosticLogger.log(
                        "Safe Mode activated via PLAYTOOLS_SAFE_MODE override for \(resolvedBundleID)",
                        bundleIdentifier: resolvedBundleID,
                        fallbackDirectory: stateDir,
                        force: true,
                        environment: environment
                    )
                    return true
                } else if rawOverride == "0" || rawOverride == "false" || rawOverride == "no" {
                    ensureDirectory(stateDir)
                    try? fm.removeItem(at: crumbURL)
                    let generation: UInt64 = lock.withLock {
                        launchGeneration &+= 1
                        stabilityWorkItem?.cancel()
                        stabilityWorkItem = nil
                        _isSafeModeActive = false
                        return launchGeneration
                    }
                    writeBreadcrumb(to: crumbURL, bundleIdentifier: resolvedBundleID)
                    scheduleStabilityTimer(generation: generation, window: stabilityWindow)
                    return false
                }
            }

            ensureDirectory(stateDir)

            if fm.fileExists(atPath: crumbURL.path) {
                let assessment = assessExistingBreadcrumb(
                    at: crumbURL,
                    currentBundleIdentifier: resolvedBundleID
                )
                switch assessment {
                case .liveOtherProcess, .liveDifferentBundle:
                    // Another process is actively launching; do not trigger Safe Mode or remove its breadcrumb.
                    lock.withLock {
                        launchGeneration &+= 1
                        stabilityWorkItem?.cancel()
                        stabilityWorkItem = nil
                        _isSafeModeActive = false
                    }
                    return false
                case .staleDifferentBundle, .stale:
                    // Stale breadcrumb (dead-PID different bundle or expired window); clear and record this launch.
                    try? fm.removeItem(at: crumbURL)
                case .crashedLaunch:
                    try? fm.removeItem(at: crumbURL)
                    lock.withLock {
                        launchGeneration &+= 1
                        stabilityWorkItem?.cancel()
                        stabilityWorkItem = nil
                        _isSafeModeActive = true
                    }
                    let marker = "reason=post_mortem_breadcrumb\n"
                        + "bundleIdentifier=\(resolvedBundleID)\npid=\(getpid())\n"
                    try? marker.data(using: .utf8)?.write(to: triggeredURL, options: .atomic)
                    PTDiagnosticLogger.log(
                        "Safe Mode triggered post-mortem due to stale launch breadcrumb at \(crumbURL.path)",
                        bundleIdentifier: resolvedBundleID,
                        fallbackDirectory: stateDir,
                        force: true,
                        environment: environment
                    )
                    return true
                }
            }

            let generation: UInt64 = lock.withLock {
                launchGeneration &+= 1
                stabilityWorkItem?.cancel()
                stabilityWorkItem = nil
                _isSafeModeActive = false
                return launchGeneration
            }
            writeBreadcrumb(to: crumbURL, bundleIdentifier: resolvedBundleID)
            scheduleStabilityTimer(generation: generation, window: stabilityWindow)
            return false
        }
    }

    @objc public func markLaunchStable() {
        lock.withLock {
            stabilityWorkItem?.cancel()
            stabilityWorkItem = nil
        }
        ptSafeModeWithInternalScope {
            try? FileManager.default.removeItem(at: breadcrumbURL)
        }
    }

    @objc public func markGracefulTermination() {
        markLaunchStable()
    }

    private func ensureDirectory(_ url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private enum BreadcrumbAssessment {
        case crashedLaunch
        case liveOtherProcess
        case liveDifferentBundle
        case staleDifferentBundle
        case stale
    }

    private func assessExistingBreadcrumb(
        at url: URL,
        currentBundleIdentifier: String
    ) -> BreadcrumbAssessment {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return .crashedLaunch
        }
        var parsedPID: pid_t?
        var parsedBundleID: String?
        var parsedStartedAt: TimeInterval?

        for line in raw.split(whereSeparator: \.isNewline) {
            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "pid":
                if let val = Int32(value) {
                    parsedPID = pid_t(val)
                }
            case "bundleIdentifier":
                parsedBundleID = value
            case "startedAt":
                if let ts = TimeInterval(value), ts.isFinite {
                    parsedStartedAt = ts
                }
            default:
                break
            }
        }

        let currentPID = getpid()
        let otherProcessAlive: Bool = {
            guard let pid = parsedPID, pid > 0, pid != currentPID else {
                return false
            }
            return Darwin.kill(pid, 0) == 0 || errno == EPERM
        }()

        if let crumbBundle = parsedBundleID,
           !crumbBundle.isEmpty,
           !currentBundleIdentifier.isEmpty,
           crumbBundle != currentBundleIdentifier {
            return otherProcessAlive ? .liveDifferentBundle : .staleDifferentBundle
        }

        if otherProcessAlive {
            return .liveOtherProcess
        }

        if let startedAt = parsedStartedAt {
            let age = Date().timeIntervalSince1970 - startedAt
            if age < -5.0 || age > Self.maxBreadcrumbAge {
                return .stale
            }
        }

        return .crashedLaunch
    }

    private func writeBreadcrumb(to url: URL, bundleIdentifier: String) {
        let payload = [
            "pid=\(getpid())",
            "bundleIdentifier=\(bundleIdentifier)",
            "startedAt=\(Date().timeIntervalSince1970)"
        ].joined(separator: "\n") + "\n"
        try? payload.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    private func scheduleStabilityTimer(generation: UInt64, window: TimeInterval) {
        let delay = max(0, window)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let shouldClear = self.lock.withLock {
                self.launchGeneration == generation
            }
            if shouldClear {
                self.markLaunchStable()
            }
        }
        lock.withLock {
            stabilityWorkItem = work
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }
}
