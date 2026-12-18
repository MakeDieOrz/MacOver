import Darwin
import Foundation
import Security

public struct LocalSigningIdentity: Codable, Equatable, Sendable {
    public let sha1: String
    public let commonName: String

    public init(sha1: String, commonName: String) {
        self.sha1 = sha1
        self.commonName = commonName
    }
}

public enum LocalSigningState: Equatable, Sendable {
    case notConfigured
    case certificateReadyNeedsResign(sha1: String)
    case active(sha1: String)
}

public struct LocalSigningStatusSnapshot: Equatable, Sendable {
    public let state: LocalSigningState
    public let identitySHA1: String?
    public let appPath: String
    public let appSignatureSummary: String
    public let isAppSignedWithLocalCert: Bool
    public let isAppWritable: Bool

    public init(
        state: LocalSigningState,
        identitySHA1: String?,
        appPath: String,
        appSignatureSummary: String,
        isAppSignedWithLocalCert: Bool,
        isAppWritable: Bool
    ) {
        self.state = state
        self.identitySHA1 = identitySHA1
        self.appPath = appPath
        self.appSignatureSummary = appSignatureSummary
        self.isAppSignedWithLocalCert = isAppSignedWithLocalCert
        self.isAppWritable = isAppWritable
    }
}

public enum LocalCodeSigningError: Error, LocalizedError, Equatable, Sendable {
    case invalidAppPath(String)
    case appNotWritable(String)
    case opensslFailed(String)
    case keychainImportFailed(String)
    case trustSetupFailed(String)
    case certificateNotFound
    case codesignFailed(String)
    case verificationFailed(String)
    case removeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAppPath(let path):
            return "Invalid MacOver application bundle path '\(path)'."
        case .appNotWritable(let path):
            return "Application bundle '\(path)' is read-only (copy MacOver.app to /Applications first)."
        case .opensslFailed(let detail):
            return "Failed to generate local code signing certificate: \(detail)"
        case .keychainImportFailed(let detail):
            return "Failed to import local signing identity into login keychain: \(detail)"
        case .trustSetupFailed(let detail):
            return "Failed to trust local certificate for code signing: \(detail)"
        case .certificateNotFound:
            return "Local signing certificate '\(LocalCodeSigningManager.certificateCommonName)' was not found."
        case .codesignFailed(let detail):
            return "Failed to re-sign MacOver bundle: \(detail)"
        case .verificationFailed(let detail):
            return "Re-signed MacOver bundle failed deep signature verification: \(detail)"
        case .removeFailed(let detail):
            return "Failed to remove local signing certificate: \(detail)"
        }
    }
}

public struct LocalSigningCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

public protocol LocalSigningCommandExecuting: Sendable {
    func run(executablePath: String, arguments: [String]) throws -> LocalSigningCommandResult
    func run(executablePath: String, arguments: [String], stdin: Data?) throws -> LocalSigningCommandResult
}

extension LocalSigningCommandExecuting {
    public func run(
        executablePath: String,
        arguments: [String],
        stdin: Data?
    ) throws -> LocalSigningCommandResult {
        try run(executablePath: executablePath, arguments: arguments)
    }
}

public struct LiveLocalSigningExecutor: LocalSigningCommandExecuting {
    public init() {}

    public func run(executablePath: String, arguments: [String]) throws -> LocalSigningCommandResult {
        try run(executablePath: executablePath, arguments: arguments, stdin: nil)
    }

    public func run(
        executablePath: String,
        arguments: [String],
        stdin: Data?
    ) throws -> LocalSigningCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = Shell.sanitizedBaseEnvironment()
        let stdinPipe = stdin != nil ? Pipe() : nil
        process.standardInput = stdinPipe ?? FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        if let stdinPipe, let stdin {
            try stdinPipe.fileHandleForWriting.write(contentsOf: stdin)
            try? stdinPipe.fileHandleForWriting.close()
        }
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(bytes: outData, encoding: .utf8) ?? ""
        return LocalSigningCommandResult(exitCode: process.terminationStatus, output: text)
    }
}

