import CFNetwork
import Darwin
import Foundation
import Synchronization

public enum HomebrewUpdaterConfig {
    public static let tapName = "MakeDieOrz/tap"
    public static let tapRepoRelativePath = "Library/Taps/makedieorz/homebrew-tap"
    public static let caskRelativePath = "Casks/macover.rb"
    public static let caskToken = "macover"
    public static let fullCaskName = "MakeDieOrz/tap/macover"
    public static let applicationsDirectory = "/Applications"
    public static let targetAppPath = "/Applications/MacOver.app"
    public static let candidateBrewPaths = [
        "/opt/homebrew/bin/brew",
        "/usr/local/bin/brew"
    ]
    public static let cliBinaryName = "macover"
    public static let caskBinaryTargetPath = "/Applications/MacOver.app/Contents/MacOS/macover-cli"

    public static var defaultLogURL: URL {
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library")
        return libraryURL
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("MacOver", isDirectory: true)
            .appendingPathComponent("homebrew-update.log")
    }

    public static var defaultStateDirectory: URL {
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Caches", isDirectory: true)
        return cachesURL
            .appendingPathComponent("app.makedie.MacOver", isDirectory: true)
            .appendingPathComponent("HomebrewUpdate", isDirectory: true)
    }

    public static var defaultHelperScriptURL: URL {
        defaultStateDirectory.appendingPathComponent("apply-update.sh")
    }

    public static var defaultFailureMarkerURL: URL {
        defaultStateDirectory.appendingPathComponent("last-failure.json")
    }
}

public enum HomebrewInstallStatus: Equatable, Sendable {
    case managedByHomebrew(brewPath: String, prefixPath: String)
    case brewAvailableNotManaged(brewPath: String, prefixPath: String)
    case brewUnavailable
}

public struct HomebrewEnvironmentSnapshot: Equatable, Sendable {
    public let status: HomebrewInstallStatus
    public let isApplicationsWritable: Bool
    public let isRunningOutsideApplications: Bool

    public init(
        status: HomebrewInstallStatus,
        isApplicationsWritable: Bool,
        isRunningOutsideApplications: Bool
    ) {
        self.status = status
        self.isApplicationsWritable = isApplicationsWritable
        self.isRunningOutsideApplications = isRunningOutsideApplications
    }

    public var brewPath: String? {
        switch status {
        case let .managedByHomebrew(brewPath, _), let .brewAvailableNotManaged(brewPath, _):
            return brewPath
        case .brewUnavailable:
            return nil
        }
    }

    public var brewPrefix: String? {
        switch status {
        case let .managedByHomebrew(_, prefixPath), let .brewAvailableNotManaged(_, prefixPath):
            return prefixPath
        case .brewUnavailable:
            return nil
        }
    }

    public var isHomebrewAvailable: Bool {
        brewPath != nil
    }

    public var isManagedByHomebrew: Bool {
        if case .managedByHomebrew = status {
            return true
        }
        return false
    }

    public var canPerformInAppHomebrewUpdate: Bool {
        isHomebrewAvailable && isApplicationsWritable
    }
}

public enum HomebrewEnvironmentDetector {
    public static func detect(
        fileManager: FileManager = .default,
        candidateBrewPaths: [String] = HomebrewUpdaterConfig.candidateBrewPaths,
        applicationsDirectory: String = HomebrewUpdaterConfig.applicationsDirectory,
        currentBundlePath: String = Bundle.main.bundleURL.path
    ) -> HomebrewEnvironmentSnapshot {
        let executableCandidates = candidateBrewPaths.filter { fileManager.isExecutableFile(atPath: $0) }
        guard let brewPath = selectPreferredBrewPath(
            from: executableCandidates,
            fileManager: fileManager
        ) else {
            return HomebrewEnvironmentSnapshot(
                status: .brewUnavailable,
                isApplicationsWritable: false,
                isRunningOutsideApplications: isPathOutsideApplications(
                    currentBundlePath,
                    applicationsDirectory: applicationsDirectory
                )
            )
        }

        let prefixPath = resolvedBrewPrefix(forBrewPath: brewPath)
        let isManaged = isManagedByHomebrew(inPrefix: prefixPath, fileManager: fileManager)
        let targetAppPath = URL(fileURLWithPath: applicationsDirectory, isDirectory: true)
            .appendingPathComponent("MacOver.app", isDirectory: true)
            .path

        let dirWritable = fileManager.isWritableFile(atPath: applicationsDirectory)
        let targetWritable = !fileManager.fileExists(atPath: targetAppPath)
            || fileManager.isWritableFile(atPath: targetAppPath)

        let outsideApps = isPathOutsideApplications(
            currentBundlePath,
            applicationsDirectory: applicationsDirectory
        )

        let status: HomebrewInstallStatus = isManaged
            ? .managedByHomebrew(brewPath: brewPath, prefixPath: prefixPath)
            : .brewAvailableNotManaged(brewPath: brewPath, prefixPath: prefixPath)

        return HomebrewEnvironmentSnapshot(
            status: status,
            isApplicationsWritable: dirWritable && targetWritable,
            isRunningOutsideApplications: outsideApps
        )
    }

