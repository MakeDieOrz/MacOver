//
//  Macho.swift
//  PlayCover
//

import Darwin
import Foundation
import MachO
import PlayCoverCore
import Synchronization

@_silgen_name("_dyld_shared_cache_contains_path")
private func dyldSharedCacheContainsPath(_ path: UnsafePointer<CChar>) -> Bool

public enum MachoCodeSigner {
    private struct SignerHooks {
        var verifySignature: @Sendable (URL) throws -> Void = { url in
            try Shell.verifyAppSignature(url, validateResources: false)
        }
        var signBinary: @Sendable (URL) throws -> Void = { url in
            try MachoCodeSigner.runCodesign(["-fs-", url.path])
        }
    }

    private static let hooks = Mutex<SignerHooks>(SignerHooks())

    public static var verifySignature: @Sendable (URL) throws -> Void {
        get { hooks.withLock { $0.verifySignature } }
        set { hooks.withLock { $0.verifySignature = newValue } }
    }

    public static var signBinary: @Sendable (URL) throws -> Void {
        get { hooks.withLock { $0.signBinary } }
        set { hooks.withLock { $0.signBinary = newValue } }
    }

    private static func runCodesign(_ arguments: [String]) throws {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = arguments
        process.environment = Shell.sanitizedBaseEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        try process.run()
        try? pipe.fileHandleForWriting.close()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let output = String(data: data, encoding: .utf8) ?? ""
            throw PlayCoverError.shellExecutionFailed(
                binary: "/usr/bin/codesign",
                status: process.terminationStatus,
                output: output
            )
        }
    }
}

public enum MachoCapacityError: LocalizedError {
    case insufficientLoadCommandSpace(needed: Int, available: Int)

    public var errorDescription: String? {
        switch self {
        case let .insufficientLoadCommandSpace(needed, available):
            return "Insufficient Mach-O load command padding (needed \(needed) bytes, available \(available) bytes)."
        }
    }
}

public class Macho {
    public struct SliceContext {
        public var headerWindow: Data
        public let originalWindowCount: Int
        public let sliceOffset: UInt64
        public let sliceSize: UInt64
        public let isFat: Bool

        public init(
            headerWindow: Data,
            originalWindowCount: Int,
            sliceOffset: UInt64,
            sliceSize: UInt64,
            isFat: Bool
        ) {
            self.headerWindow = headerWindow
            self.originalWindowCount = originalWindowCount
            self.sliceOffset = sliceOffset
            self.sliceSize = sliceSize
            self.isFat = isFat
        }
    }

    private static let verifiedStampsLock = Mutex<[String: FileStatStamp]>([:])
    private static let proxyDylibLocks = Mutex<[String: NSLock]>([:])

    private static let allDylibLoadCommands: Set<UInt32> = [
        UInt32(LC_LOAD_DYLIB),
        LC_LOAD_WEAK_DYLIB,
        UInt32(LC_REEXPORT_DYLIB),
        UInt32(LC_LOAD_UPWARD_DYLIB)
    ]

    private static func withProxyDylibLock<T>(for path: String, _ body: () throws -> T) rethrows -> T {
        let lock = proxyDylibLocks.withLock { locks -> NSLock in
            if let existing = locks[path] {
                return existing
            }
            let created = NSLock()
            locks[path] = created
            return created
        }
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static func invalidateStamp(for url: URL) {
        verifiedStampsLock.withLock {
            _ = $0.removeValue(forKey: url.path)
        }
    }

    private static func preadExactData(fd: Int32, offset: UInt64, count: Int) throws -> Data {
        if count <= 0 {
            return Data()
        }
        var data = Data(count: count)
        var done = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else {
                throw PlayCoverError.appCorrupted
            }
            while done < count {
                let rc = Darwin.pread(fd, base.advanced(by: done), count - done, off_t(offset) + off_t(done))
                if rc < 0 {
                    if errno == EINTR { continue }
                    throw PlayCoverError.appCorrupted
                }
                if rc == 0 {
                    break
                }
                done += rc
            }
        }
        if done < count {
            data.count = done
        }
        return data
    }