public enum LocalCodeSigningManager {
    public static let certificateCommonName = "MakeDieOrz Local Signer"
    public static let legacyCertificateCommonNames = ["MacOver Local Signer"]
    public static let organizationName = "MakeDieOrz Local Machine"
    public static let appBundleIdentifier = "app.makedie.MacOver"
    public static let defaultAppPath = "/Applications/MacOver.app"
    public static let preLaunchResignGuardEnvKey = "MACOVER_PRELAUNCH_RESIGN_DONE"
    public static let lastAutoResignStampDefaultsKey = "macover.localSigning.lastAutoResignStamp"

    public enum PreLaunchResignOutcome: Equatable, Sendable {
        case skipped
        case resignedAndReexecuted
        case failed(String)
    }

    public static func isCurrentProcessSignedWithLocalCert() -> Bool {
        var selfCode: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode,
              let info = SecCodeHelper.signingInfo(for: staticCode),
              let summary = info.certificateSubjectSummaries.first else {
            return false
        }
        return ([certificateCommonName] + legacyCertificateCommonNames).contains(summary)
    }

    public static func hasLocalSigningCertificateCandidateInKeychain() -> Bool {
        for name in [certificateCommonName] + legacyCertificateCommonNames {
            let query: [String: Any] = [
                kSecClass as String: kSecClassCertificate,
                kSecMatchSubjectContains as String: name,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnRef as String: kCFBooleanFalse as Any
            ]
            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess {
                return true
            }
        }
        return false
    }

