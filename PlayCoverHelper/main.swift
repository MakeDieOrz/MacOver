import Darwin
import Foundation
import PlayCoverCore
import PlayCoverSandbox

private func runContainerRepairCLI(arguments: [String]) -> Int32 {
    func value(after flag: String) -> String? {
        guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else {
            return nil
        }
        return arguments[idx + 1]
    }

    guard let path = value(after: "--repair-container"),
          let userHome = value(after: "--user-home"),
          let uidStr = value(after: "--uid"),
          let gidStr = value(after: "--gid"),
          let managedApps = value(after: "--managed-apps"),
          let uidRaw = UInt32(uidStr),
          let gidRaw = UInt32(gidStr),
          uidRaw > 0 else {
        fputs("PlayCoverHelper: invalid --repair-container arguments.\n", stderr)
        return 64
    }

    guard let validatedHome = HelperSecurityValidator.homeDirectory(forUID: uid_t(uidRaw)),
          validatedHome == URL(fileURLWithPath: userHome).standardizedFileURL.path else {
        fputs("PlayCoverHelper: invalid user home directory.\n", stderr)
        return 65
    }

    var homeStat = Darwin.stat()
    guard Darwin.lstat(validatedHome, &homeStat) == 0,
          (homeStat.st_mode & S_IFMT) == S_IFDIR,
          homeStat.st_uid == uidRaw else {
        fputs("PlayCoverHelper: target uid does not match user home owner.\n", stderr)
        return 77
    }

    do {
        try HelperSecurityValidator.repairContainerPermissionsSecurely(
            at: path,
            userHomeRoot: validatedHome,
            ownerUID: uid_t(uidRaw),
            ownerGID: gid_t(gidRaw),
            managedAppsDirectory: URL(fileURLWithPath: managedApps, isDirectory: true),
            requireContainerRoot: true
        )
        return 0
    } catch {
        fputs("PlayCoverHelper: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

if CommandLine.arguments.contains("--repair-container") {
    exit(runContainerRepairCLI(arguments: CommandLine.arguments))
}

let helperService = PlayCoverHelperService()
let listener = NSXPCListener(machServiceName: DualTrackPrivilegeEscalator.helperMachServiceName)
if let requirement = HelperSecurityValidator.clientCodeSigningRequirement() {
    listener.setConnectionCodeSigningRequirement(requirement)
}
listener.delegate = helperService
listener.resume()
RunLoop.current.run()