    private static func readMachHeader64(from data: Data) throws -> (header: mach_header_64, shouldSwap: Bool) {
        let headerSize = MemoryLayout<mach_header_64>.size
        guard data.count >= headerSize else {
            throw PlayCoverError.appCorrupted
        }
        var header = try data.extract(mach_header_64.self)
        let shouldSwap = (header.magic == MH_CIGAM_64)
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&header)
        } else if header.magic != MH_MAGIC_64 {
            throw PlayCoverError.appCorrupted
        }
        return (header, shouldSwap)
    }

    private static func writeMachHeader64(_ header: mach_header_64, shouldSwap: Bool, into data: inout Data) {
        var mutableHeader = header
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&mutableHeader)
        }
        let headerSize = MemoryLayout<mach_header_64>.size
        data.replaceSubrange(0..<headerSize, with: Data(bytes: &mutableHeader, count: headerSize))
    }

    private static func extractLoadCommand(
        from data: Data,
        at offset: Int,
        shouldSwap: Bool
    ) throws -> load_command {
        try data.extract(
            load_command.self,
            offset: offset,
            swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil
        )
    }

    internal static func extractDylibCommand(
        from data: Data,
        at offset: Int,
        cmdSize: Int,
        shouldSwap: Bool
    ) throws -> (cmd: dylib_command, path: String) {
        guard cmdSize >= MemoryLayout<dylib_command>.size else {
            throw PlayCoverError.appCorrupted
        }
        let dcmd = try data.extract(
            dylib_command.self,
            offset: offset,
            swap: shouldSwap ? { MachOByteSwap.swapDylibCommand(&$0) } : nil
        )
        let path = String(data: data, offset: offset, commandSize: cmdSize, loadCommandString: dcmd.dylib.name)
        return (dcmd, path)
    }

    private static func makeDylibCommandData(
        cmd: UInt32,
        dylibInfo: dylib,
        path: String,
        shouldSwap: Bool
    ) throws -> Data {
        guard let strData = path.data(using: .utf8) else {
            throw PlayCoverError.appCorrupted
        }
        let fixedSz = MemoryLayout<dylib_command>.size
        let padding = 8 - (strData.count % 8)
        let cmdSz = fixedSz + strData.count + padding
        var info = dylibInfo
        info.name = lc_str(offset: UInt32(fixedSz))
        var command = dylib_command(cmd: cmd, cmdsize: UInt32(cmdSz), dylib: info)
        if shouldSwap {
            MachOByteSwap.swapDylibCommand(&command)
        }
        var out = Data(bytes: &command, count: fixedSz)
        out.append(strData)
        out.append(Data(count: padding))
        return out
    }

    private static func makeCatalystBuildVersionCommand(shouldSwap: Bool) -> Data {
        var catCmd = build_version_command(
            cmd: UInt32(LC_BUILD_VERSION),
            cmdsize: 24,
            platform: UInt32(PLATFORM_MACCATALYST),
            minos: 0x000b0000,
            sdk: 0x000e0000,
            ntools: 0
        )
        if shouldSwap {
            MachOByteSwap.swapBuildVersionCommand(&catCmd)
        }
        return Data(bytes: &catCmd, count: MemoryLayout<build_version_command>.size)
    }

    private static func validateLoadCommandGrowth(
        in binary: Data,
        currentEnd: Int,
        newEnd: Int,
        totalSize: Int?
    ) throws {
        guard newEnd > currentEnd else { return }
        let maxAllowedEnd = try earliestContentOffset(in: binary, totalSize: totalSize)
        let needed = newEnd - currentEnd
        let available = max(0, maxAllowedEnd - currentEnd)
        guard newEnd <= maxAllowedEnd, newEnd <= binary.count else {
            throw MachoCapacityError.insufficientLoadCommandSpace(needed: needed, available: available)
        }
        if binary[currentEnd..<newEnd].contains(where: { $0 != 0 }) {
            throw MachoCapacityError.insufficientLoadCommandSpace(needed: needed, available: 0)
        }
    }

    private static func selectPreferredArm64Slice(
        from candidates: [(offset: UInt64, size: UInt64, subtype: cpu_subtype_t)]
    ) -> (offset: UInt64, size: UInt64)? {
        guard !candidates.isEmpty else { return nil }
        if let arm64All = candidates.first(where: { ($0.subtype & 0x00FF_FFFF) == CPU_SUBTYPE_ARM64_ALL }) {
            return (arm64All.offset, arm64All.size)
        }
        if let nonArm64e = candidates.first(where: { ($0.subtype & 0x00FF_FFFF) != CPU_SUBTYPE_ARM64E }) {
            return (nonArm64e.offset, nonArm64e.size)
        }
        return (candidates[0].offset, candidates[0].size)
    }

    private static func parseFatArm64Slice(
        in initialData: Data,
        totalSize: UInt64,
        validateSliceBounds: Bool,
        loadBytes: ((Int) throws -> Data)? = nil
    ) throws -> (offset: UInt64, size: UInt64)? {
        var fatHeader = try initialData.extract(fat_header.self)
        let fatMagic = fatHeader.magic
        guard fatMagic == FAT_MAGIC || fatMagic == FAT_CIGAM ||
              fatMagic == FAT_MAGIC_64 || fatMagic == FAT_CIGAM_64 else {
            return nil
        }
        let shouldSwap = (fatMagic == FAT_CIGAM || fatMagic == FAT_CIGAM_64)
        let isFat64 = (fatMagic == FAT_MAGIC_64 || fatMagic == FAT_CIGAM_64)
        if shouldSwap {
            MachOByteSwap.swapFatHeader(&fatHeader)
        }
        guard fatHeader.nfat_arch > 0, fatHeader.nfat_arch <= 64 else {
            throw PlayCoverError.failedToStripBinary
        }
        let archOffset = MemoryLayout.size(ofValue: fatHeader)
        let archSize = isFat64 ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
        let (tableBytes, tableOverflow) = UInt64(fatHeader.nfat_arch)
            .multipliedReportingOverflow(by: UInt64(archSize))
        guard !tableOverflow,
              UInt64(archOffset) <= totalSize,
              tableBytes <= totalSize - UInt64(archOffset) else {
            throw PlayCoverError.failedToStripBinary
        }
        let neededFatBytes = archOffset + Int(tableBytes)
        let fatData: Data
        if neededFatBytes <= initialData.count {
            fatData = initialData
        } else if let loadBytes {
            let loaded = try loadBytes(neededFatBytes)
            guard loaded.count >= neededFatBytes else {
                throw PlayCoverError.failedToStripBinary
            }
            fatData = loaded
        } else {
            throw PlayCoverError.failedToStripBinary
        }

        var cursorOffset = archOffset
        var candidates: [(offset: UInt64, size: UInt64, subtype: cpu_subtype_t)] = []
        for _ in 0..<fatHeader.nfat_arch {
            let cputype: cpu_type_t
            let cpusubtype: cpu_subtype_t
            let sliceOffset: UInt64
            let sliceSize: UInt64
            if isFat64 {
                var arch = try fatData.extract(fat_arch_64.self, offset: cursorOffset)
                if shouldSwap { MachOByteSwap.swapFatArch64(&arch) }
                (cputype, cpusubtype, sliceOffset, sliceSize) =
                    (arch.cputype, arch.cpusubtype, arch.offset, arch.size)
            } else {
                var arch = try fatData.extract(fat_arch.self, offset: cursorOffset)
                if shouldSwap { MachOByteSwap.swapFatArch(&arch) }
                (cputype, cpusubtype, sliceOffset, sliceSize) =
                    (arch.cputype, arch.cpusubtype, UInt64(arch.offset), UInt64(arch.size))
            }
            if cputype == CPU_TYPE_ARM64 {
                if validateSliceBounds {
                    guard sliceOffset <= totalSize, sliceSize <= totalSize - sliceOffset else {
                        throw PlayCoverError.failedToStripBinary
                    }
                }
                candidates.append((sliceOffset, sliceSize, cpusubtype))
            }
            cursorOffset += archSize
        }
        guard let selected = selectPreferredArm64Slice(from: candidates) else {
            throw PlayCoverError.failedToStripBinary
        }
        return selected
    }

    public static func inspectArm64Slice(at url: URL, includePadding: Bool = false) throws -> SliceContext {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw PlayCoverError.appCorrupted
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, st.st_size >= Int64(MemoryLayout<mach_header_64>.size) else {
            throw PlayCoverError.appCorrupted
        }
        let totalFileSize = UInt64(st.st_size)

        let initialCount = Int(min(totalFileSize, UInt64(4096)))
        let initial = try preadExactData(fd: fd, offset: 0, count: initialCount)
        guard initial.count >= MemoryLayout<mach_header_64>.size else {
            throw PlayCoverError.appCorrupted
        }

        let fatSelected = try parseFatArm64Slice(
            in: initial,
            totalSize: totalFileSize,
            validateSliceBounds: false
        ) { needed in
            try preadExactData(fd: fd, offset: 0, count: needed)
        }
        let isFat = (fatSelected != nil)
        let sliceOffset = fatSelected?.offset ?? 0
        let sliceSize = fatSelected?.size ?? totalFileSize

        let headerSize = MemoryLayout<mach_header_64>.size
        guard sliceSize >= UInt64(headerSize),
              sliceOffset <= totalFileSize,
              sliceSize <= totalFileSize - sliceOffset else {
            throw PlayCoverError.appCorrupted
        }

        let machHeaderData: Data
        if sliceOffset == 0 {
            machHeaderData = initial
        } else {
            let hdr = try preadExactData(fd: fd, offset: sliceOffset, count: headerSize)
            guard hdr.count >= headerSize else {
                throw PlayCoverError.appCorrupted
            }
            machHeaderData = hdr
        }

        var mh = try machHeaderData.extract(mach_header_64.self)
        if mh.magic == MH_CIGAM_64 {
            MachOByteSwap.swapMachHeader64(&mh)
        } else if mh.magic != MH_MAGIC_64 {
            throw PlayCoverError.appCorrupted
        }

        let minNeeded = UInt64(headerSize) + UInt64(mh.sizeofcmds)
        guard minNeeded <= sliceSize else {
            throw PlayCoverError.appCorrupted
        }

        let initialReadCount = Int(min(sliceSize, max(minNeeded + 64, UInt64(4096))))
        var headerWindow: Data
        if sliceOffset == 0 && initialReadCount <= initial.count {
            headerWindow = Data(initial.prefix(initialReadCount))
        } else {
            let buf = try preadExactData(fd: fd, offset: sliceOffset, count: initialReadCount)
            guard UInt64(buf.count) >= minNeeded else {
                throw PlayCoverError.appCorrupted
            }
            headerWindow = buf
        }

        if includePadding {
            let earliest = try earliestContentOffset(in: headerWindow, totalSize: Int(sliceSize))
            let targetWindowCount = min(earliest, Int(min(sliceSize, minNeeded + 65536)))
            if targetWindowCount > headerWindow.count {
                let expanded = try preadExactData(fd: fd, offset: sliceOffset, count: targetWindowCount)
                if expanded.count == targetWindowCount {
                    headerWindow = expanded
                }
            }
        }

        return SliceContext(
            headerWindow: headerWindow,
            originalWindowCount: headerWindow.count,
            sliceOffset: sliceOffset,
            sliceSize: sliceSize,
            isFat: isFat
        )
    }

    public static func readHeaderSlice(at url: URL) throws -> Data {
        try inspectArm64Slice(at: url).headerWindow
    }

    public static func earliestContentOffset(in binary: Data, totalSize: Int? = nil) throws -> Int {
        let binary = binary.startIndex == 0 ? binary : Data(binary)
        let headerSize = MemoryLayout<mach_header_64>.size
        var earliest = totalSize ?? binary.count

        _ = try iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let lc = try extractLoadCommand(from: binary, at: offset, shouldSwap: shouldSwap)
            if lc.cmd == UInt32(LC_SEGMENT_64) {
                let segSize = MemoryLayout<segment_command_64>.size
                guard offset + segSize <= offset + Int(lc.cmdsize),
                      offset + Int(lc.cmdsize) <= binary.count else {
                    return false
                }
                let seg = try binary.extract(segment_command_64.self,
                                         offset: offset,
                                         swap: shouldSwap ? { MachOByteSwap.swapSegmentCommand64(&$0) } : nil)
                let sectSize = MemoryLayout<section_64>.size
                var sectOffset = offset + segSize
                for _ in 0..<seg.nsects {
                    guard sectOffset + sectSize <= offset + Int(lc.cmdsize) else { break }
                    var sect = try binary.extract(section_64.self, offset: sectOffset)
                    if shouldSwap {
                        MachOByteSwap.swapSection64(&sect)
                    }
                    let sectType = Int32(bitPattern: sect.flags) & SECTION_TYPE
                    if sect.size > 0 &&
                        Int(sect.offset) > headerSize &&
                        sectType != S_ZEROFILL &&
                        sectType != S_GB_ZEROFILL &&
                        sectType != S_THREAD_LOCAL_ZEROFILL {
                        earliest = min(earliest, Int(sect.offset))
                    }
                    sectOffset += sectSize
                }
            } else if [
                UInt32(LC_CODE_SIGNATURE),
                UInt32(LC_SEGMENT_SPLIT_INFO),
                UInt32(LC_FUNCTION_STARTS),
                UInt32(LC_DATA_IN_CODE),
                UInt32(LC_DYLIB_CODE_SIGN_DRS),
                UInt32(LC_LINKER_OPTIMIZATION_HINT),
                UInt32(LC_DYLD_EXPORTS_TRIE),
                UInt32(LC_DYLD_CHAINED_FIXUPS)
            ].contains(lc.cmd) {
                if Int(lc.cmdsize) >= MemoryLayout<linkedit_data_command>.size {
                    let le = try binary.extract(linkedit_data_command.self,
                                            offset: offset,
                                            swap: shouldSwap ? { MachOByteSwap.swapLinkeditDataCommand(&$0) } : nil)
                    if le.datasize > 0 && Int(le.dataoff) > headerSize {
                        earliest = min(earliest, Int(le.dataoff))
                    }
                }
            } else if lc.cmd == UInt32(LC_SYMTAB) {
                if Int(lc.cmdsize) >= MemoryLayout<symtab_command>.size {
                    let sym = try binary.extract(symtab_command.self,
                                             offset: offset,
                                             swap: shouldSwap ? { MachOByteSwap.swapSymtabCommand(&$0) } : nil)
                    if sym.nsyms > 0 && Int(sym.symoff) > headerSize {
                        earliest = min(earliest, Int(sym.symoff))
                    }
                    if sym.strsize > 0 && Int(sym.stroff) > headerSize {
                        earliest = min(earliest, Int(sym.stroff))
                    }
                }
            } else if lc.cmd == UInt32(LC_DYLD_INFO) || lc.cmd == UInt32(LC_DYLD_INFO_ONLY) {
                if Int(lc.cmdsize) >= MemoryLayout<dyld_info_command>.size {
                    let info = try binary.extract(dyld_info_command.self,
                                              offset: offset,
                                              swap: shouldSwap ? { MachOByteSwap.swapDyldInfoCommand(&$0) } : nil)
                    for (off, size) in [
                        (info.rebase_off, info.rebase_size),
                        (info.bind_off, info.bind_size),
                        (info.weak_bind_off, info.weak_bind_size),
                        (info.lazy_bind_off, info.lazy_bind_size),
                        (info.export_off, info.export_size)
                    ] where size > 0 && Int(off) > headerSize {
                        earliest = min(earliest, Int(off))
                    }
                }
            }
            return false
        }
        return earliest
    }

    private static func targetPermissions(for macho: URL) -> Int {
        var st = stat()
        if stat(macho.path, &st) == 0 {
            let perms = Int(st.st_mode & 0o7777)
            if (perms & 0o111) != 0 {
                return perms
            }
        }
        return 0o755
    }

    private static func swapTempFile(_ tempURL: URL, into targetURL: URL, permissions: Int) throws {
        _ = Darwin.chmod(tempURL.path, mode_t(permissions))
        if Darwin.rename(tempURL.path, targetURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        invalidateStamp(for: targetURL)
    }

    private static func writeHeaderPreservingPermissions(
        _ patchedHeader: Data,
        to targetURL: URL,
        targetPerms: Int
    ) throws {
        var outFD = Darwin.open(targetURL.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        if outFD < 0 && errno == EACCES {
            _ = Darwin.chmod(targetURL.path, mode_t(targetPerms | 0o600))
            outFD = Darwin.open(targetURL.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard outFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(outFD) }
        }
        try POSIXFileIO.pwriteAll(fd: outFD, data: patchedHeader, offset: 0)
        _ = Darwin.fchmod(outFD, mode_t(targetPerms))
        if Darwin.close(outFD) != 0 {
            closed = true
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        closed = true
    }

    public static func writePatchedHeaderAtomically(
        patchedHeader: Data,
        sliceContext: SliceContext,
        to macho: URL,
        inPlace: Bool = false
    ) throws {
        let patchedHeader = patchedHeader.startIndex == 0 ? patchedHeader : Data(patchedHeader)
        guard patchedHeader.count == sliceContext.originalWindowCount else {
            throw PlayCoverError.appCorrupted
        }
        _ = try iterateLoadCommands(binary: patchedHeader) { _, _ in false }

        let targetPerms = targetPermissions(for: macho)
        if inPlace && !sliceContext.isFat {
            try writeHeaderPreservingPermissions(patchedHeader, to: macho, targetPerms: targetPerms)
            invalidateStamp(for: macho)
            return
        }

        let fm = FileManager.default
        let parentDir = macho.deletingLastPathComponent()
        let tempURL = parentDir.appendingPathComponent(".\(macho.lastPathComponent).tmp-\(UUID().uuidString)")
        defer {
            _ = Darwin.unlink(tempURL.path)
        }

        if !sliceContext.isFat {
            if Darwin.clonefile(macho.path, tempURL.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                try fm.copyItem(at: macho, to: tempURL)
            }
            try writeHeaderPreservingPermissions(patchedHeader, to: tempURL, targetPerms: targetPerms)
        } else {
            let srcFD = Darwin.open(macho.path, O_RDONLY | O_CLOEXEC)
            guard srcFD >= 0 else {
                throw PlayCoverError.appCorrupted
            }
            defer { _ = Darwin.close(srcFD) }

            let outFD = Darwin.open(
                tempURL.path,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(targetPerms | 0o600)
            )
            guard outFD >= 0 else {
                throw PlayCoverError.failedToStripBinary
            }
            var closedOut = false
            defer {
                if !closedOut { _ = Darwin.close(outFD) }
            }

            try patchedHeader.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try POSIXFileIO.writeAll(fd: outFD, buffer: base, count: raw.count)
            }
            let bodyStart = sliceContext.sliceOffset + UInt64(sliceContext.originalWindowCount)
            var remaining = sliceContext.sliceSize - UInt64(sliceContext.originalWindowCount)
            var readOffset = off_t(bodyStart)
            let chunkSize = 4 * 1024 * 1024
            let copyBuf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
            defer { copyBuf.deallocate() }

            while remaining > 0 {
                let step = Int(min(remaining, UInt64(chunkSize)))
                let n = Darwin.pread(srcFD, copyBuf, step, readOffset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw PlayCoverError.appCorrupted
                }
                try POSIXFileIO.writeAll(fd: outFD, buffer: copyBuf, count: n)
                readOffset += off_t(n)
                remaining -= UInt64(n)
            }
            _ = Darwin.fchmod(outFD, mode_t(targetPerms))
            if Darwin.close(outFD) != 0 {
                closedOut = true
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closedOut = true
        }

        try swapTempFile(tempURL, into: macho, permissions: targetPerms)
    }

    private static func enclosingAppBundle(for macho: URL) -> URL? {
        var cursor = macho.deletingLastPathComponent()
        while cursor.path != "/" && !cursor.path.isEmpty {
            if cursor.pathExtension == "app" {
                return cursor
            }
            let next = cursor.deletingLastPathComponent()
            if next.path == cursor.path { break }
            cursor = next
        }
        return nil
    }

    private static func makeCatalystReexportDylib(installName: String, reexportPath: String) -> Data {
        func dylibCmd(_ cmd: UInt32, _ path: String, timestamp: UInt32) -> Data {
            let info = dylib(name: lc_str(offset: 0), timestamp: timestamp,
                             current_version: 0x00010000, compatibility_version: 0x00010000)
            return (try? makeDylibCommandData(cmd: cmd, dylibInfo: info, path: path, shouldSwap: false)) ?? Data()
        }

        let idCmd = dylibCmd(UInt32(LC_ID_DYLIB), installName, timestamp: 1)
        let reexportCmd = dylibCmd(UInt32(LC_REEXPORT_DYLIB), reexportPath, timestamp: 2)
        let libSysCmd = dylibCmd(UInt32(LC_LOAD_DYLIB), "/usr/lib/libSystem.B.dylib", timestamp: 2)

        let fixedCmdBytes = 152 + 72 + 16 + 16 + 24 + 80 + 24 + 24 + 16 + 16 + 16
        let sizeofcmds = fixedCmdBytes + idCmd.count + reexportCmd.count + libSysCmd.count
        let pageSize = 16384
        var data = Data(count: pageSize + 72)

        func put32s(_ off: Int, _ vals: [UInt32]) {
            for (idx, val) in vals.enumerated() {
                var le = val.littleEndian
                withUnsafeBytes(of: &le) {
                    data.replaceSubrange((off + idx * 4)..<(off + (idx + 1) * 4), with: $0)
                }
            }
        }
        func put64s(_ off: Int, _ vals: [UInt64]) {
            for (idx, val) in vals.enumerated() {
                var le = val.littleEndian
                withUnsafeBytes(of: &le) {
                    data.replaceSubrange((off + idx * 8)..<(off + (idx + 1) * 8), with: $0)
                }
            }
        }
        func putStr16(_ off: Int, _ str: String) {
            let b = Array(str.utf8.prefix(16))
            data.replaceSubrange(off..<(off + b.count), with: b)
        }

        put32s(0, [
            MH_MAGIC_64, UInt32(bitPattern: CPU_TYPE_ARM64), 0, UInt32(MH_DYLIB),
            14, UInt32(sizeofcmds), UInt32(MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL), 0
        ])

        var cur = 32
        let textOff = UInt32(32 + sizeofcmds)
        // 1. LC_SEGMENT_64 (__TEXT + __text)
        put32s(cur, [UInt32(LC_SEGMENT_64), 152])
        putStr16(cur + 8, "__TEXT")
        put64s(cur + 24, [0, UInt64(pageSize), 0, UInt64(pageSize)])
        put32s(cur + 56, [5, 5, 1, 0])
        putStr16(cur + 72, "__text")
        putStr16(cur + 88, "__TEXT")
        put64s(cur + 104, [UInt64(textOff), 0])
        put32s(cur + 120, [textOff, 0, 0, 0, 0x80000400])
        cur += 152

        // 2. LC_SEGMENT_64 (__LINKEDIT)
        put32s(cur, [UInt32(LC_SEGMENT_64), 72])
        putStr16(cur + 8, "__LINKEDIT")
        put64s(cur + 24, [UInt64(pageSize), UInt64(pageSize), UInt64(pageSize), 72])
        put32s(cur + 56, [1, 1, 0, 0])
        cur += 72

        data.replaceSubrange(cur..<(cur + idCmd.count), with: idCmd)
        cur += idCmd.count

        put32s(cur, [UInt32(LC_DYLD_CHAINED_FIXUPS), 16, UInt32(pageSize), 48])
        cur += 16
        put32s(cur, [UInt32(LC_DYLD_EXPORTS_TRIE), 16, UInt32(pageSize + 48), 8])
        cur += 16
        put32s(cur, [UInt32(LC_SYMTAB), 24, UInt32(pageSize + 64), 0, UInt32(pageSize + 64), 8])
        cur += 24 + 80 // skip LC_SYMTAB + 80-byte zero LC_DYSYMTAB at cur-80
        put32s(cur - 80, [UInt32(LC_DYSYMTAB), 80])

        put32s(cur, [UInt32(LC_UUID), 24])
        var uuid = UUID().uuid
        withUnsafeBytes(of: &uuid) { data.replaceSubrange((cur + 8)..<(cur + 24), with: $0) }
        cur += 24

        put32s(cur, [UInt32(LC_BUILD_VERSION), 24, UInt32(PLATFORM_MACCATALYST), 0x000F0000, 0x000F0000, 0])
        cur += 24
        put32s(cur, [UInt32(LC_SOURCE_VERSION), 16, 0, 0])
        cur += 16

        data.replaceSubrange(cur..<(cur + reexportCmd.count), with: reexportCmd)
        cur += reexportCmd.count
        data.replaceSubrange(cur..<(cur + libSysCmd.count), with: libSysCmd)
        cur += libSysCmd.count

        put32s(cur, [UInt32(LC_FUNCTION_STARTS), 16, UInt32(pageSize + 56), 8])
        cur += 16
        put32s(cur, [UInt32(LC_DATA_IN_CODE), 16, UInt32(pageSize + 64), 0])

        // Minimal __LINKEDIT payload (48B chained_fixups + 8B exports + 8B func_starts + 8B strtab)
        put32s(pageSize, [0, 32, 44, 44, 0, 1, 0, 0, 2])
        data[pageSize + 64] = 0x20
        return data
    }

    private static let verifiedProxyDylibStamps = Mutex<[String: FileStatStamp]>([:])

    private static func installSystemSwiftSymlinkFallback(
        dylib: String,
        targetPath: String,
        for macho: URL
    ) throws -> Bool {
        let fm = FileManager.default
        let targetAvailable = fm.fileExists(atPath: targetPath) ||
            targetPath.withCString { dyldSharedCacheContainsPath($0) }
        guard let appBundle = enclosingAppBundle(for: macho), targetAvailable else {
            return false
        }
        let frameworksDir = appBundle.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworksDir, withIntermediateDirectories: true)
        let proxyURL = frameworksDir.appendingPathComponent("\(dylib).dylib")
        let canonicalProxyPath = proxyURL.standardizedFileURL.path
        return try withProxyDylibLock(for: canonicalProxyPath) {
            if let existingStamp = FileStatStamp(url: proxyURL) {
                let isCachedVerified = verifiedProxyDylibStamps.withLock {
                    $0[canonicalProxyPath] == existingStamp
                }
                if isCachedVerified {
                    return true
                }
                if (try? isMachoValidArch(proxyURL)) == true,
                   (try? MachoCodeSigner.verifySignature(proxyURL)) != nil {
                    verifiedProxyDylibStamps.withLock {
                        $0[canonicalProxyPath] = existingStamp
                    }
                    return true
                }
                verifiedProxyDylibStamps.withLock {
                    _ = $0.removeValue(forKey: canonicalProxyPath)
                }
                try? fm.removeItem(at: proxyURL)
            }
            let proxyData = makeCatalystReexportDylib(installName: "@rpath/\(dylib).dylib",
                                                      reexportPath: targetPath)
            let tempURL = frameworksDir.appendingPathComponent(".\(dylib).dylib.tmp-\(UUID().uuidString)")
            defer {
                if fm.fileExists(atPath: tempURL.path) {
                    try? fm.removeItem(at: tempURL)
                }
            }
            let targetPerms = targetPermissions(for: proxyURL)
            try proxyData.write(to: tempURL)
            try fm.setAttributes([.posixPermissions: NSNumber(value: targetPerms)], ofItemAtPath: tempURL.path)
            try MachoCodeSigner.signBinary(tempURL)
            try swapTempFile(tempURL, into: proxyURL, permissions: targetPerms)
            if let newStamp = FileStatStamp(url: proxyURL) {
                verifiedProxyDylibStamps.withLock {
                    $0[canonicalProxyPath] = newStamp
                }
            }
            return true
        }
    }

    public static func stripBinary(_ binary: inout Data) throws {
        if binary.startIndex != 0 {
            binary = Data(binary)
        }
        guard binary.count >= MemoryLayout<fat_header>.size else {
            throw PlayCoverError.failedToStripBinary
        }
        if let selected = try parseFatArm64Slice(
            in: binary,
            totalSize: UInt64(binary.count),
            validateSliceBounds: true
        ) {
            binary = binary.subdata(in: Int(selected.offset)..<Int(selected.offset + selected.size))
        }
    }

    private static let dylibReplaceMap: [String: (base: String, target: String)] = Dictionary(
        uniqueKeysWithValues: dylibsToReplace.map { base in
            ("@rpath/\(base).dylib", (base, "/System/iOSSupport/usr/lib/swift/\(base).dylib"))
        }
    )

    private static func transformLoadCommandsInMemory(
        ctx: inout SliceContext,
        machoURL: URL?,
        removeDylibPaths: [String],
        injectDylibPaths: [(UInt32, String)]
    ) throws -> Bool {
        let headerSize = MemoryLayout<mach_header_64>.size
        var (header, shouldSwap) = try readMachHeader64(from: ctx.headerWindow)
        let commandsEnd = headerSize + Int(header.sizeofcmds)
        guard commandsEnd <= ctx.headerWindow.count else {
            throw PlayCoverError.appCorrupted
        }

        let removeSet = Set(removeDylibPaths)
        var versionCmdCount = 0
        var hasCatalystVersionAlready = false
        var dylibCmdCountToCheck: [(offset: Int, cmd: dylib_command, path: String)] = []
        var offset = headerSize

        for _ in 0..<header.ncmds {
            guard offset + MemoryLayout<load_command>.size <= commandsEnd else {
                throw PlayCoverError.appCorrupted
            }
            let lc = try extractLoadCommand(from: ctx.headerWindow, at: offset, shouldSwap: shouldSwap)
            let cmdSz = Int(lc.cmdsize)
            guard cmdSz >= MemoryLayout<load_command>.size, offset + cmdSz <= commandsEnd else {
                throw PlayCoverError.appCorrupted
            }
            if lc.cmd == UInt32(LC_BUILD_VERSION) {
                versionCmdCount += 1
                if cmdSz >= MemoryLayout<build_version_command>.size {
                    let bv = try ctx.headerWindow.extract(
                        build_version_command.self,
                        offset: offset,
                        swap: shouldSwap ? { MachOByteSwap.swapBuildVersionCommand(&$0) } : nil
                    )
                    if bv.platform == UInt32(PLATFORM_MACCATALYST) && bv.minos >= 0x000b0000 {
                        hasCatalystVersionAlready = true
                    }
                }
            } else if lc.cmd == UInt32(LC_VERSION_MIN_IPHONEOS) || lc.cmd == UInt32(LC_VERSION_MIN_MACOSX) {
                versionCmdCount += 1
            } else if allDylibLoadCommands.contains(lc.cmd) {
                let (dcmd, path) = try extractDylibCommand(
                    from: ctx.headerWindow,
                    at: offset,
                    cmdSize: cmdSz,
                    shouldSwap: shouldSwap
                )
                dylibCmdCountToCheck.append((offset, dcmd, path))
            }
            offset += cmdSz
        }

        let needVersionRewrite = versionCmdCount > 0 && !(versionCmdCount == 1 && hasCatalystVersionAlready)

        func buildOutput(allowLibSwiftRewrite: Bool) throws -> (data: Data, ncmds: UInt32, modified: Bool) {
            var out = Data()
            out.reserveCapacity(Int(header.sizeofcmds) + 256)
            var keptCount: UInt32 = 0
            var modified = false
            var presentInjectPaths: Set<String> = []
            var dylibIdx = 0
            var cursor = headerSize

            for _ in 0..<header.ncmds {
                let lc = try extractLoadCommand(from: ctx.headerWindow, at: cursor, shouldSwap: shouldSwap)
                let cmdSz = Int(lc.cmdsize)
                let isVer = lc.cmd == UInt32(LC_BUILD_VERSION)
                    || lc.cmd == UInt32(LC_VERSION_MIN_IPHONEOS)
                    || lc.cmd == UInt32(LC_VERSION_MIN_MACOSX)
                if isVer && needVersionRewrite {
                    modified = true
                    cursor += cmdSz
                    continue
                }
                if dylibIdx < dylibCmdCountToCheck.count && dylibCmdCountToCheck[dylibIdx].offset == cursor {
                    let info = dylibCmdCountToCheck[dylibIdx]
                    dylibIdx += 1
                    if removeSet.contains(info.path) {
                        modified = true
                        cursor += cmdSz
                        continue
                    }
                    if allowLibSwiftRewrite, let repl = dylibReplaceMap[info.path] {
                        let cmdData = try makeDylibCommandData(
                            cmd: info.cmd.cmd,
                            dylibInfo: info.cmd.dylib,
                            path: repl.target,
                            shouldSwap: shouldSwap
                        )
                        out.append(cmdData)
                        keptCount += 1
                        modified = true
                        cursor += cmdSz
                        continue
                    }
                    presentInjectPaths.insert(info.path)
                }
                out.append(ctx.headerWindow[cursor..<(cursor + cmdSz)])
                keptCount += 1
                cursor += cmdSz
            }

            if needVersionRewrite {
                out.append(makeCatalystBuildVersionCommand(shouldSwap: shouldSwap))
                keptCount += 1
            }

            for (cmdType, dylibPath) in injectDylibPaths where !presentInjectPaths.contains(dylibPath) {
                presentInjectPaths.insert(dylibPath)
                let info = dylib(
                    name: lc_str(offset: 0),
                    timestamp: 2,
                    current_version: 0,
                    compatibility_version: 0
                )
                out.append(try makeDylibCommandData(
                    cmd: cmdType,
                    dylibInfo: info,
                    path: dylibPath,
                    shouldSwap: shouldSwap
                ))
                keptCount += 1
                modified = true
            }

            return (out, keptCount, modified)
        }

        var built = try buildOutput(allowLibSwiftRewrite: true)
        guard built.modified else {
            return false
        }

        var newCommandsEnd = headerSize + built.data.count
        if newCommandsEnd > commandsEnd {
            let hasRoom: Bool
            do {
                try validateLoadCommandGrowth(
                    in: ctx.headerWindow,
                    currentEnd: commandsEnd,
                    newEnd: newCommandsEnd,
                    totalSize: Int(ctx.sliceSize)
                )
                hasRoom = true
            } catch is MachoCapacityError {
                hasRoom = false
            }
            if !hasRoom {
                if let url = machoURL {
                    var installedAnySymlink = false
                    for info in dylibCmdCountToCheck {
                        if let repl = dylibReplaceMap[info.path] {
                            if try installSystemSwiftSymlinkFallback(
                                dylib: repl.base,
                                targetPath: repl.target,
                                for: url
                            ) {
                                installedAnySymlink = true
                            }
                        }
                    }
                    if installedAnySymlink {
                        built = try buildOutput(allowLibSwiftRewrite: false)
                        newCommandsEnd = headerSize + built.data.count
                    }
                }
                try validateLoadCommandGrowth(
                    in: ctx.headerWindow,
                    currentEnd: commandsEnd,
                    newEnd: newCommandsEnd,
                    totalSize: Int(ctx.sliceSize)
                )
            }
        }

        if newCommandsEnd < commandsEnd {
            ctx.headerWindow.replaceSubrange(
                newCommandsEnd..<commandsEnd,
                with: Data(count: commandsEnd - newCommandsEnd)
            )
        }
        ctx.headerWindow.replaceSubrange(headerSize..<newCommandsEnd, with: built.data)
        header.ncmds = built.ncmds
        header.sizeofcmds = UInt32(built.data.count)
        writeMachHeader64(header, shouldSwap: shouldSwap, into: &ctx.headerWindow)
        return true
    }

    public static func convertMacho(_ macho: URL, inPlace: Bool = false) throws {
        try convertAndPatchMacho(macho, inPlace: inPlace)
    }

    public static func convertAndPatchMacho(
        _ macho: URL,
        removeDylibPaths: [String] = [],
        injectDylibPaths: [(UInt32, String)] = [],
        inPlace: Bool = false
    ) throws {
        var ctx = try inspectArm64Slice(at: macho, includePadding: true)
        let didModify = try transformLoadCommandsInMemory(
            ctx: &ctx,
            machoURL: macho,
            removeDylibPaths: removeDylibPaths,
            injectDylibPaths: injectDylibPaths
        )
        if didModify || ctx.isFat {
            try writePatchedHeaderAtomically(
                patchedHeader: ctx.headerWindow,
                sliceContext: ctx,
                to: macho,
                inPlace: inPlace
            )
        }
    }

    public static let dylibsToReplace = [
        "libswiftUIKit",
        "libswiftCoreNFC",
        "libswiftAssetsLibrary",
        "libswiftCarPlay",
        "libswiftHomeKit",
        "libswiftMediaPlayer",
        "libswiftQuickLook"
    ]

    @discardableResult
    public static func replaceLibraries(
        _ binary: inout Data,
        machoURL: URL? = nil,
        totalSize: Int? = nil
    ) throws -> (rewroteBinary: Bool, createdSymlink: Bool) {
        if binary.startIndex != 0 {
            binary = Data(binary)
        }
        var rewroteBinary = false
        var createdSymlink = false

        for dylib in dylibsToReplace {
            let rpathDylib = "@rpath/\(dylib).dylib"
            let libDylib = "/System/iOSSupport/usr/lib/swift/\(dylib).dylib"

            do {
                while try replaceLibrary(&binary, rpathDylib, libDylib, totalSize: totalSize) {
                    rewroteBinary = true
                }
            } catch let error as MachoCapacityError {
                if let machoURL = machoURL,
                   try installSystemSwiftSymlinkFallback(dylib: dylib, targetPath: libDylib, for: machoURL) {
                    createdSymlink = true
                } else {
                    throw error
                }
            }
        }
        return (rewroteBinary, createdSymlink)
    }

    @discardableResult
    public static func fixLibrariesIfNeeded(atURL macho: URL) throws -> Bool {
        let fm = FileManager.default
        var permissionsRepaired = false
        if let perms = (try? fm.attributesOfItem(atPath: macho.path)[.posixPermissions] as? NSNumber)?.intValue,
           (perms & 0o111) == 0 {
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: macho.path)
            permissionsRepaired = true
        }

        if let stamp = FileStatStamp(url: macho) {
            let alreadyVerified = verifiedStampsLock.withLock { $0[macho.path] == stamp }
            if alreadyVerified && !permissionsRepaired {
                return false
            }
        }

        var ctx = try inspectArm64Slice(at: macho)
        var needsFix = false
        let appBundle = enclosingAppBundle(for: macho)
        let rpathMap: [String: String] = Dictionary(
            uniqueKeysWithValues: dylibsToReplace.map { ("@rpath/\($0).dylib", $0) }
        )

        _ = try iterateLoadCommands(binary: ctx.headerWindow) { offset, shouldSwap in
            let loadCommand = try extractLoadCommand(from: ctx.headerWindow, at: offset, shouldSwap: shouldSwap)
            if [LC_LOAD_WEAK_DYLIB, UInt32(LC_LOAD_DYLIB)].contains(loadCommand.cmd) {
                let (_, name) = try extractDylibCommand(
                    from: ctx.headerWindow,
                    at: offset,
                    cmdSize: Int(loadCommand.cmdsize),
                    shouldSwap: shouldSwap
                )
                if let dylibBase = rpathMap[name] {
                    if let bundle = appBundle {
                        let fallbackLink = bundle
                            .appendingPathComponent("Frameworks", isDirectory: true)
                            .appendingPathComponent("\(dylibBase).dylib")
                        if fm.fileExists(atPath: fallbackLink.path),
                           (try? isMachoValidArch(fallbackLink)) == true {
                            return false
                        }
                    }
                    needsFix = true
                    return true
                }
            }
            return false
        }

        if !needsFix && !ctx.isFat {
            if let stamp = FileStatStamp(url: macho) {
                verifiedStampsLock.withLock { $0[macho.path] = stamp }
            }
            return permissionsRepaired
        }

        if needsFix {
            ctx = try inspectArm64Slice(at: macho, includePadding: true)
        }
        let outcome = try replaceLibraries(&ctx.headerWindow, machoURL: macho, totalSize: Int(ctx.sliceSize))
        if outcome.rewroteBinary || ctx.isFat {
            try writePatchedHeaderAtomically(patchedHeader: ctx.headerWindow, sliceContext: ctx, to: macho)
        }

        if let stamp = FileStatStamp(url: macho) {
            verifiedStampsLock.withLock { $0[macho.path] = stamp }
        }
        return outcome.rewroteBinary || outcome.createdSymlink || ctx.isFat || permissionsRepaired
    }

    private static func injectLoadCommandInMemory(
        ctx: inout SliceContext,
        cmdType: UInt32,
        dylibPath: String
    ) throws -> Bool {
        var (header, shouldSwap) = try readMachHeader64(from: ctx.headerWindow)

        var alreadyExists = false
        let commandsEnd = try iterateLoadCommands(binary: ctx.headerWindow) { offset, swapCmd in
            let lc = try extractLoadCommand(from: ctx.headerWindow, at: offset, shouldSwap: swapCmd)
            if allDylibLoadCommands.contains(lc.cmd) {
                let (_, curPath) = try extractDylibCommand(
                    from: ctx.headerWindow,
                    at: offset,
                    cmdSize: Int(lc.cmdsize),
                    shouldSwap: swapCmd
                )
                if curPath == dylibPath {
                    alreadyExists = true
                    return true
                }
            }
            return false
        }

        if alreadyExists {
            return false
        }

        let dylibInfo = dylib(
            name: lc_str(offset: 0),
            timestamp: 2,
            current_version: 0,
            compatibility_version: 0
        )
        let cmdData = try makeDylibCommandData(
            cmd: cmdType,
            dylibInfo: dylibInfo,
            path: dylibPath,
            shouldSwap: shouldSwap
        )
        let injectionEnd = commandsEnd + cmdData.count
        try validateLoadCommandGrowth(
            in: ctx.headerWindow,
            currentEnd: commandsEnd,
            newEnd: injectionEnd,
            totalSize: Int(ctx.sliceSize)
        )

        ctx.headerWindow.replaceSubrange(commandsEnd..<injectionEnd, with: cmdData)
        header.ncmds += 1
        header.sizeofcmds += UInt32(cmdData.count)
        writeMachHeader64(header, shouldSwap: shouldSwap, into: &ctx.headerWindow)
        return true
    }

    @discardableResult
    public static func injectLoadCommand(at macho: URL, cmdType: UInt32, dylibPath: String) throws -> Bool {
        var ctx = try inspectArm64Slice(at: macho, includePadding: true)
        let injected = try injectLoadCommandInMemory(ctx: &ctx, cmdType: cmdType, dylibPath: dylibPath)
        if injected || ctx.isFat {
            try writePatchedHeaderAtomically(patchedHeader: ctx.headerWindow, sliceContext: ctx, to: macho)
        }
        return injected
    }

    private static func removeLoadCommandsInMemory(
        ctx: inout SliceContext,
        dylibPaths: [String]
    ) throws -> Bool {
        let headerSize = MemoryLayout<mach_header_64>.size
        let targetSet = Set(dylibPaths)
        var removedAny = false

        while true {
            var (header, shouldSwap) = try readMachHeader64(from: ctx.headerWindow)

            var matchStart: Int?
            var matchSize: Int = 0
            _ = try iterateLoadCommands(binary: ctx.headerWindow) { offset, swapCmd in
                let lc = try extractLoadCommand(from: ctx.headerWindow, at: offset, shouldSwap: swapCmd)
                if allDylibLoadCommands.contains(lc.cmd) {
                    let (_, curPath) = try extractDylibCommand(
                        from: ctx.headerWindow,
                        at: offset,
                        cmdSize: Int(lc.cmdsize),
                        shouldSwap: swapCmd
                    )
                    if targetSet.contains(curPath) {
                        matchStart = offset
                        matchSize = Int(lc.cmdsize)
                        return true
                    }
                }
                return false
            }

            guard let start = matchStart, matchSize > 0 else {
                break
            }

            let commandsEnd = headerSize + Int(header.sizeofcmds)
            let tailStart = start + matchSize
            guard commandsEnd <= ctx.headerWindow.count, tailStart <= commandsEnd else {
                throw PlayCoverError.appCorrupted
            }
            var shifted = ctx.headerWindow.subdata(in: tailStart..<commandsEnd)
            shifted.append(Data(count: matchSize))
            ctx.headerWindow.replaceSubrange(start..<commandsEnd, with: shifted)

            header.ncmds -= 1
            header.sizeofcmds -= UInt32(matchSize)
            writeMachHeader64(header, shouldSwap: shouldSwap, into: &ctx.headerWindow)
            removedAny = true
        }
        return removedAny
    }

    @discardableResult
    public static func removeLoadCommand(at macho: URL, dylibPaths: [String]) throws -> Bool {
        var ctx = try inspectArm64Slice(at: macho)
        let removedAny = try removeLoadCommandsInMemory(ctx: &ctx, dylibPaths: dylibPaths)
        if removedAny || ctx.isFat {
            try writePatchedHeaderAtomically(patchedHeader: ctx.headerWindow, sliceContext: ctx, to: macho)
        }
        return removedAny
    }

    @discardableResult
    public static func replaceLibrary(
        _ binary: inout Data,
        _ rpath: String,
        _ lib: String,
        totalSize: Int? = nil
    ) throws -> Bool {
        if binary.startIndex != 0 {
            binary = Data(binary)
        }
        var dylibCommandType: UInt32 = 0
        var oldDylib: dylib?
        var didReplace = false

        try replaceLastCommand(&binary, satisfy: { commandData, shouldSwap in
            let loadCommand = try extractLoadCommand(
                from: commandData,
                at: commandData.startIndex,
                shouldSwap: shouldSwap
            )
            let cmdSz = Int(loadCommand.cmdsize)
            guard allDylibLoadCommands.contains(loadCommand.cmd),
                  cmdSz >= MemoryLayout<dylib_command>.size else {
                return false
            }
            let (dylibCommand, path) = try extractDylibCommand(
                from: commandData,
                at: commandData.startIndex,
                cmdSize: cmdSz,
                shouldSwap: shouldSwap
            )
            guard path == rpath else {
                return false
            }
            dylibCommandType = dylibCommand.cmd
            oldDylib = dylibCommand.dylib
            return true
        }, with: { shouldSwap in
            guard let oldDylib else {
                return nil
            }
            let commandData = try? makeDylibCommandData(
                cmd: dylibCommandType,
                dylibInfo: oldDylib,
                path: lib,
                shouldSwap: shouldSwap
            )
            didReplace = (commandData != nil)
            return commandData
        }, atEnd: false, totalSize: totalSize)
        return didReplace
    }

    public static func replaceVersionCommand(_ binary: inout Data, totalSize: Int? = nil) throws {
        if binary.startIndex != 0 {
            binary = Data(binary)
        }
        let headerSize = MemoryLayout<mach_header_64>.size
        var (header, headerSwapped) = try readMachHeader64(from: binary)
        let commandsEnd = headerSize + Int(header.sizeofcmds)
        guard commandsEnd <= binary.count else {
            throw PlayCoverError.appCorrupted
        }

        var filteredCommands = Data()
        filteredCommands.reserveCapacity(Int(header.sizeofcmds) + MemoryLayout<build_version_command>.size)
        var keptCount: UInt32 = 0
        var foundVersionCommand = false

        _ = try iterateLoadCommands(binary: binary) { offset, needSwap in
            let loadCommand = try extractLoadCommand(from: binary, at: offset, shouldSwap: needSwap)
            let isVersionCmd = [UInt32(LC_VERSION_MIN_IPHONEOS),
                                UInt32(LC_VERSION_MIN_MACOSX),
                                UInt32(LC_BUILD_VERSION)].contains(loadCommand.cmd)
            if isVersionCmd {
                foundVersionCommand = true
            } else {
                filteredCommands.append(binary[offset ..< offset + Int(loadCommand.cmdsize)])
                keptCount += 1
            }
            return false
        }
        guard foundVersionCommand else {
            return
        }

        filteredCommands.append(makeCatalystBuildVersionCommand(shouldSwap: headerSwapped))
        keptCount += 1

        let newCommandsEnd = headerSize + filteredCommands.count
        if newCommandsEnd > commandsEnd {
            try validateLoadCommandGrowth(
                in: binary,
                currentEnd: commandsEnd,
                newEnd: newCommandsEnd,
                totalSize: totalSize
            )
        } else if newCommandsEnd < commandsEnd {
            binary.replaceSubrange(newCommandsEnd ..< commandsEnd,
                                   with: Data(count: commandsEnd - newCommandsEnd))
        }

        binary.replaceSubrange(headerSize ..< newCommandsEnd, with: filteredCommands)
        header.ncmds = keptCount
        header.sizeofcmds = UInt32(filteredCommands.count)
        writeMachHeader64(header, shouldSwap: headerSwapped, into: &binary)
    }

    public static func replaceLastCommand(
        _ binary: inout Data,
        satisfy isTargetCommand: (Data, Bool) throws -> Bool,
        with getNewCommandData: (Bool) -> Data?,
        atEnd shouldAppend: Bool,
        totalSize: Int? = nil
    ) throws {
        if binary.startIndex != 0 {
            binary = Data(binary)
        }
        let headerSize = MemoryLayout<mach_header_64>.size
        var (header, headerSwapped) = try readMachHeader64(from: binary)
        var shouldSwap = headerSwapped

        var oldCommandStart = headerSize
        var oldCommandSize: UInt32 = 0
        var foundTarget = false

        let movedCommandsEnd = try iterateLoadCommands(binary: binary) { offset, needSwap in
            let loadCommand = try extractLoadCommand(from: binary, at: offset, shouldSwap: needSwap)
            if try isTargetCommand(binary[offset ..< offset + Int(loadCommand.cmdsize)], needSwap) {
                oldCommandStart = offset
                oldCommandSize = loadCommand.cmdsize
                shouldSwap = needSwap
                foundTarget = true
            }
            return false
        }
        guard foundTarget else {
            return
        }
        if movedCommandsEnd != headerSize + Int(header.sizeofcmds) {
            print("Error while replacing load command: end of commands mismatch")
        }

        let oldCommandEnd = oldCommandStart + Int(oldCommandSize)
        guard let newCommandData = getNewCommandData(shouldSwap) else {
            return
        }
        let newCommandSize = UInt32(newCommandData.count)

        let injectionEnd = movedCommandsEnd - Int(oldCommandSize) + Int(newCommandSize)
        try validateLoadCommandGrowth(
            in: binary,
            currentEnd: movedCommandsEnd,
            newEnd: injectionEnd,
            totalSize: totalSize
        )

        var resultingCommandsData = binary[oldCommandEnd..<movedCommandsEnd]
        if shouldAppend {
            resultingCommandsData.append(newCommandData)
        } else {
            resultingCommandsData.insert(contentsOf: newCommandData,
                                         at: resultingCommandsData.startIndex)
        }

        if injectionEnd <= movedCommandsEnd {
            binary.replaceSubrange(injectionEnd ..< movedCommandsEnd,
                                   with: Data(count: movedCommandsEnd - injectionEnd))
        }
        binary.replaceSubrange(oldCommandStart..<injectionEnd, with: resultingCommandsData)

        header.sizeofcmds -= oldCommandSize
        header.sizeofcmds += newCommandSize
        writeMachHeader64(header, shouldSwap: headerSwapped, into: &binary)
    }

    private static func minimumCommandStructSize(for cmd: UInt32) -> Int {
        switch cmd {
        case UInt32(LC_LOAD_DYLIB),
             LC_LOAD_WEAK_DYLIB,
             UInt32(LC_REEXPORT_DYLIB),
             UInt32(LC_LOAD_UPWARD_DYLIB),
             UInt32(LC_ID_DYLIB):
            return MemoryLayout<dylib_command>.size
        case UInt32(LC_BUILD_VERSION):
            return MemoryLayout<build_version_command>.size
        case UInt32(LC_ENCRYPTION_INFO_64):
            return MemoryLayout<encryption_info_command_64>.size
        case UInt32(LC_VERSION_MIN_IPHONEOS), UInt32(LC_VERSION_MIN_MACOSX):
            return MemoryLayout<version_min_command>.size
        case UInt32(LC_RPATH):
            return MemoryLayout<rpath_command>.size
        case UInt32(LC_SEGMENT_64):
            return MemoryLayout<segment_command_64>.size
        default:
            return MemoryLayout<load_command>.size
        }
    }

    public static func iterateLoadCommands(binary: Data, _ evaluate: (Int, Bool) throws -> Bool) throws -> Int {
        let binary = binary.startIndex == 0 ? binary : Data(binary)
        let headerSize = MemoryLayout<mach_header_64>.size
        let (header, shouldSwap) = try readMachHeader64(from: binary)
        var offset = headerSize

        let allCommandsEnd = headerSize + Int(header.sizeofcmds)
        if allCommandsEnd > binary.count || allCommandsEnd <= headerSize {
            print("Cannot iterate load commands: Mach-O file is corrupted(-1)")
            throw PlayCoverError.appCorrupted
        }
        var terminatedEarly = false
        for index in 0..<header.ncmds {
            guard offset + MemoryLayout<load_command>.size <= allCommandsEnd else {
                throw PlayCoverError.appCorrupted
            }
            let loadCommand = try extractLoadCommand(from: binary, at: offset, shouldSwap: shouldSwap)
            let cmdSize = Int(loadCommand.cmdsize)
            let commandEnd = offset + cmdSize
            if cmdSize < MemoryLayout<load_command>.size ||
                cmdSize < minimumCommandStructSize(for: loadCommand.cmd) ||
                commandEnd > allCommandsEnd ||
                commandEnd <= offset {
                print("Cannot iterate load commands: Mach-O file is corrupted(\(index))")
                throw PlayCoverError.appCorrupted
            }
            let terminated = try evaluate(offset, shouldSwap)
            offset = commandEnd
            if terminated {
                terminatedEarly = true
                break
            }
        }
        if !terminatedEarly && offset != allCommandsEnd {
            throw PlayCoverError.appCorrupted
        }
        return offset
    }

    public static func checkMachOsNotEncrypted(_ machos: [URL]) throws {
        if machos.count <= 1 {
            for macho in machos where try isMachoEncrypted(atURL: macho) {
                throw PlayCoverError.appEncrypted
            }
            return
        }
        let firstError = Mutex<Error?>(nil)
        DispatchQueue.concurrentPerform(iterations: machos.count) { idx in
            if firstError.withLock({ $0 != nil }) {
                return
            }
            do {
                if try isMachoEncrypted(atURL: machos[idx]) {
                    firstError.withLock {
                        if $0 == nil { $0 = PlayCoverError.appEncrypted }
                    }
                }
            } catch {
                firstError.withLock {
                    if $0 == nil { $0 = error }
                }
            }
        }
        if let err = firstError.withLock({ $0 }) {
            throw err
        }
    }

    public static func isMachoEncrypted(atURL url: URL) throws -> Bool {
        let binary = try readHeaderSlice(at: url)
        var result = false
        _ = try iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try extractLoadCommand(from: binary, at: offset, shouldSwap: shouldSwap)
            if loadCommand.cmd == UInt32(LC_ENCRYPTION_INFO_64) {
                guard Int(loadCommand.cmdsize) >= MemoryLayout<encryption_info_command_64>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let infoCommand = try binary.extract(
                    encryption_info_command_64.self,
                    offset: offset,
                    swap: shouldSwap ? { MachOByteSwap.swapEncryptionCommand64(&$0) } : nil
                )
                result = infoCommand.cryptid != 0
                return true
            }
            return false
        }
        return result
    }

    public static func isMachoValidArch(_ url: URL) throws -> Bool {
        let binary = try readHeaderSlice(at: url)
        var sawBuildVersion = false
        var allCatalyst = true
        _ = try iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try extractLoadCommand(from: binary, at: offset, shouldSwap: shouldSwap)
            if loadCommand.cmd == UInt32(LC_BUILD_VERSION) {
                guard Int(loadCommand.cmdsize) >= MemoryLayout<build_version_command>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let versionCommand = try binary.extract(
                    build_version_command.self,
                    offset: offset,
                    swap: shouldSwap ? { MachOByteSwap.swapBuildVersionCommand(&$0) } : nil
                )
                sawBuildVersion = true
                if versionCommand.platform != PLATFORM_MACCATALYST {
                    allCatalyst = false
                    return true
                }
            }
            return false
        }
        return sawBuildVersion && allCatalyst
    }

    public static func inspectBinary(
        atURL macho: URL,
        playToolsPath: String
    ) throws -> (hasPlayTools: Bool, isCatalyst: Bool) {
        let binary = try readHeaderSlice(at: macho)
        var hasPlayTools = false
        var isCatalyst = false
        _ = try iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try extractLoadCommand(from: binary, at: offset, shouldSwap: shouldSwap)
            if loadCommand.cmd == UInt32(LC_LOAD_DYLIB) {
                let (_, dylibName) = try extractDylibCommand(
                    from: binary,
                    at: offset,
                    cmdSize: Int(loadCommand.cmdsize),
                    shouldSwap: shouldSwap
                )
                if dylibName == playToolsPath {
                    hasPlayTools = true
                }
            } else if loadCommand.cmd == UInt32(LC_BUILD_VERSION) {
                guard Int(loadCommand.cmdsize) >= MemoryLayout<build_version_command>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let versionCommand = try binary.extract(
                    build_version_command.self,
                    offset: offset,
                    swap: shouldSwap ? { MachOByteSwap.swapBuildVersionCommand(&$0) } : nil
                )
                isCatalyst = versionCommand.platform == PLATFORM_MACCATALYST
            }
            return false
        }
        return (hasPlayTools, isCatalyst)
    }
}
