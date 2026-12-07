import Foundation
import PlayCoverCore
import Security
import ServiceManagement
import Synchronization

public enum DualTrackPrivilegeEscalator {
    public static let helperMachServiceName = "app.makedie.MacOver.Helper"
    public static let helperDaemonPlistName = "app.makedie.MacOver.Helper.plist"

    public static func selectTrack(
        macOS13OrNewer: Bool,
        hasDeveloperIDTeam: Bool,
        hasEmbeddedHelperPlist: Bool
    ) -> PrivilegeEscalationTrack {
        if macOS13OrNewer && hasDeveloperIDTeam && hasEmbeddedHelperPlist {
            return .xpcHelper
        }
        return .appleScriptGUI
    }

    public static func activeTrack(bundle: Bundle = .main) -> PrivilegeEscalationTrack {
        selectTrack(
            macOS13OrNewer: true,
            hasDeveloperIDTeam: currentProcessHasDeveloperIDTeam(),
            hasEmbeddedHelperPlist: embeddedHelperDaemonPlistExists(in: bundle)
        )
    }

    public static func embeddedHelperDaemonPlistExists(in bundle: Bundle = .main) -> Bool {
        let daemonURL = bundle.bundleURL
            .appendingPathComponent("Contents/Library/LaunchDaemons", isDirectory: true)
            .appendingPathComponent(helperDaemonPlistName)
        let toolURL = bundle.bundleURL
            .appendingPathComponent("Contents/Library/HelperTools/PlayCoverHelper")
        let fm = FileManager.default
        return fm.fileExists(atPath: daemonURL.path) && fm.isExecutableFile(atPath: toolURL.path)
    }

    public static func hasDeveloperIDIdentity(teamIdentifier: String?, leafCommonName: String?) -> Bool {
        guard let teamID = teamIdentifier, !teamID.isEmpty,
              let commonName = leafCommonName else {
            return false
        }
        return commonName.hasPrefix("Developer ID Application:")
    }

    public static func currentProcessHasDeveloperIDTeam() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let selfCode = code else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticSelf = staticCode else {
            return false
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticSelf,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        ) == errSecSuccess,
        let info = infoCF as? [String: Any],
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
        !teamID.isEmpty else {
            return false
        }