    static func resolvedBrewPrefix(forBrewPath brewPath: String) -> String {
        URL(fileURLWithPath: brewPath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
    }

    private static func selectPreferredBrewPath(
        from candidates: [String],
        fileManager: FileManager
    ) -> String? {
        guard !candidates.isEmpty else { return nil }
        let compatible = candidates.filter { isCompatibleBrewCandidate($0, fileManager: fileManager) }
        let pool = compatible.isEmpty ? candidates : compatible
        if let managed = pool.first(where: { candidate in
            isManagedByHomebrew(
                inPrefix: resolvedBrewPrefix(forBrewPath: candidate),
                fileManager: fileManager
            )
        }) {
            return managed
        }
        return pool.first
    }

    private static func isCompatibleBrewCandidate(_ brewPath: String, fileManager: FileManager) -> Bool {
        #if arch(arm64)
        let standardized = URL(fileURLWithPath: brewPath).standardizedFileURL.path
        if standardized == "/usr/local/bin/brew" {
            let prefix = resolvedBrewPrefix(forBrewPath: standardized)
            return isManagedByHomebrew(inPrefix: prefix, fileManager: fileManager)
        }
        #endif
        return true
    }

    private static func isManagedByHomebrew(inPrefix prefixPath: String, fileManager: FileManager) -> Bool {
        let caskroomURL = URL(fileURLWithPath: prefixPath, isDirectory: true)
            .appendingPathComponent("Caskroom", isDirectory: true)
            .appendingPathComponent(HomebrewUpdaterConfig.caskToken, isDirectory: true)
        guard directoryHasVisibleEntries(atPath: caskroomURL.path, fileManager: fileManager) else {
            return false
        }
        var metaIsDir: ObjCBool = false
        let metaURL = caskroomURL.appendingPathComponent(".metadata", isDirectory: true)
        return fileManager.fileExists(atPath: metaURL.path, isDirectory: &metaIsDir) && metaIsDir.boolValue
    }

    private static func directoryHasVisibleEntries(atPath path: String, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        guard let entries = try? fileManager.contentsOfDirectory(atPath: path) else {
            return false
        }
        return entries.contains { !$0.hasPrefix(".") }
    }

    private static func isPathOutsideApplications(_ bundlePath: String, applicationsDirectory: String) -> Bool {
        let canonicalBundle = URL(fileURLWithPath: bundlePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let canonicalTarget = URL(fileURLWithPath: applicationsDirectory, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .appendingPathComponent("MacOver.app", isDirectory: true)
            .path
        return canonicalBundle != canonicalTarget
    }
}

public enum HomebrewProcessEnvironment {
    public static func currentSystemProxySettings() -> [String: Any]? {
        guard let rawDict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
            return nil
        }
        return rawDict as? [String: Any]
    }

    public static func extractSystemProxyEnvironment(from settings: [String: Any]) -> [String: String] {
        var env: [String: String] = [:]

        if let httpURL = proxyURLString(
            settings: settings,
            enableKey: kCFNetworkProxiesHTTPEnable as String,
            hostKey: kCFNetworkProxiesHTTPProxy as String,
            portKey: kCFNetworkProxiesHTTPPort as String,
            scheme: "http"
        ) {
            env["HTTP_PROXY"] = httpURL
            env["http_proxy"] = httpURL
        }

        if let httpsURL = proxyURLString(
            settings: settings,
            enableKey: kCFNetworkProxiesHTTPSEnable as String,
            hostKey: kCFNetworkProxiesHTTPSProxy as String,
            portKey: kCFNetworkProxiesHTTPSPort as String,
            scheme: "http"
        ) {
            env["HTTPS_PROXY"] = httpsURL
            env["https_proxy"] = httpsURL
        }

        if let socksURL = proxyURLString(
            settings: settings,
            enableKey: kCFNetworkProxiesSOCKSEnable as String,
            hostKey: kCFNetworkProxiesSOCKSProxy as String,
            portKey: kCFNetworkProxiesSOCKSPort as String,
            scheme: "socks5"
        ) {
            env["ALL_PROXY"] = socksURL
            env["all_proxy"] = socksURL
        }

        if let exceptions = settings[kCFNetworkProxiesExceptionsList as String] as? [String] {
            let cleaned = exceptions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !Shell.containsControlCharacters($0) }
            if !cleaned.isEmpty {
                let joined = cleaned.joined(separator: ",")
                env["NO_PROXY"] = joined
                env["no_proxy"] = joined
            }
        }

        return env
    }

    public static func build(
        brewPrefix: String,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        systemProxySettings: [String: Any]? = currentSystemProxySettings(),
        includeNoAutoUpdate: Bool = true
    ) -> [String: String] {
        var env = baseEnvironment

        let prefixBin = URL(fileURLWithPath: brewPrefix, isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .path
        let requiredPaths = [
            prefixBin,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingParts = (baseEnvironment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        var combinedPath: [String] = []
        for component in requiredPaths + existingParts where !combinedPath.contains(component) {
            combinedPath.append(component)
        }
        env["PATH"] = combinedPath.joined(separator: ":")

        if includeNoAutoUpdate {
            env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        } else {
            env.removeValue(forKey: "HOMEBREW_NO_AUTO_UPDATE")
        }
        env["HOMEBREW_NO_ASK"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_ANALYTICS"] = "1"

        if let systemProxySettings {
            let proxyEnv = extractSystemProxyEnvironment(from: systemProxySettings)
            for (key, value) in proxyEnv {
                let existing = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if existing.isEmpty {
                    env[key] = value
                }
            }
        }

        return env
    }

    private static func proxyURLString(
        settings: [String: Any],
        enableKey: String,
        hostKey: String,
        portKey: String,
        scheme: String
    ) -> String? {
        guard boolFlag(settings[enableKey]) else { return nil }
        guard let rawHost = settings[hostKey] as? String else { return nil }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              !Shell.containsControlCharacters(host),
              !host.contains(" "),
              !host.contains("@") else {
            return nil
        }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = intValue(settings[portKey]), port > 0, port <= 65535 {
            return "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func boolFlag(_ value: Any?) -> Bool {
        if let boolVal = value as? Bool {
            return boolVal
        }
        if let intVal = value as? Int {
            return intVal != 0
        }
        if let numVal = value as? NSNumber {
            return numVal.boolValue
        }
        return false
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let intVal = value as? Int {
            return intVal
        }
        if let numVal = value as? NSNumber {
            return numVal.intValue
        }
        return nil
    }
}

public enum HomebrewCaskParser {
    public static func tapRepositoryURL(
        brewPrefix: String,
        fileManager: FileManager = .default
    ) -> URL {
        let prefixURL = URL(fileURLWithPath: brewPrefix, isDirectory: true)
        let nestedRepoRoot = prefixURL.appendingPathComponent("Homebrew", isDirectory: true)
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: nestedRepoRoot.path, isDirectory: &isDir), isDir.boolValue {
            return nestedRepoRoot.appendingPathComponent(
                HomebrewUpdaterConfig.tapRepoRelativePath,
                isDirectory: true
            )
        }
        return prefixURL.appendingPathComponent(
            HomebrewUpdaterConfig.tapRepoRelativePath,
            isDirectory: true
        )
    }

    public static func tapCaskFileURL(
        brewPrefix: String,
        fileManager: FileManager = .default
    ) -> URL {
        tapRepositoryURL(brewPrefix: brewPrefix, fileManager: fileManager)
            .appendingPathComponent(HomebrewUpdaterConfig.caskRelativePath)
    }

    public static func parseVersion(from rubySource: String) -> String? {
        let pattern = #"^\s*version\s+["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return nil
        }
        let range = NSRange(location: 0, length: (rubySource as NSString).length)
        guard let match = regex.firstMatch(in: rubySource, range: range),
              match.numberOfRanges >= 2,
              let swiftRange = Range(match.range(at: 1), in: rubySource) else {
            return nil
        }
        let parsed = String(rubySource[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return parsed.isEmpty ? nil : parsed
    }
}

public enum HomebrewUpdateStage: Equatable, Sendable {
    case idle
    case trustingCask
    case tappingRepository
    case syncingTap
    case checkingTapVersion
    case downloadingPackage
    case preparingRelaunch
    case handingOffToInstaller
    case failed(String)
}

public enum HomebrewUpdateError: Error, Equatable, Sendable {
    case brewUnavailable
    case applicationsNotWritable
    case binaryPathConflict(path: String)
    case tapTrustRequired(caskName: String)
    case tapVersionLagging(expected: String, found: String?)
    case commandFailed(step: String, exitCode: Int32, tail: String)
    case helperLaunchFailed(String)
    case cancelled
}

public struct HomebrewUpdateFailureReport: Codable, Equatable, Sendable {
    public let targetVersion: String
    public let exitCode: Int32
    public let logPath: String
    public let timestamp: String
    public let tail: String

    public init(
        targetVersion: String,
        exitCode: Int32,
        logPath: String,
        timestamp: String,
        tail: String
    ) {
        self.targetVersion = targetVersion
        self.exitCode = exitCode
        self.logPath = logPath
        self.timestamp = timestamp
        self.tail = tail
    }
}

public enum HomebrewUpdateFailureStore {
    public static func consumeLastFailure(
        at url: URL = HomebrewUpdaterConfig.defaultFailureMarkerURL,
        fileManager: FileManager = .default
    ) -> HomebrewUpdateFailureReport? {
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }
        defer {
            try? fileManager.removeItem(at: url)
        }
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(HomebrewUpdateFailureReport.self, from: data)
    }
}

public enum HomebrewApplyMode: String, Equatable, Sendable {
    case upgrade
    case install
}

public struct HomebrewPreparedInstall: Equatable, Sendable {
    public let brewPath: String
    public let brewPrefix: String
    public let mode: HomebrewApplyMode
    public let environment: [String: String]
    public let targetVersion: String

    public init(
        brewPath: String,
        brewPrefix: String,
        mode: HomebrewApplyMode,
        environment: [String: String],
        targetVersion: String
    ) {
        self.brewPath = brewPath
        self.brewPrefix = brewPrefix
        self.mode = mode
        self.environment = environment
        self.targetVersion = targetVersion
    }
}

public struct HomebrewCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

public protocol HomebrewProcessExecutor: Sendable {
    func run(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        onOutputLine: @escaping @Sendable (String) -> Void
    ) async throws -> HomebrewCommandResult
}

public final class LiveHomebrewProcessExecutor: HomebrewProcessExecutor {
    private final class StreamState: @unchecked Sendable {
        var lineBuffer = Data()
        var collectedLines: [String] = []
        var pipeClosed = false
        var processTerminated = false
        var terminationStatus: Int32 = -1
        var wasCancelled = false
        var started = false
        var continuation: CheckedContinuation<HomebrewCommandResult, Error>?
    }

    public init() {}

    public func run(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        onOutputLine: @escaping @Sendable (String) -> Void
    ) async throws -> HomebrewCommandResult {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let stateMutex = Mutex(StreamState())
        let readHandle = pipe.fileHandleForReading

        @Sendable
        func emitCompletedLines(from data: Data, flushRemainder: Bool) {
            let linesToEmit = stateMutex.withLock { state -> [String] in
                if !data.isEmpty {
                    state.lineBuffer.append(data)
                }
                var lines: [String] = []
                while let newlineIndex = state.lineBuffer.firstIndex(of: 0x0A) {
                    var slice = Data(state.lineBuffer[..<newlineIndex])
                    if slice.last == 0x0D {
                        slice.removeLast()
                    }
                    state.lineBuffer.removeSubrange(...newlineIndex)
                    if let decoded = String(data: slice, encoding: .utf8) {
                        lines.append(decoded)
                        state.collectedLines.append(decoded)
                    }
                }
                if flushRemainder && !state.lineBuffer.isEmpty {
                    var remainder = state.lineBuffer
                    if remainder.last == 0x0D {
                        remainder.removeLast()
                    }
                    state.lineBuffer.removeAll()
                    if let decoded = String(data: remainder, encoding: .utf8) {
                        lines.append(decoded)
                        state.collectedLines.append(decoded)
                    }
                }
                return lines
            }

            for line in linesToEmit {
                onOutputLine(line)
            }
        }

        @Sendable
        func completeIfReady() {
            enum Resolution {
                case cancelled(CheckedContinuation<HomebrewCommandResult, Error>)
                case success(CheckedContinuation<HomebrewCommandResult, Error>, HomebrewCommandResult)
            }
            let resolution: Resolution? = stateMutex.withLock { state in
                guard state.pipeClosed,
                      state.processTerminated,
                      let continuation = state.continuation else {
                    return nil
                }
                state.continuation = nil
                if state.wasCancelled {
                    return .cancelled(continuation)
                }
                let result = HomebrewCommandResult(
                    exitCode: state.terminationStatus,
                    output: state.collectedLines.joined(separator: "\n")
                )
                return .success(continuation, result)
            }
            switch resolution {
            case let .cancelled(continuation):
                continuation.resume(throwing: CancellationError())
            case let .success(continuation, result):
                continuation.resume(returning: result)
            case nil:
                break
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldCancelImmediately = stateMutex.withLock { state -> Bool in
                    state.continuation = continuation
                    return state.wasCancelled || Task.isCancelled
                }
                if shouldCancelImmediately {
                    readHandle.readabilityHandler = nil
                    try? readHandle.close()
                    try? pipe.fileHandleForWriting.close()
                    let cont = stateMutex.withLock { state -> CheckedContinuation<HomebrewCommandResult, Error>? in
                        state.wasCancelled = true
                        let pending = state.continuation
                        state.continuation = nil
                        return pending
                    }
                    cont?.resume(throwing: CancellationError())
                    return
                }

                readHandle.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        emitCompletedLines(from: Data(), flushRemainder: true)
                        stateMutex.withLock { state in
                            state.pipeClosed = true
                        }
                        completeIfReady()
                    } else {
                        emitCompletedLines(from: chunk, flushRemainder: false)
                    }
                }

                process.terminationHandler = { finishedProcess in
                    stateMutex.withLock { state in
                        state.processTerminated = true
                        state.terminationStatus = finishedProcess.terminationStatus
                    }
                    completeIfReady()
                }

                let launchAborted = stateMutex.withLock { state -> Bool in
                    if state.wasCancelled || Task.isCancelled {
                        state.wasCancelled = true
                        return true
                    }
                    state.started = true
                    return false
                }
                if launchAborted {
                    readHandle.readabilityHandler = nil
                    try? readHandle.close()
                    try? pipe.fileHandleForWriting.close()
                    let cont = stateMutex.withLock { state -> CheckedContinuation<HomebrewCommandResult, Error>? in
                        let pending = state.continuation
                        state.continuation = nil
                        return pending
                    }
                    cont?.resume(throwing: CancellationError())
                    return
                }

                do {
                    try process.run()
                    try? pipe.fileHandleForWriting.close()
                } catch {
                    readHandle.readabilityHandler = nil
                    try? readHandle.close()
                    try? pipe.fileHandleForWriting.close()
                    let pending = stateMutex.withLock { state -> CheckedContinuation<HomebrewCommandResult, Error>? in
                        let cont = state.continuation
                        state.continuation = nil
                        return cont
                    }
                    pending?.resume(throwing: error)
                }
            }
        } onCancel: {
            let pidToTerminate = stateMutex.withLock { state -> Int32? in
                state.wasCancelled = true
                return state.started ? process.processIdentifier : nil
            }
            if process.isRunning {
                process.terminate()
            }
            if let pid = pidToTerminate, pid > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
                    let stillWaiting = stateMutex.withLock { !$0.processTerminated || !$0.pipeClosed }
                    guard stillWaiting else { return }
                    _ = Darwin.kill(pid, SIGKILL)
                    readHandle.readabilityHandler = nil
                    try? readHandle.close()
                    let pending = stateMutex.withLock { state -> CheckedContinuation<HomebrewCommandResult, Error>? in
                        let cont = state.continuation
                        state.continuation = nil
                        return cont
                    }
                    pending?.resume(throwing: CancellationError())
                }
            } else {
                readHandle.readabilityHandler = nil
                try? readHandle.close()
                let pending = stateMutex.withLock { state -> CheckedContinuation<HomebrewCommandResult, Error>? in
                    let cont = state.continuation
                    state.continuation = nil
                    return cont
                }
                pending?.resume(throwing: CancellationError())
            }
        }
    }
}

public enum HomebrewUpdateScriptBuilder {
    public static func buildApplyScript() -> String {
        let head = #"""
        #!/bin/sh
        set -u

        OLD_PID="$1"
        BREW_BIN="$2"
        MODE="$3"
        FALLBACK_APP="$4"
        LOG_FILE="$5"
        FAILURE_MARKER="$6"
        TARGET_VERSION="$7"

        mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$FAILURE_MARKER")" 2>/dev/null || true
        rm -f "$FAILURE_MARKER"
        exec >>"$LOG_FILE" 2>&1

        json_escape() {
          printf '%s' "$1" | tr '\r\t' '  ' | LC_ALL=C tr -d '\000-\011\013-\037\177' | awk '{
            gsub(/\\/, "\\\\\\\\")
            gsub(/"/, "\\\"")
            if (NR > 1) printf "\\n"
            printf "%s", $0
          }'
        }