    public static func bundleAutoResignStamp(
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        fileManager: FileManager = .default
    ) -> String {
        let resolvedInfo = infoDictionary ?? bundle.infoDictionary
        let shortVer = (resolvedInfo?["CFBundleShortVersionString"] as? String) ?? "0"
        let buildVer = (resolvedInfo?["CFBundleVersion"] as? String) ?? "0"
        let exeURL = bundle.executableURL
            ?? bundle.bundleURL.appendingPathComponent("Contents/MacOS/MacOver")
        let attrs = try? fileManager.attributesOfItem(atPath: exeURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return "\(shortVer)-\(buildVer)-\(Int64(mtime))-\(size)"
    }

    public static func shouldAutoResignOnStartup(
        status: LocalSigningStatusSnapshot,
        runningBundlePath: String,
        currentStamp: String,
        lastAttemptedStamp: String?
    ) -> Bool {
        guard case .certificateReadyNeedsResign = status.state,
              status.isAppWritable,
              !currentStamp.isEmpty,
              currentStamp != lastAttemptedStamp else {
            return false
        }
        let normalizedRunning = URL(fileURLWithPath: runningBundlePath).standardizedFileURL.path
        let normalizedTarget = URL(fileURLWithPath: status.appPath).standardizedFileURL.path
        return normalizedRunning == normalizedTarget && normalizedTarget.hasPrefix("/Applications/")
    }

    @discardableResult
    public static func performPreLaunchAutoResignIfNeeded(
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        runningBundlePath: String? = nil,
        executablePath executablePathOverride: String? = nil,
        isWritable: ((String) -> Bool)? = nil,
        isAlreadyReexeced: () -> Bool = { getenv(preLaunchResignGuardEnvKey) != nil },
        clearReexecGuard: () -> Void = { unsetenv(preLaunchResignGuardEnvKey) },
        isCurrentProcessSigned: () -> Bool = { isCurrentProcessSignedWithLocalCert() },
        hasKeychainCandidate: () -> Bool = { hasLocalSigningCertificateCandidateInKeychain() },
        inspectStatus: (String) -> LocalSigningStatusSnapshot = { appPath in
            inspectStatus(appPath: appPath)
        },
        resignApp: (String) throws -> Void = { appPath in
            try resignApp(at: appPath)
        },
        reexec: (String) -> Int32 = { executablePath in
            setenv(preLaunchResignGuardEnvKey, "1", 1)
            return executablePath.withCString { cPath in
                Darwin.execv(cPath, CommandLine.unsafeArgv)
            }
        }
    ) -> PreLaunchResignOutcome {
        if isAlreadyReexeced() {
            clearReexecGuard()
            return .skipped
        }

        let runningPath = (runningBundlePath ?? bundle.bundleURL.path)
        let normalizedRunning = URL(fileURLWithPath: runningPath).standardizedFileURL.path
        let writableCheck = isWritable ?? { path in fileManager.isWritableFile(atPath: path) }
        guard normalizedRunning.hasPrefix("/Applications/"),
              normalizedRunning.hasSuffix(".app"),
              writableCheck(normalizedRunning) else {
            return .skipped
        }

        if isCurrentProcessSigned() {
            return .skipped
        }

        let stamp = bundleAutoResignStamp(
            bundle: bundle,
            infoDictionary: infoDictionary,
            fileManager: fileManager
        )
        let lastStamp = userDefaults.string(forKey: lastAutoResignStampDefaultsKey)
        guard !stamp.isEmpty, stamp != lastStamp else {
            return .skipped
        }

        guard hasKeychainCandidate() else {
            return .skipped
        }

        let status = inspectStatus(normalizedRunning)
        guard shouldAutoResignOnStartup(
            status: status,
            runningBundlePath: normalizedRunning,
            currentStamp: stamp,
            lastAttemptedStamp: lastStamp
        ) else {
            return .skipped
        }

        // Persist the attempt stamp before resigning so failure or re-exec can never loop.
        userDefaults.set(stamp, forKey: lastAutoResignStampDefaultsKey)
        userDefaults.synchronize()

        do {
            try resignApp(normalizedRunning)
            let updated = inspectStatus(normalizedRunning)
            guard updated.isAppSignedWithLocalCert else {
                return .failed("Re-signed app did not report active local certificate.")
            }
            let targetExecutable = executablePathOverride
                ?? (bundle.executableURL
                    ?? bundle.bundleURL.appendingPathComponent("Contents/MacOS/MacOver")).path
            let rc = reexec(targetExecutable)
            if rc != 0 {
                let errNum = errno
                clearReexecGuard()
                return .failed("Pre-launch re-exec failed with errno \(errNum).")
            }
            return .resignedAndReexecuted
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public static var defaultLoginKeychainPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Keychains/login.keychain-db")
            .path
    }

    public static func designatedRequirement(forIdentitySHA1 sha1: String) -> String {
        let upper = sha1.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return "=designated => identifier \"\(appBundleIdentifier)\" and certificate leaf = H\"\(upper)\""
    }

    public static func isValidSHA1(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 40 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
        }
    }

    public static func parseIdentitySHA1(
        fromFindIdentityOutput output: String,
        commonName: String = certificateCommonName,
        requireTrusted: Bool = true
    ) -> String? {
        let quotedName = "\"\(commonName)\""
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.contains(quotedName) else { continue }
            if requireTrusted, line.contains("CSSMERR_TP_") || line.contains("(CSSMERR_") {
                continue
            }
            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            if let sha = tokens.first(where: { isValidSHA1($0) }) {
                return sha.uppercased()
            }
        }
        return nil
    }

