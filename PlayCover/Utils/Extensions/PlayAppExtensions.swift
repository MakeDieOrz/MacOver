//
//  PlayAppExtensions.swift
//  PlayCover
//
//  Created by TheMoonThatRises on 10/2/23.
//

import Darwin
import Foundation
import PlayCoverCore

nonisolated extension PlayApp {
    private static func isUnixSocketAcceptingConnections(at path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
            return false
        }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }

        let flags = Darwin.fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in utf8.enumerated() {
                rawBuf[idx] = byte
            }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 {
            return true
        }
        return errno == EINPROGRESS
    }

    func loadDiscordIPC() {
        guard self.container.doesExist() else { return }

        releaseDiscordIPC()

        guard self.settings.settings.discordActivity.enable else {
            return
        }

        let userTmpURL = FileManager.default.temporaryDirectory
        var linkedCount = 0

        do {
            try SecureContainerFS.withDirectoryNoFollow(
                under: self.container.containerUrl,
                relativeDirectories: ["Data", "tmp"],
                createMissing: true
            ) { tmpFD in
                for ipcPort in 0..<10 {
                    let socketPath = userTmpURL.appendingPathComponent("discord-ipc-\(ipcPort)").path
                    guard Self.isUnixSocketAcceptingConnections(at: socketPath) else {
                        continue
                    }
                    let linkName = "discord-ipc-\(ipcPort)"
                    if Darwin.symlinkat(socketPath, tmpFD, linkName) == 0 {
                        linkedCount += 1
                    } else {
                        let posixErr = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        print("failed to link discord ipc \(linkName): \(posixErr)")
                    }
                }
            }
        } catch {
            print("failed to create discord ipc directory: \(error)")
            return
        }

        if linkedCount > 0 {
            print("Successfully linked \(linkedCount) discordipc socket(s) for \(self.info.bundleIdentifier)")
        } else {
            print("Unable to link discordipc for \(self.info.bundleIdentifier)")
        }
    }

    func releaseDiscordIPC() {
        guard self.container.doesExist() else { return }

        do {
            try SecureContainerFS.withDirectoryNoFollow(
                under: self.container.containerUrl,
                relativeDirectories: ["Data", "tmp"],
                createMissing: false
            ) { tmpFD in
                let names = try SecureContainerFS.listEntryNames(dirFD: tmpFD)
                for name in names where name.range(
                    of: "^discord-ipc-[0-9]+$",
                    options: .regularExpression
                ) != nil {
                    guard let st = SecureContainerFS.lstatEntry(inDirFD: tmpFD, name: name),
                          (st.st_mode & S_IFMT) != S_IFDIR else {
                        continue
                    }
                    if Darwin.unlinkat(tmpFD, name, 0) != 0 && errno != ENOENT {
                        print("failed to remove discord ipc \(name): errno=\(errno)")
                    }
                }
            }
        } catch {
            print("failed to release discord ipc: \(error)")
        }
    }

    func ensureAliasUpToDate() {
        let fm = FileManager.default
        if let existingTarget = try? fm.destinationOfSymbolicLink(atPath: aliasURL.path),
           existingTarget == url.path {
            return
        }
        createAlias()
    }

    func createAlias() {
        guard Shell.isValidBundleIdentifier(info.bundleIdentifier) else {
            return
        }
        let aliasDirPath = PlayApp.aliasDirectory.standardizedFileURL.path
        let aliasDirPrefix = aliasDirPath.hasSuffix("/") ? aliasDirPath : (aliasDirPath + "/")
        guard aliasURL.standardizedFileURL.path.hasPrefix(aliasDirPrefix) else {
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: PlayApp.aliasDirectory.path,
                                                    withIntermediateDirectories: true,
                                                    attributes: nil)
            var st = Darwin.stat()
            if Darwin.lstat(aliasURL.path, &st) == 0 {
                try FileManager.default.removeItem(at: aliasURL)
            }
            try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: url)
        } catch {
            PlayCoverDiagnostics.log(error.localizedDescription)
        }
    }

    func removeAlias() {
        FileManager.default.delete(at: aliasURL)
    }
}