        let devIDRequirementString =
            "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */" as CFString
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(devIDRequirementString, SecCSFlags(), &requirement) == errSecSuccess,
              let devIDRequirement = requirement else {
            return false
        }
        return SecStaticCodeCheckValidity(staticSelf, SecCSFlags(), devIDRequirement) == errSecSuccess
    }

    public static func shellSingleQuoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    public static func appleScriptEscaped(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    public static func buildAppleScriptPrivilegeCommand(binary: String, arguments: [String]) -> String {
        let shellCommand = ([binary] + arguments)
            .map { shellSingleQuoted($0) }
            .joined(separator: " ")
        return "do shell script \"\(appleScriptEscaped(shellCommand))\" with administrator privileges"
    }

    public static func defaultManagedAppsDirectory(userHomeRoot: String) -> URL {
        URL(fileURLWithPath: userHomeRoot)
            .appendingPathComponent("Library/Containers/app.makedie.MacOver/Applications", isDirectory: true)
    }

    public static func helperToolURL(bundle: Bundle = .main) -> URL {
        bundle.bundleURL
            .appendingPathComponent("Contents/Library/HelperTools/PlayCoverHelper")
    }

    public static func repairContainerPermissions(
        at path: String,
        managedAppsDirectory: URL? = nil,
        bundle: Bundle = .main
    ) async throws {
        let userHomeRoot = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let effectiveManagedApps = (managedAppsDirectory ?? defaultManagedAppsDirectory(userHomeRoot: userHomeRoot))
            .standardizedFileURL
        guard let validatedPath = HelperSecurityValidator.validateContainerPath(
            path,
            userHomeRoot: userHomeRoot,
            requireExisting: true,
            managedAppsDirectory: effectiveManagedApps,
            requireContainerRoot: true
        ) else {
            throw PlayCoverError.privilegeEscalationFailed("Refused permission repair for invalid container path.")
        }

        switch activeTrack(bundle: bundle) {
        case .xpcHelper:
            try await callXPCHelper { proxy, done in
                proxy.repairContainerPermissions(at: validatedPath, completion: done)
            }
        case .appleScriptGUI:
            // Prefer in-process descriptor-pinned repair first (no symlink traversal); only
            // escalate via AppleScript if an ownership/permission error prevents local repair.
            do {
                try HelperSecurityValidator.repairContainerPermissionsSecurely(
                    at: validatedPath,
                    userHomeRoot: userHomeRoot,
                    managedAppsDirectory: effectiveManagedApps,
                    requireContainerRoot: true
                )
            } catch let error as PlayCoverError {
                // Never escalate security rejections (symlinks, hardlinks, depth limits, invalid paths)
                // to a root-privileged helper command.
                throw error
            } catch {
                let toolURL = helperToolURL(bundle: bundle)
                guard FileManager.default.isExecutableFile(atPath: toolURL.path) else {
                    throw PlayCoverError.privilegeEscalationFailed(
                        "Privileged container repair helper is unavailable."
                    )
                }
                let uid = Darwin.getuid()
                let gid = Darwin.getgid()
                try await executeAppleScriptAdminCommand(
                    binary: toolURL.path,
                    arguments: [
                        "--repair-container",
                        validatedPath,
                        "--user-home",
                        userHomeRoot,
                        "--uid",
                        String(uid),
                        "--gid",
                        String(gid),
                        "--managed-apps",
                        effectiveManagedApps.path
                    ]
                )
            }
        }
    }

    public static func manageTCCPermissions(for bundleID: String, reset: Bool) async throws {
        guard HelperSecurityValidator.validateGuestBundleIdentifier(bundleID) else {
            throw PlayCoverError.privilegeEscalationFailed(
                "Refused TCC change for invalid or reserved bundle identifier."
            )
        }
        guard reset else { return }

        switch activeTrack() {
        case .xpcHelper:
            try await callXPCHelper { proxy, done in
                proxy.manageTCCPermissions(for: bundleID, reset: true, completion: done)
            }
        case .appleScriptGUI:
            try await executeAppleScriptAdminCommand(
                binary: "/usr/bin/tccutil",
                arguments: ["reset", "All", bundleID]
            )
        }
    }

    private static func callXPCHelper(
        _ invoke: @escaping (PlayCoverHelperProtocol, @escaping (NSError?) -> Void) -> Void
    ) async throws {
        let service = SMAppService.daemon(plistName: helperDaemonPlistName)
        if service.status != .enabled {
            try service.register()
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NSXPCConnection(machServiceName: helperMachServiceName, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: PlayCoverHelperProtocol.self)

            let resumed = Mutex(false)
            func finish(_ result: Result<Void, Error>) {
                let shouldResume = resumed.withLock { didResume -> Bool in
                    guard !didResume else { return false }
                    didResume = true
                    return true
                }
                guard shouldResume else { return }
                connection.invalidate()
                continuation.resume(with: result)
            }

            connection.invalidationHandler = {
                finish(.failure(PlayCoverError.privilegeEscalationFailed(
                    "Privileged helper XPC connection invalidated."
                )))
            }
            connection.interruptionHandler = {
                finish(.failure(PlayCoverError.privilegeEscalationFailed(
                    "Privileged helper XPC connection interrupted."
                )))
            }
            connection.resume()

            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                finish(.failure(error))
            }) as? PlayCoverHelperProtocol else {
                finish(.failure(PlayCoverError.privilegeEscalationFailed(
                    "Failed to obtain PlayCoverHelperProtocol proxy."
                )))
                return
            }

            invoke(proxy) { error in
                if let error {
                    finish(.failure(error))
                } else {
                    finish(.success(()))
                }
            }
        }
    }

    public static func executeAppleScriptAdminCommand(binary: String, arguments: [String]) async throws {
        let source = buildAppleScriptPrivilegeCommand(binary: binary, arguments: arguments)
        try await MainActor.run {
            guard let script = NSAppleScript(source: source) else {
                throw PlayCoverError.appleScriptFailed("Failed to initialize NSAppleScript.")
            }
            var errorInfo: NSDictionary?
            script.executeAndReturnError(&errorInfo)
            if let errorInfo {
                let message = (errorInfo[NSAppleScript.errorMessage] as? String)
                    ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                    ?? "Administrator authentication canceled or failed."
                throw PlayCoverError.privilegeEscalationFailed(message)
            }
        }
    }
}