        write_failure_marker() {
          CODE="$1"
          TAIL_TEXT="$(tail -n 20 "$LOG_FILE" 2>/dev/null || true)"
          NOW_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")"
          ESC_VER="$(json_escape "$TARGET_VERSION")"
          ESC_LOG="$(json_escape "$LOG_FILE")"
          ESC_TS="$(json_escape "$NOW_TS")"
          ESC_TAIL="$(json_escape "$TAIL_TEXT")"
          printf '{"targetVersion":"%s","exitCode":%s,"logPath":"%s","timestamp":"%s","tail":"%s"}\n' \
            "$ESC_VER" "$CODE" "$ESC_LOG" "$ESC_TS" "$ESC_TAIL" >"$FAILURE_MARKER"
        }

        relaunch_app() {
          if [ -n "$FALLBACK_APP" ] && [ -d "$FALLBACK_APP" ]; then
            /usr/bin/open -a "$FALLBACK_APP" >/dev/null 2>&1 || true
          elif [ -d "/Applications/MacOver.app" ]; then
            /usr/bin/open -a "/Applications/MacOver.app" >/dev/null 2>&1 || true
          fi
        }

        echo "=== MacOver Homebrew Update Helper ($(date -u +"%Y-%m-%dT%H:%M:%SZ")) ==="
        WAITED=0
        while kill -0 "$OLD_PID" 2>/dev/null; do
          if [ "$WAITED" -ge 300 ]; then
            echo "Timed out waiting for MacOver (PID $OLD_PID) to exit."
            write_failure_marker 124
            rm -f "$0"
            exit 1
          fi
          sleep 0.2
          WAITED=$((WAITED + 1))
        done

