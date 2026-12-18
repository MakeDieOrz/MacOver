//
//  SecureContainerFS.swift
//  PlayCoverCore
//

import Darwin
import Foundation

public enum SecureContainerFSError: Error, LocalizedError {
    case symlinkOrNonDirectory(String)
    case invalidPathComponent(String)

    public var errorDescription: String? {
        switch self {
        case let .symlinkOrNonDirectory(name):
            return "Refused to traverse symlink or non-directory container component: \(name)"
        case let .invalidPathComponent(name):
            return "Invalid container path component: \(name)"
        }
    }
}

/// Descriptor-pinned container filesystem operations using `O_RDONLY | O_DIRECTORY | O_NOFOLLOW`,
/// `openat`, `fstatat(..., AT_SYMLINK_NOFOLLOW)`, and `unlinkat` so guest-controlled symlinks inside
/// app containers can never redirect host reads, writes, or deletions outside container boundaries.
public enum SecureContainerFS {
    private static let maxTraversalDepth = 64

    public static func isValidRelativeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    public static func openDirectoryNoFollow(at url: URL) throws -> Int32? {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            return fd
        }
        let err = errno
        if err == ENOENT {
            return nil
        }
        if err == ELOOP || err == ENOTDIR {
            throw SecureContainerFSError.symlinkOrNonDirectory(url.lastPathComponent)
        }
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
    }

    public static func openDirectoryNoFollow(parentFD: Int32, name: String) throws -> Int32? {
        guard isValidRelativeComponent(name) else {
            throw SecureContainerFSError.invalidPathComponent(name)
        }
        let fd = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            return fd
        }
        let err = errno
        if err == ENOENT {
            return nil
        }
        if err == ELOOP || err == ENOTDIR {
            throw SecureContainerFSError.symlinkOrNonDirectory(name)
        }
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
    }

    public static func ensureDirectoryNoFollow(
        parentFD: Int32,
        name: String,
        mode: mode_t = 0o755
    ) throws -> Int32 {
        guard isValidRelativeComponent(name) else {
            throw SecureContainerFSError.invalidPathComponent(name)
        }
        if Darwin.mkdirat(parentFD, name, mode) != 0 {
            let err = errno
            if err != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
            }
        }
        guard let fd = try openDirectoryNoFollow(parentFD: parentFD, name: name) else {
            throw POSIXError(.ENOENT)
        }
        return fd
    }

    @discardableResult
    public static func withDirectoryNoFollow<T>(
        under rootURL: URL,
        relativeDirectories: [String] = [],
        createMissing: Bool = false,
        _ body: (Int32) throws -> T
    ) throws -> T? {
        guard var currentFD = try openDirectoryNoFollow(at: rootURL) else {
            return nil
        }
        var closedCurrent = false
        defer {
            if !closedCurrent {
                _ = Darwin.close(currentFD)
            }
        }

        var rootStat = Darwin.stat()
        guard Darwin.fstat(currentFD, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw SecureContainerFSError.symlinkOrNonDirectory(rootURL.lastPathComponent)
        }

        for component in relativeDirectories {
            let nextFD: Int32
            if createMissing {
                nextFD = try ensureDirectoryNoFollow(parentFD: currentFD, name: component)
            } else {
                guard let opened = try openDirectoryNoFollow(parentFD: currentFD, name: component) else {
                    return nil
                }
                nextFD = opened
            }
            _ = Darwin.close(currentFD)
            currentFD = nextFD

            var st = Darwin.stat()
            guard Darwin.fstat(currentFD, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR else {
                _ = Darwin.close(currentFD)
                closedCurrent = true
                throw SecureContainerFSError.symlinkOrNonDirectory(component)
            }
            if st.st_dev != rootStat.st_dev {
                _ = Darwin.close(currentFD)
                closedCurrent = true
                throw SecureContainerFSError.symlinkOrNonDirectory(component)
            }
        }

        return try body(currentFD)
    }

    @discardableResult
    public static func unlinkRelativeFile(
        under rootURL: URL,
        relativeDirectories: [String],
        fileName: String
    ) throws -> Bool {
        guard isValidRelativeComponent(fileName) else {
            throw SecureContainerFSError.invalidPathComponent(fileName)
        }
        let unlinked: Bool? = try withDirectoryNoFollow(
            under: rootURL,
            relativeDirectories: relativeDirectories,
            createMissing: false
        ) { dirFD in
            var st = Darwin.stat()
            if Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                let err = errno
                if err == ENOENT {
                    return false
                }
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
            }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                throw SecureContainerFSError.symlinkOrNonDirectory(fileName)
            }
            if Darwin.unlinkat(dirFD, fileName, 0) != 0 {
                let err = errno
                if err == ENOENT {
                    return false
                }
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
            }
            return true
        }
        return unlinked ?? false
    }

    public static func listEntryNames(dirFD: Int32) throws -> [String] {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE)
        }
        guard let stream = Darwin.fdopendir(dupFD) else {
            let err = errno
            _ = Darwin.close(dupFD)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
        }
        defer { _ = Darwin.closedir(stream) }
        Darwin.rewinddir(stream)

        var names: [String] = []
        while let entry = Darwin.readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            names.append(name)
        }
        return names
    }

    public static func lstatEntry(inDirFD dirFD: Int32, name: String) -> Darwin.stat? {
        var st = Darwin.stat()
        guard Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return nil
        }
        return st
    }

    public static func clearDirectoryChildren(
        inDirFD dirFD: Int32,
        rootDevice: dev_t,
        preservingNames: Set<String> = [],
        preservingPrefixes: [String] = [],
        depth: Int = 0
    ) throws {
        let names = try listEntryNames(dirFD: dirFD)
        var firstError: Error?
        for name in names {
            if preservingNames.contains(name) || preservingPrefixes.contains(where: { name.hasPrefix($0) }) {
                continue
            }
            do {
                try removeEntry(inDirFD: dirFD, name: name, rootDevice: rootDevice, depth: depth + 1)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    public static func removeEntry(
        inDirFD dirFD: Int32,
        name: String,
        rootDevice: dev_t,
        depth: Int = 0
    ) throws {
        guard isValidRelativeComponent(name) else {
            return
        }
        guard depth <= maxTraversalDepth else {
            throw POSIXError(.ELOOP)
        }

        var st = Darwin.stat()
        if Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT {
                return
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFDIR {
            guard st.st_dev == rootDevice else {
                return
            }
            let childFD = Darwin.openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if childFD < 0 {
                let err = errno
                if err == ENOENT {
                    return
                }
                if err == ELOOP || err == ENOTDIR {
                    if Darwin.unlinkat(dirFD, name, 0) != 0 && errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
                    }
                    return
                }
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
            }
            var openedStat = Darwin.stat()
            let statOK = Darwin.fstat(childFD, &openedStat) == 0
            if !statOK || (openedStat.st_mode & S_IFMT) != S_IFDIR || openedStat.st_dev != rootDevice {
                _ = Darwin.close(childFD)
                return
            }
            do {
                try clearDirectoryChildren(inDirFD: childFD, rootDevice: rootDevice, depth: depth)
                _ = Darwin.close(childFD)
            } catch {
                _ = Darwin.close(childFD)
                throw error
            }
            if Darwin.unlinkat(dirFD, name, AT_REMOVEDIR) != 0 {
                let err = errno
                if err != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
                }
            }
        } else {
            if Darwin.unlinkat(dirFD, name, 0) != 0 {
                let err = errno
                if err != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EACCES)
                }
            }
        }
    }

    public static func clearAppContainer(at containerRoot: URL) throws {
        let containerFD: Int32
        do {
            guard let opened = try openDirectoryNoFollow(at: containerRoot) else {
                return
            }
            containerFD = opened
        } catch SecureContainerFSError.symlinkOrNonDirectory {
            return
        }
        defer { _ = Darwin.close(containerFD) }

        let dataFD: Int32
        do {
            guard let opened = try openDirectoryNoFollow(parentFD: containerFD, name: "Data") else {
                return
            }
            dataFD = opened
        } catch SecureContainerFSError.symlinkOrNonDirectory {
            return
        }
        defer { _ = Darwin.close(dataFD) }

        var dataStat = Darwin.stat()
        guard Darwin.fstat(dataFD, &dataStat) == 0,
              (dataStat.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let rootDevice = dataStat.st_dev

        let topNames = try listEntryNames(dirFD: dataFD)
        let preservedShells: Set<String> = ["Documents", "tmp", "SystemData"]
        let libShells: Set<String> = ["Caches", "Application Support", "Preferences"]
        var firstError: Error?

        for name in topNames {
            if name == ".DS_Store" || name.hasPrefix(".com.apple.containermanager") {
                continue
            }
            guard let st = lstatEntry(inDirFD: dataFD, name: name) else {
                continue
            }
            let fileType = st.st_mode & S_IFMT
            do {
                if preservedShells.contains(name) {
                    if fileType == S_IFDIR && st.st_dev == rootDevice {
                        if let shellFD = try openDirectoryNoFollow(parentFD: dataFD, name: name) {
                            defer { _ = Darwin.close(shellFD) }
                            var shellStat = Darwin.stat()
                            if Darwin.fstat(shellFD, &shellStat) == 0,
                               shellStat.st_dev == rootDevice {
                                try clearDirectoryChildren(
                                    inDirFD: shellFD,
                                    rootDevice: rootDevice,
                                    preservingNames: [".DS_Store"],
                                    preservingPrefixes: [".com.apple.containermanager"]
                                )
                            }
                        }
                    } else if fileType == S_IFLNK {
                        try removeEntry(inDirFD: dataFD, name: name, rootDevice: rootDevice)
                    } else {
                        throw SecureContainerFSError.symlinkOrNonDirectory(name)
                    }
                } else if name == "Library" {
                    if fileType == S_IFDIR && st.st_dev == rootDevice {
                        if let libFD = try openDirectoryNoFollow(parentFD: dataFD, name: "Library") {
                            defer { _ = Darwin.close(libFD) }
                            var libStat = Darwin.stat()
                            if Darwin.fstat(libFD, &libStat) == 0,
                               libStat.st_dev == rootDevice {
                                try clearLibraryDirectory(
                                    libFD: libFD,
                                    rootDevice: rootDevice,
                                    libShells: libShells
                                )
                            }
                        }
                    } else if fileType == S_IFLNK {
                        try removeEntry(inDirFD: dataFD, name: name, rootDevice: rootDevice)
                    } else {
                        throw SecureContainerFSError.symlinkOrNonDirectory(name)
                    }
                } else {
                    try removeEntry(inDirFD: dataFD, name: name, rootDevice: rootDevice)
                }
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }

        if let firstError {
            throw firstError
        }
    }

    private static func clearLibraryDirectory(
        libFD: Int32,
        rootDevice: dev_t,
        libShells: Set<String>
    ) throws {
        let libNames = try listEntryNames(dirFD: libFD)
        var firstError: Error?
        for libName in libNames {
            if libName == ".DS_Store" {
                continue
            }
            guard let libStat = lstatEntry(inDirFD: libFD, name: libName) else {
                continue
            }
            let fileType = libStat.st_mode & S_IFMT
            do {
                if libShells.contains(libName) {
                    if fileType == S_IFDIR && libStat.st_dev == rootDevice {
                        if let shellFD = try openDirectoryNoFollow(parentFD: libFD, name: libName) {
                            defer { _ = Darwin.close(shellFD) }
                            var openedStat = Darwin.stat()
                            if Darwin.fstat(shellFD, &openedStat) == 0,
                               openedStat.st_dev == rootDevice {
                                try clearDirectoryChildren(
                                    inDirFD: shellFD,
                                    rootDevice: rootDevice,
                                    preservingNames: [".DS_Store"],
                                    preservingPrefixes: [".com.apple.containermanager"]
                                )
                            }
                        }
                    } else if fileType == S_IFLNK {
                        try removeEntry(inDirFD: libFD, name: libName, rootDevice: rootDevice)
                    } else {
                        throw SecureContainerFSError.symlinkOrNonDirectory(libName)
                    }
                } else {
                    try removeEntry(inDirFD: libFD, name: libName, rootDevice: rootDevice)
                }
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }
}