    public static func parseCodesignAuthority(
        from output: String
    ) -> (authorities: [String], isAdHoc: Bool) {
        var authorities: [String] = []
        var isAdHoc = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Authority=") {
                authorities.append(String(line.dropFirst("Authority=".count)))
            } else if line.hasPrefix("Signature=adhoc") || line == "Signature=adhoc" {
                isAdHoc = true
            }
        }
        return (authorities, isAdHoc)
    }

    public static func findLocalSigningIdentity(
        keychainPath: String? = nil,
        requireTrusted: Bool = true,
        executor: any LocalSigningCommandExecuting = LiveLocalSigningExecutor()
    ) -> LocalSigningIdentity? {
        var args = ["find-identity"]
        if requireTrusted {
            args.append("-v")
        }
        args.append(contentsOf: ["-p", "codesigning"])
        if let keychainPath, !keychainPath.isEmpty {
            args.append(keychainPath)
        }
        guard let result = try? executor.run(executablePath: "/usr/bin/security", arguments: args),
              result.exitCode == 0 else {
            return nil
        }
        for name in [certificateCommonName] + legacyCertificateCommonNames {
            if let sha1 = parseIdentitySHA1(
                fromFindIdentityOutput: result.output,
                commonName: name,
                requireTrusted: requireTrusted
            ) {
                return LocalSigningIdentity(sha1: sha1, commonName: name)
            }
        }
        return nil
    }

    public static func inspectStatus(
        appPath: String = defaultAppPath,
        keychainPath: String? = nil,
        requireTrusted: Bool = true,
        executor: any LocalSigningCommandExecuting = LiveLocalSigningExecutor(),
        fileManager: FileManager = .default
    ) -> LocalSigningStatusSnapshot {
        let identity = findLocalSigningIdentity(
            keychainPath: keychainPath,
            requireTrusted: requireTrusted,
            executor: executor
        )
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: appPath, isDirectory: &isDir) && isDir.boolValue
        let isWritable = exists && fileManager.isWritableFile(atPath: appPath)

        var summary = "unsigned"
        var signedWithLocal = false
        let recognizedNames = [certificateCommonName] + legacyCertificateCommonNames
        if exists,
           let sigRes = try? executor.run(executablePath: "/usr/bin/codesign", arguments: ["-dvv", appPath]),
           sigRes.exitCode == 0 {
            let parsed = parseCodesignAuthority(from: sigRes.output)
            if let matchedAuth = parsed.authorities.first(where: { recognizedNames.contains($0) }) {
                signedWithLocal = true
                summary = matchedAuth
            } else if let firstAuth = parsed.authorities.first {
                summary = firstAuth
            } else if parsed.isAdHoc {
                summary = "ad-hoc"
            } else {
                summary = "signed"
            }
        } else if !exists {
            summary = "not found"
        }

        let state: LocalSigningState
        if let identity {
            state = signedWithLocal ? .active(sha1: identity.sha1) : .certificateReadyNeedsResign(sha1: identity.sha1)
        } else {
            state = .notConfigured
        }

        return LocalSigningStatusSnapshot(
            state: state,
            identitySHA1: identity?.sha1,
            appPath: appPath,
            appSignatureSummary: summary,
            isAppSignedWithLocalCert: signedWithLocal,
            isAppWritable: isWritable
        )
    }

    @discardableResult
    public static func setupLocalCertificate(
        keychainPath: String = defaultLoginKeychainPath,
        trustForCodeSigning: Bool = true,
        executor: any LocalSigningCommandExecuting = LiveLocalSigningExecutor(),
        fileManager: FileManager = .default
    ) throws -> LocalSigningIdentity {
        if let existing = findLocalSigningIdentity(
            keychainPath: keychainPath,
            requireTrusted: trustForCodeSigning,
            executor: executor
        ) {
            return existing
        }

        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("macover-local-cert-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("openssl.cnf")
        let keyURL = tempDir.appendingPathComponent("local-signer.key")
        let certURL = tempDir.appendingPathComponent("local-signer.cer")
        let p12URL = tempDir.appendingPathComponent("local-signer.p12")
        let passFileURL = tempDir.appendingPathComponent("p12-pass.txt")

        let opensslConfig = """
        [ req ]
        default_bits = 2048
        prompt = no
        default_md = sha256
        distinguished_name = dn
        x509_extensions = v3_codesign

        [ dn ]
        CN = \(certificateCommonName)
        O = \(organizationName)

        [ v3_codesign ]
        basicConstraints = critical, CA:FALSE
        keyUsage = critical, digitalSignature
        extendedKeyUsage = critical, codeSigning
        subjectKeyIdentifier = hash
        """
        try Data(opensslConfig.utf8).write(to: configURL, options: .atomic)

        let reqRes = try executor.run(
            executablePath: "/usr/bin/openssl",
            arguments: [
                "req", "-x509",
                "-newkey", "rsa:2048",
                "-nodes", "-sha256",
                "-days", "3650",
                "-config", configURL.path,
                "-keyout", keyURL.path,
                "-out", certURL.path
            ]
        )
        guard reqRes.exitCode == 0 else {
            throw LocalCodeSigningError.opensslFailed(condensedTail(reqRes.output))
        }

        let password = randomHexString(byteCount: 16)
        fileManager.createFile(
            atPath: passFileURL.path,
            contents: Data((password + "\n").utf8),
            attributes: [.posixPermissions: 0o600]
        )

        let pkcsRes = try executor.run(
            executablePath: "/usr/bin/openssl",
            arguments: [
                "pkcs12", "-export",
                "-inkey", keyURL.path,
                "-in", certURL.path,
                "-out", p12URL.path,
                "-passout", "file:\(passFileURL.path)"
            ]
        )
        guard pkcsRes.exitCode == 0 else {
            throw LocalCodeSigningError.opensslFailed(condensedTail(pkcsRes.output))
        }

        let escapeSecurityArg: (String) throws -> String = { value in
            guard !value.contains("\n"), !value.contains("\r"), !value.contains("\0") else {
                throw LocalCodeSigningError.keychainImportFailed(
                    "Rejected control characters in interactive security argument"
                )
            }
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        let securityImportScript = try [
            "import",
            escapeSecurityArg(p12URL.path),
            "-k",
            escapeSecurityArg(keychainPath),
            "-P",
            escapeSecurityArg(password),
            "-T",
            escapeSecurityArg("/usr/bin/codesign"),
            "-T",
            escapeSecurityArg("/usr/bin/security")
        ].joined(separator: " ") + "\n"
        let importRes = try executor.run(
            executablePath: "/usr/bin/security",
            arguments: ["-i"],
            stdin: Data(securityImportScript.utf8)
        )
        guard importRes.exitCode == 0 else {
            throw LocalCodeSigningError.keychainImportFailed(condensedTail(importRes.output))
        }

        if trustForCodeSigning {
            let trustRes = try executor.run(
                executablePath: "/usr/bin/security",
                arguments: [
                    "add-trusted-cert",
                    "-r", "trustRoot",
                    "-p", "codeSign",
                    "-k", keychainPath,
                    certURL.path
                ]
            )
            guard trustRes.exitCode == 0 else {
                throw LocalCodeSigningError.trustSetupFailed(condensedTail(trustRes.output))
            }
        }

        guard let created = findLocalSigningIdentity(
            keychainPath: keychainPath,
            requireTrusted: trustForCodeSigning,
            executor: executor
        ) else {
            throw LocalCodeSigningError.certificateNotFound
        }
        return created
    }

    public static func resignApp(
        at appPath: String = defaultAppPath,
        identitySHA1: String? = nil,
        keychainPath: String? = nil,
        executor: any LocalSigningCommandExecuting = LiveLocalSigningExecutor(),
        fileManager: FileManager = .default
    ) throws {
        var st = Darwin.stat()
        guard Darwin.lstat(appPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              appPath.hasSuffix(".app") else {
            throw LocalCodeSigningError.invalidAppPath(appPath)
        }
        guard fileManager.isWritableFile(atPath: appPath) else {
            throw LocalCodeSigningError.appNotWritable(appPath)
        }

        let resolvedSHA1: String
        if let identitySHA1, isValidSHA1(identitySHA1) {
            resolvedSHA1 = identitySHA1.uppercased()
        } else if let found = findLocalSigningIdentity(keychainPath: keychainPath, executor: executor) {
            resolvedSHA1 = found.sha1
        } else {
            throw LocalCodeSigningError.certificateNotFound
        }

        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("macover-resign-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: tempDir) }

        let entURL = tempDir.appendingPathComponent("entitlements.plist")
        let extractedEnt = try? executor.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", "-", "--xml", appPath]
        )
        let entXML: String
        if let output = extractedEnt?.output,
           let plistRange = output.range(of: "<?xml"),
           output[plistRange.lowerBound...].contains("</plist>") {
            entXML = String(output[plistRange.lowerBound...])
        } else {
            entXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
            \t<key>com.apple.security.automation.apple-events</key>
            \t<true/>
            </dict>
            </plist>
            """
        }
        try Data(entXML.utf8).write(to: entURL, options: .atomic)

        Shell.clearExtendedAttributes(at: URL(fileURLWithPath: appPath))

        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        let nestedTargets = [
            "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate",
            "Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app",
            "Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc",
            "Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc",
            "Contents/Frameworks/Sparkle.framework",
            "Contents/Library/HelperTools/PlayCoverHelper",
            "Contents/MacOS/macover-mcp",
            "Contents/MacOS/macover-cli"
        ]

        // Preserve PlayTools.framework, AKInterface.bundle, and CoverUseBridge.dylib signatures
        // so injected iOS container binaries maintain CI stamp parity.
        for relativePath in nestedTargets {
            let targetURL = appURL.appendingPathComponent(relativePath)
            guard fileManager.fileExists(atPath: targetURL.path) else { continue }
            var signArgs = ["--force", "--sign", resolvedSHA1]
            if let keychainPath, !keychainPath.isEmpty {
                signArgs.append(contentsOf: ["--keychain", keychainPath])
            }
            signArgs.append(targetURL.path)
            let res = try executor.run(executablePath: "/usr/bin/codesign", arguments: signArgs)
            guard res.exitCode == 0 else {
                throw LocalCodeSigningError.codesignFailed("\(relativePath): \(condensedTail(res.output))")
            }
        }

        var outerArgs = [
            "--force",
            "--sign", resolvedSHA1,
            "--entitlements", entURL.path,
            "--requirements", designatedRequirement(forIdentitySHA1: resolvedSHA1)
        ]
        if let keychainPath, !keychainPath.isEmpty {
            outerArgs.append(contentsOf: ["--keychain", keychainPath])
        }
        outerArgs.append(appPath)

        let outerRes = try executor.run(executablePath: "/usr/bin/codesign", arguments: outerArgs)
        guard outerRes.exitCode == 0 else {
            throw LocalCodeSigningError.codesignFailed(condensedTail(outerRes.output))
        }

        let verifyRes = try executor.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "--verbose=2", appPath]
        )
        guard verifyRes.exitCode == 0 else {
            throw LocalCodeSigningError.verificationFailed(condensedTail(verifyRes.output))
        }
    }

    public static func removeLocalCertificate(
        keychainPath: String = defaultLoginKeychainPath,
        executor: any LocalSigningCommandExecuting = LiveLocalSigningExecutor()
    ) throws {
        guard let existing = findLocalSigningIdentity(
            keychainPath: keychainPath,
            requireTrusted: false,
            executor: executor
        ) else {
            throw LocalCodeSigningError.certificateNotFound
        }
        let res = try executor.run(
            executablePath: "/usr/bin/security",
            arguments: ["delete-certificate", "-Z", existing.sha1, keychainPath]
        )
        guard res.exitCode == 0 else {
            throw LocalCodeSigningError.removeFailed(condensedTail(res.output))
        }
    }

    public static func buildShellAutoResignSnippet() -> String {
        let findCmd = "/usr/bin/security find-identity -v -p codesigning 2>/dev/null"
        let awkExpr = #"!/CSSMERR_TP_/ && /"(MakeDieOrz|MacOver) Local Signer"/ { print $2; exit }"#
        let shaValidation = "printf '%s' \"$RAW_SIGNER_SHA\" | grep -Eq '^[0-9A-Fa-f]{40}$'"
        return """
        RAW_SIGNER_SHA="$(\(findCmd) | awk '\(awkExpr)')"
        if \(shaValidation) && [ -d "/Applications/MacOver.app" ]; then
          echo "Found local signer certificate ($RAW_SIGNER_SHA); re-signing /Applications/MacOver.app..."
          /usr/bin/xattr -cr "/Applications/MacOver.app" 2>/dev/null || true
          if [ -x "/Applications/MacOver.app/Contents/MacOS/macover-cli" ]; then
            if ! "/Applications/MacOver.app/Contents/MacOS/macover-cli" local-sign apply \\
              --app "/Applications/MacOver.app" --quiet; then
              echo "Warning: automatic local re-sign failed; TCC permissions may prompt until re-signed."
            fi
          fi
        fi
        """
    }

    private static func randomHexString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func condensedTail(_ raw: String) -> String {
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if lines.isEmpty {
            return "exit code non-zero with no output"
        }
        return lines.suffix(4).joined(separator: " | ")
    }
}