        if [ "$MODE" = "upgrade" ]; then
          "$BREW_BIN" upgrade --cask MakeDieOrz/tap/macover
        else
          "$BREW_BIN" install --cask --force MakeDieOrz/tap/macover
        fi
        STATUS=$?

        if [ "$STATUS" -eq 0 ]; then
        """#
        let resignLines = LocalCodeSigningManager.buildShellAutoResignSnippet()
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : "  \($0)" }
            .joined(separator: "\n")
        let tail = #"""
          echo "Homebrew apply succeeded; launching /Applications/MacOver.app"
          OPEN_OUTPUT="$(/usr/bin/open -a "/Applications/MacOver.app" 2>&1)"
          OPEN_STATUS=$?
          if [ "$OPEN_STATUS" -ne 0 ]; then
            echo "Failed to relaunch /Applications/MacOver.app (exit $OPEN_STATUS): $OPEN_OUTPUT"
            echo "Note: For ad-hoc builds, macOS Gatekeeper may require Fix-MacOver.command or opening /Applications."
            write_failure_marker "$OPEN_STATUS"
            STATUS="$OPEN_STATUS"
          fi
        else
          echo "Homebrew apply failed with exit code $STATUS"
          write_failure_marker "$STATUS"
          relaunch_app
        fi

        rm -f "$0"
        exit "$STATUS"
        """#
        return head + "\n" + resignLines + "\n" + tail
    }
}

public enum HomebrewUpdateRunner {
    private struct StepRequest {
        let step: String
        let executablePath: String
        let arguments: [String]
        let environment: [String: String]
    }

    public static func isUntrustedTapOutput(_ output: String) -> Bool {
        let lower = output.lowercased()
        return lower.contains("untrusted tap") || lower.contains("brew trust")
    }

    @concurrent
    public static func trustCask(
        snapshot: HomebrewEnvironmentSnapshot,
        executor: any HomebrewProcessExecutor = LiveHomebrewProcessExecutor(),
        onStageChange: @escaping @Sendable (HomebrewUpdateStage) -> Void,
        onLogLine: @escaping @Sendable (String) -> Void
    ) async throws {
        guard let brewPath = snapshot.brewPath, let brewPrefix = snapshot.brewPrefix else {
            throw HomebrewUpdateError.brewUnavailable
        }
        let env = HomebrewProcessEnvironment.build(brewPrefix: brewPrefix)
        onStageChange(.trustingCask)
        let result = try await runStep(
            StepRequest(
                step: "brew trust",
                executablePath: brewPath,
                arguments: ["trust", "--cask", HomebrewUpdaterConfig.fullCaskName],
                environment: env
            ),
            executor: executor,
            onLogLine: onLogLine
        )
        if result.exitCode != 0 {
            throw HomebrewUpdateError.commandFailed(
                step: "brew trust",
                exitCode: result.exitCode,
                tail: tailLines(from: result.output)
            )
        }
    }

    @concurrent
    public static func prepareUpdate(
        snapshot: HomebrewEnvironmentSnapshot,
        targetVersion: String,
        executor: any HomebrewProcessExecutor = LiveHomebrewProcessExecutor(),
        fileManager: FileManager = .default,
        onStageChange: @escaping @Sendable (HomebrewUpdateStage) -> Void,
        onLogLine: @escaping @Sendable (String) -> Void
    ) async throws -> HomebrewPreparedInstall {
        guard let brewPath = snapshot.brewPath, let brewPrefix = snapshot.brewPrefix else {
            throw HomebrewUpdateError.brewUnavailable
        }
        guard snapshot.isApplicationsWritable else {
            throw HomebrewUpdateError.applicationsNotWritable
        }
        try validateNoConflictingBinaryLink(brewPrefix: brewPrefix, fileManager: fileManager)

        let env = HomebrewProcessEnvironment.build(brewPrefix: brewPrefix)
        let tapRepoURL = HomebrewCaskParser.tapRepositoryURL(brewPrefix: brewPrefix, fileManager: fileManager)

        if !fileManager.fileExists(atPath: tapRepoURL.path) {
            onStageChange(.tappingRepository)
            let tapResult = try await runStep(
                StepRequest(
                    step: "brew tap",
                    executablePath: brewPath,
                    arguments: ["tap", HomebrewUpdaterConfig.tapName],
                    environment: env
                ),
                executor: executor,
                onLogLine: onLogLine
            )
            if tapResult.exitCode != 0 {
                throw HomebrewUpdateError.commandFailed(
                    step: "brew tap",
                    exitCode: tapResult.exitCode,
                    tail: tailLines(from: tapResult.output)
                )
            }
        } else {
            onStageChange(.syncingTap)
            let gitResult = try await runStep(
                StepRequest(
                    step: "git pull",
                    executablePath: "/usr/bin/git",
                    arguments: ["-C", tapRepoURL.path, "pull", "--ff-only"],
                    environment: env
                ),
                executor: executor,
                onLogLine: onLogLine
            )
            if gitResult.exitCode != 0 {
                let updateEnv = HomebrewProcessEnvironment.build(
                    brewPrefix: brewPrefix,
                    includeNoAutoUpdate: false
                )
                let updateResult = try await runStep(
                    StepRequest(
                        step: "brew update",
                        executablePath: brewPath,
                        arguments: ["update"],
                        environment: updateEnv
                    ),
                    executor: executor,
                    onLogLine: onLogLine
                )
                if updateResult.exitCode != 0 {
                    throw HomebrewUpdateError.commandFailed(
                        step: "brew update",
                        exitCode: updateResult.exitCode,
                        tail: tailLines(from: updateResult.output)
                    )
                }
            }
        }

        try Task.checkCancellation()
        onStageChange(.checkingTapVersion)

        let caskURL = HomebrewCaskParser.tapCaskFileURL(brewPrefix: brewPrefix, fileManager: fileManager)
        let caskSource = try? String(contentsOf: caskURL, encoding: .utf8)
        let parsedVersion = caskSource.flatMap { HomebrewCaskParser.parseVersion(from: $0) }
        guard let tapVersion = parsedVersion,
              GitHubReleaseUpdateParser.hasValidSemver(tapVersion),
              !MacOverVersionComparator.isNewer(targetVersion, than: tapVersion) else {
            throw HomebrewUpdateError.tapVersionLagging(expected: targetVersion, found: parsedVersion)
        }

        try Task.checkCancellation()
        onStageChange(.downloadingPackage)

        let fetchResult = try await runStep(
            StepRequest(
                step: "brew fetch",
                executablePath: brewPath,
                arguments: ["fetch", "--cask", "--retry", HomebrewUpdaterConfig.fullCaskName],
                environment: env
            ),
            executor: executor,
            onLogLine: onLogLine
        )
        if fetchResult.exitCode != 0 {
            if isUntrustedTapOutput(fetchResult.output) {
                throw HomebrewUpdateError.tapTrustRequired(caskName: HomebrewUpdaterConfig.fullCaskName)
            }
            throw HomebrewUpdateError.commandFailed(
                step: "brew fetch",
                exitCode: fetchResult.exitCode,
                tail: tailLines(from: fetchResult.output)
            )
        }

        let mode: HomebrewApplyMode = snapshot.isManagedByHomebrew ? .upgrade : .install
        return HomebrewPreparedInstall(
            brewPath: brewPath,
            brewPrefix: brewPrefix,
            mode: mode,
            environment: env,
            targetVersion: targetVersion
        )
    }

    public static func launchDetachedApplyHelper(
        prepared: HomebrewPreparedInstall,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        fallbackAppPath: String = Bundle.main.bundleURL.path,
        scriptURL: URL = HomebrewUpdaterConfig.defaultHelperScriptURL,
        logURL: URL = HomebrewUpdaterConfig.defaultLogURL,
        failureMarkerURL: URL = HomebrewUpdaterConfig.defaultFailureMarkerURL,
        fileManager: FileManager = .default
    ) throws {
        let scriptParent = scriptURL.deletingLastPathComponent()
        let logParent = logURL.deletingLastPathComponent()
        let markerParent = failureMarkerURL.deletingLastPathComponent()

        try fileManager.createDirectory(at: scriptParent, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: logParent, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: markerParent, withIntermediateDirectories: true)

        let helperArgs = [
            scriptURL.path,
            String(currentPID),
            prepared.brewPath,
            prepared.mode.rawValue,
            fallbackAppPath,
            logURL.path,
            failureMarkerURL.path,
            prepared.targetVersion
        ]

        for arg in helperArgs where Shell.containsControlCharacters(arg) {
            throw HomebrewUpdateError.helperLaunchFailed("Helper argument contains invalid control characters.")
        }

        let scriptContent = HomebrewUpdateScriptBuilder.buildApplyScript()
        try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let spawner = Process()
        spawner.executableURL = URL(fileURLWithPath: "/bin/sh")
        spawner.arguments = [
            "-c",
            "nohup \"$1\" \"$2\" \"$3\" \"$4\" \"$5\" \"$6\" \"$7\" \"$8\" >/dev/null 2>&1 </dev/null &",
            "_"
        ] + helperArgs
        spawner.environment = prepared.environment
        spawner.standardInput = FileHandle.nullDevice
        spawner.standardOutput = FileHandle.nullDevice
        spawner.standardError = FileHandle.nullDevice

        do {
            try spawner.run()
            spawner.waitUntilExit()
        } catch {
            throw HomebrewUpdateError.helperLaunchFailed(error.localizedDescription)
        }

        if spawner.terminationStatus != 0 {
            throw HomebrewUpdateError.helperLaunchFailed(
                "Detached helper launcher exited with status \(spawner.terminationStatus)."
            )
        }
    }

    static func validateNoConflictingBinaryLink(
        brewPrefix: String,
        fileManager: FileManager
    ) throws {
        let prefixURL = URL(fileURLWithPath: brewPrefix, isDirectory: true)
        let binDirURL = prefixURL.appendingPathComponent("bin", isDirectory: true)
        let targetBinaryURL = binDirURL.appendingPathComponent(HomebrewUpdaterConfig.cliBinaryName)

        var binDirStat = Darwin.stat()
        if Darwin.lstat(binDirURL.path, &binDirStat) == 0 {
            if !fileManager.isWritableFile(atPath: binDirURL.path) {
                throw HomebrewUpdateError.binaryPathConflict(path: targetBinaryURL.path)
            }
        } else if fileManager.fileExists(atPath: prefixURL.path),
                  !fileManager.isWritableFile(atPath: prefixURL.path) {
            throw HomebrewUpdateError.binaryPathConflict(path: targetBinaryURL.path)
        }

        var st = Darwin.stat()
        guard Darwin.lstat(targetBinaryURL.path, &st) == 0 else {
            return
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK,
              let destination = try? fileManager.destinationOfSymbolicLink(atPath: targetBinaryURL.path) else {
            throw HomebrewUpdateError.binaryPathConflict(path: targetBinaryURL.path)
        }

        let resolvedDest = URL(fileURLWithPath: destination, relativeTo: binDirURL)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let allowedAppBinary = URL(fileURLWithPath: HomebrewUpdaterConfig.caskBinaryTargetPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let allowedCaskroomPrefix = prefixURL
            .appendingPathComponent("Caskroom/\(HomebrewUpdaterConfig.caskToken)", isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path + "/"

        if resolvedDest != allowedAppBinary && !resolvedDest.hasPrefix(allowedCaskroomPrefix) {
            throw HomebrewUpdateError.binaryPathConflict(path: targetBinaryURL.path)
        }
    }

    private static func runStep(
        _ request: StepRequest,
        executor: any HomebrewProcessExecutor,
        onLogLine: @escaping @Sendable (String) -> Void
    ) async throws -> HomebrewCommandResult {
        onLogLine("$ \(request.executablePath) \(request.arguments.joined(separator: " "))")
        do {
            return try await executor.run(
                executablePath: request.executablePath,
                arguments: request.arguments,
                environment: request.environment,
                onOutputLine: onLogLine
            )
        } catch is CancellationError {
            throw HomebrewUpdateError.cancelled
        } catch let error as HomebrewUpdateError {
            throw error
        } catch {
            throw HomebrewUpdateError.commandFailed(
                step: request.step,
                exitCode: -1,
                tail: error.localizedDescription
            )
        }
    }

    private static func tailLines(from output: String, maxLines: Int = 12) -> String {
        let lines = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(maxLines)
            .map(String.init)
        return lines.joined(separator: "\n")
    }
}
