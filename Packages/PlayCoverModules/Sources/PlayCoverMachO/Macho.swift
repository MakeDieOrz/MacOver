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
    private struct VerifiedBinaryStamp: Equatable {
        let mtimeSec: Int
        let mtimeNSec: Int
        let fileSize: UInt64
        let inode: UInt64
    }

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

    private static let verifiedStampsLock = Mutex<[String: VerifiedBinaryStamp]>([:])
    private static let proxyDylibLocks = Mutex<[String: NSLock]>([:])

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

    private static func currentStamp(for url: URL) -> VerifiedBinaryStamp? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return VerifiedBinaryStamp(
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNSec: Int(st.st_mtimespec.tv_nsec),
            fileSize: UInt64(st.st_size),
            inode: UInt64(st.st_ino)
        )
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

    private static func pwriteAll(fd: Int32, data: Data, offset: off_t = 0) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let rc = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, offset + off_t(written))
                if rc < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if rc == 0 {
                    throw POSIXError(.EIO)
                }
                written += rc
            }
        }
    }

    private static func writeAllRaw(fd: Int32, buffer: UnsafeRawPointer, count: Int) throws {
        var written = 0
        while written < count {
            let rc = Darwin.write(fd, buffer.advanced(by: written), count - written)
            if rc < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if rc == 0 {
                throw POSIXError(.EIO)
            }
            written += rc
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

        var sliceOffset: UInt64 = 0
        var sliceSize: UInt64 = totalFileSize
        var isFat = false

        var fatHeader = try initial.extract(fat_header.self)
        let fatMagic = fatHeader.magic
        if fatMagic == FAT_MAGIC || fatMagic == FAT_CIGAM ||
            fatMagic == FAT_MAGIC_64 || fatMagic == FAT_CIGAM_64 {
            isFat = true
            let fatSwap = (fatMagic == FAT_CIGAM || fatMagic == FAT_CIGAM_64)
            let isFat64 = (fatMagic == FAT_MAGIC_64 || fatMagic == FAT_CIGAM_64)
            if fatSwap {
                MachOByteSwap.swapFatHeader(&fatHeader)
            }
            let archOffset = MemoryLayout.size(ofValue: fatHeader)
            let archSize = isFat64 ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
            let (tableBytes, tableOverflow) = UInt64(fatHeader.nfat_arch)
                .multipliedReportingOverflow(by: UInt64(archSize))
            guard !tableOverflow,
                  UInt64(archOffset) <= totalFileSize,
                  tableBytes <= totalFileSize - UInt64(archOffset) else {
                throw PlayCoverError.failedToStripBinary
            }
            let neededFatBytes = archOffset + Int(tableBytes)
            var cursorOffset = archOffset
            let fatData: Data
            if neededFatBytes <= initial.count {
                fatData = initial
            } else {
                let fullFat = try preadExactData(fd: fd, offset: 0, count: neededFatBytes)
                guard fullFat.count >= neededFatBytes else {
                    throw PlayCoverError.failedToStripBinary
                }
                fatData = fullFat
            }

            var candidates: [(offset: UInt64, size: UInt64, subtype: cpu_subtype_t)] = []
            for _ in 0..<fatHeader.nfat_arch {
                if isFat64 {
                    var arch64 = try fatData.extract(fat_arch_64.self, offset: cursorOffset)
                    if fatSwap {
                        MachOByteSwap.swapFatArch64(&arch64)
                    }
                    if arch64.cputype == CPU_TYPE_ARM64 {
                        candidates.append((arch64.offset, arch64.size, arch64.cpusubtype))
                    }
                } else {
                    var arch = try fatData.extract(fat_arch.self, offset: cursorOffset)
                    if fatSwap {
                        MachOByteSwap.swapFatArch(&arch)
                    }
                    if arch.cputype == CPU_TYPE_ARM64 {
                        candidates.append((UInt64(arch.offset), UInt64(arch.size), arch.cpusubtype))
                    }
                }
                cursorOffset += archSize
            }
            guard let selected = selectPreferredArm64Slice(from: candidates) else {
                throw PlayCoverError.failedToStripBinary
            }
            sliceOffset = selected.offset
            sliceSize = selected.size
        }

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
            let lc = try binary.extract(load_command.self,
                                    offset: offset,
                                    swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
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

    public static func writeMachoAtomically(_ binary: Data, to macho: URL) throws {
        let binary = binary.startIndex == 0 ? binary : Data(binary)
        _ = try iterateLoadCommands(binary: binary) { _, _ in false }

        let targetPerms = targetPermissions(for: macho)
        let parentDir = macho.deletingLastPathComponent()
        let tempURL = parentDir.appendingPathComponent(".\(macho.lastPathComponent).tmp-\(UUID().uuidString)")
        defer {
            _ = Darwin.unlink(tempURL.path)
        }

        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(targetPerms))
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
        }
        try pwriteAll(fd: fd, data: binary, offset: 0)
        _ = Darwin.fchmod(fd, mode_t(targetPerms))
        if Darwin.close(fd) != 0 {
            closed = true
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        closed = true
        try swapTempFile(tempURL, into: macho, permissions: targetPerms)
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

        if inPlace && !sliceContext.isFat {
            let targetPerms = targetPermissions(for: macho)
            var outFD = Darwin.open(macho.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            if outFD < 0 && errno == EACCES {
                _ = Darwin.chmod(macho.path, mode_t(targetPerms | 0o600))
                outFD = Darwin.open(macho.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard outFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
            }
            var closed = false
            defer {
                if !closed { _ = Darwin.close(outFD) }
            }
            try pwriteAll(fd: outFD, data: patchedHeader, offset: 0)
            _ = Darwin.fchmod(outFD, mode_t(targetPerms))
            if Darwin.close(outFD) != 0 {
                closed = true
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closed = true
            invalidateStamp(for: macho)
            return
        }

        let fm = FileManager.default
        let targetPerms = targetPermissions(for: macho)
        let parentDir = macho.deletingLastPathComponent()
        let tempURL = parentDir.appendingPathComponent(".\(macho.lastPathComponent).tmp-\(UUID().uuidString)")
        defer {
            _ = Darwin.unlink(tempURL.path)
        }

        if !sliceContext.isFat {
            if Darwin.clonefile(macho.path, tempURL.path, 0) != 0 {
                try fm.copyItem(at: macho, to: tempURL)
            }
            var outFD = Darwin.open(tempURL.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            if outFD < 0 && errno == EACCES {
                _ = Darwin.chmod(tempURL.path, mode_t(targetPerms | 0o600))
                outFD = Darwin.open(tempURL.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard outFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
            }
            var closed = false
            defer {
                if !closed { _ = Darwin.close(outFD) }
            }
            try pwriteAll(fd: outFD, data: patchedHeader, offset: 0)
            _ = Darwin.fchmod(outFD, mode_t(targetPerms))
            if Darwin.close(outFD) != 0 {
                closed = true
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closed = true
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
                try writeAllRaw(fd: outFD, buffer: base, count: raw.count)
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
                try writeAllRaw(fd: outFD, buffer: copyBuf, count: n)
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

        if Darwin.rename(tempURL.path, macho.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        invalidateStamp(for: macho)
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
            let strBytes = Array(path.utf8) + [0]
            let cmdSize = (24 + strBytes.count + 7) & ~7
            var buf = Data(count: cmdSize)
            func w32(_ off: Int, _ val: UInt32) {
                var le = val.littleEndian
                withUnsafeBytes(of: &le) { buf.replaceSubrange(off..<(off + 4), with: $0) }
            }
            w32(0, cmd)
            w32(4, UInt32(cmdSize))
            w32(8, 24)
            w32(12, timestamp)
            w32(16, 0x00010000)
            w32(20, 0x00010000)
            buf.replaceSubrange(24..<(24 + strBytes.count), with: strBytes)
            return buf
        }

        let idCmd = dylibCmd(UInt32(LC_ID_DYLIB), installName, timestamp: 1)
        let reexportCmd = dylibCmd(UInt32(LC_REEXPORT_DYLIB), reexportPath, timestamp: 2)
        let libSysCmd = dylibCmd(UInt32(LC_LOAD_DYLIB), "/usr/lib/libSystem.B.dylib", timestamp: 2)

        let fixedCmdBytes = 152 + 72 + 16 + 16 + 24 + 80 + 24 + 24 + 16 + 16 + 16
        let sizeofcmds = fixedCmdBytes + idCmd.count + reexportCmd.count + libSysCmd.count
        let pageSize = 16384
        let linkeditSize = 72
        var data = Data(count: pageSize + linkeditSize)

        func put32(_ off: Int, _ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.replaceSubrange(off..<(off + 4), with: $0) }
        }
        func put64(_ off: Int, _ val: UInt64) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.replaceSubrange(off..<(off + 8), with: $0) }
        }
        func putStr16(_ off: Int, _ str: String) {
            let b = Array(str.utf8.prefix(16))
            data.replaceSubrange(off..<(off + b.count), with: b)
        }

        // mach_header_64
        put32(0, MH_MAGIC_64)
        put32(4, UInt32(bitPattern: CPU_TYPE_ARM64))
        put32(8, 0)
        put32(12, UInt32(MH_DYLIB))
        put32(16, 14)
        put32(20, UInt32(sizeofcmds))
        put32(24, UInt32(MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL))
        put32(28, 0)

        var cur = 32
        let textOff = 32 + sizeofcmds

        // 1. LC_SEGMENT_64 (__TEXT + __text)
        put32(cur + 0, UInt32(LC_SEGMENT_64))
        put32(cur + 4, 152)
        putStr16(cur + 8, "__TEXT")
        put64(cur + 24, 0)
        put64(cur + 32, UInt64(pageSize))
        put64(cur + 40, 0)
        put64(cur + 48, UInt64(pageSize))
        put32(cur + 56, 5)
        put32(cur + 60, 5)
        put32(cur + 64, 1)
        put32(cur + 68, 0)
        putStr16(cur + 72, "__text")
        putStr16(cur + 88, "__TEXT")
        put64(cur + 104, UInt64(textOff))
        put64(cur + 112, 0)
        put32(cur + 120, UInt32(textOff))
        put32(cur + 124, 0)
        put32(cur + 128, 0)
        put32(cur + 132, 0)
        put32(cur + 136, 0x80000400)
        cur += 152

        // 2. LC_SEGMENT_64 (__LINKEDIT)
        put32(cur + 0, UInt32(LC_SEGMENT_64))
        put32(cur + 4, 72)
        putStr16(cur + 8, "__LINKEDIT")
        put64(cur + 24, UInt64(pageSize))
        put64(cur + 32, UInt64(pageSize))
        put64(cur + 40, UInt64(pageSize))
        put64(cur + 48, UInt64(linkeditSize))
        put32(cur + 56, 1)
        put32(cur + 60, 1)
        put32(cur + 64, 0)
        put32(cur + 68, 0)
        cur += 72

        // 3. LC_ID_DYLIB
        data.replaceSubrange(cur..<(cur + idCmd.count), with: idCmd)
        cur += idCmd.count

        // 4. LC_DYLD_CHAINED_FIXUPS
        put32(cur + 0, UInt32(LC_DYLD_CHAINED_FIXUPS))
        put32(cur + 4, 16)
        put32(cur + 8, UInt32(pageSize))
        put32(cur + 12, 48)
        cur += 16

        // 5. LC_DYLD_EXPORTS_TRIE
        put32(cur + 0, UInt32(LC_DYLD_EXPORTS_TRIE))
        put32(cur + 4, 16)
        put32(cur + 8, UInt32(pageSize + 48))
        put32(cur + 12, 8)
        cur += 16

        // 6. LC_SYMTAB
        put32(cur + 0, UInt32(LC_SYMTAB))
        put32(cur + 4, 24)
        put32(cur + 8, UInt32(pageSize + 64))
        put32(cur + 12, 0)
        put32(cur + 16, UInt32(pageSize + 64))
        put32(cur + 20, 8)
        cur += 24

        // 7. LC_DYSYMTAB
        put32(cur + 0, UInt32(LC_DYSYMTAB))
        put32(cur + 4, 80)
        cur += 80

        // 8. LC_UUID
        put32(cur + 0, UInt32(LC_UUID))
        put32(cur + 4, 24)
        var uuid = UUID().uuid
        withUnsafeBytes(of: &uuid) { data.replaceSubrange((cur + 8)..<(cur + 24), with: $0) }
        cur += 24

        // 9. LC_BUILD_VERSION (Mac Catalyst 15.0)
        put32(cur + 0, UInt32(LC_BUILD_VERSION))
        put32(cur + 4, 24)
        put32(cur + 8, UInt32(PLATFORM_MACCATALYST))
        put32(cur + 12, 0x000F0000)
        put32(cur + 16, 0x000F0000)
        put32(cur + 20, 0)
        cur += 24

        // 10. LC_SOURCE_VERSION
        put32(cur + 0, UInt32(LC_SOURCE_VERSION))
        put32(cur + 4, 16)
        put64(cur + 8, 0)
        cur += 16

        // 11. LC_REEXPORT_DYLIB
        data.replaceSubrange(cur..<(cur + reexportCmd.count), with: reexportCmd)
        cur += reexportCmd.count

        // 12. LC_LOAD_DYLIB (/usr/lib/libSystem.B.dylib)
        data.replaceSubrange(cur..<(cur + libSysCmd.count), with: libSysCmd)
        cur += libSysCmd.count

        // 13. LC_FUNCTION_STARTS
        put32(cur + 0, UInt32(LC_FUNCTION_STARTS))
        put32(cur + 4, 16)
        put32(cur + 8, UInt32(pageSize + 56))
        put32(cur + 12, 8)
        cur += 16

        // 14. LC_DATA_IN_CODE
        put32(cur + 0, UInt32(LC_DATA_IN_CODE))
        put32(cur + 4, 16)
        put32(cur + 8, UInt32(pageSize + 64))
        put32(cur + 12, 0)

        // Minimal __LINKEDIT payload (48B chained_fixups + 8B exports + 8B func_starts + 8B strtab)
        put32(pageSize + 0, 0)
        put32(pageSize + 4, 32)
        put32(pageSize + 8, 44)
        put32(pageSize + 12, 44)
        put32(pageSize + 16, 0)
        put32(pageSize + 20, 1)
        put32(pageSize + 24, 0)
        put32(pageSize + 32, 2)
        data[pageSize + 64] = 0x20

        return data
    }

    private static let verifiedProxyDylibStamps = Mutex<[String: VerifiedBinaryStamp]>([:])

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
            if let existingStamp = currentStamp(for: proxyURL) {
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
            if let newStamp = currentStamp(for: proxyURL) {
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
        var header = try binary.extract(fat_header.self)
        var offset = MemoryLayout.size(ofValue: header)
        let fatMagic = header.magic
        let shouldSwap = (fatMagic == FAT_CIGAM || fatMagic == FAT_CIGAM_64)
        let totalCount = UInt64(binary.count)

        if fatMagic == FAT_MAGIC || fatMagic == FAT_CIGAM {
            if shouldSwap {
                MachOByteSwap.swapFatHeader(&header)
            }
            let archSize = MemoryLayout<fat_arch>.size
            let (tableBytes, tableOverflow) = UInt64(header.nfat_arch)
                .multipliedReportingOverflow(by: UInt64(archSize))
            guard !tableOverflow,
                  UInt64(offset) <= totalCount,
                  tableBytes <= totalCount - UInt64(offset) else {
                throw PlayCoverError.failedToStripBinary
            }
            var candidates: [(offset: UInt64, size: UInt64, subtype: cpu_subtype_t)] = []
            for _ in 0..<header.nfat_arch {
                var arch = try binary.extract(fat_arch.self, offset: offset)
                if shouldSwap {
                    MachOByteSwap.swapFatArch(&arch)
                }
                if arch.cputype == CPU_TYPE_ARM64 {
                    let sliceOffset = UInt64(arch.offset)
                    let sliceSize = UInt64(arch.size)
                    guard sliceOffset <= totalCount,
                          sliceSize <= totalCount - sliceOffset else {
                        throw PlayCoverError.failedToStripBinary
                    }
                    candidates.append((sliceOffset, sliceSize, arch.cpusubtype))
                }
                offset += archSize
            }
            guard let selected = selectPreferredArm64Slice(from: candidates) else {
                throw PlayCoverError.failedToStripBinary
            }
            binary = binary.subdata(in: Int(selected.offset)..<Int(selected.offset + selected.size))
            return
        } else if fatMagic == FAT_MAGIC_64 || fatMagic == FAT_CIGAM_64 {
            if shouldSwap {
                MachOByteSwap.swapFatHeader(&header)
            }
            let archSize = MemoryLayout<fat_arch_64>.size
            let (tableBytes, tableOverflow) = UInt64(header.nfat_arch)
                .multipliedReportingOverflow(by: UInt64(archSize))
            guard !tableOverflow,
                  UInt64(offset) <= totalCount,
                  tableBytes <= totalCount - UInt64(offset) else {
                throw PlayCoverError.failedToStripBinary
            }
            var candidates: [(offset: UInt64, size: UInt64, subtype: cpu_subtype_t)] = []
            for _ in 0..<header.nfat_arch {
                var arch = try binary.extract(fat_arch_64.self, offset: offset)
                if shouldSwap {
                    MachOByteSwap.swapFatArch64(&arch)
                }
                if arch.cputype == CPU_TYPE_ARM64 {
                    let sliceOffset = arch.offset
                    let sliceSize = arch.size
                    guard sliceOffset <= totalCount,
                          sliceSize <= totalCount - sliceOffset else {
                        throw PlayCoverError.failedToStripBinary
                    }
                    candidates.append((sliceOffset, sliceSize, arch.cpusubtype))
                }
                offset += archSize
            }
            guard let selected = selectPreferredArm64Slice(from: candidates) else {
                throw PlayCoverError.failedToStripBinary
            }
            binary = binary.subdata(in: Int(selected.offset)..<Int(selected.offset + selected.size))
            return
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
        guard ctx.headerWindow.count >= headerSize else {
            throw PlayCoverError.appCorrupted
        }
        var header = try ctx.headerWindow.extract(mach_header_64.self)
        let shouldSwap = (header.magic == MH_CIGAM_64)
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&header)
        }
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
            let lc = try ctx.headerWindow.extract(
                load_command.self,
                offset: offset,
                swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil
            )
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
            } else if lc.cmd == UInt32(LC_LOAD_DYLIB)
                || lc.cmd == UInt32(LC_LOAD_WEAK_DYLIB)
                || lc.cmd == UInt32(LC_REEXPORT_DYLIB)
                || lc.cmd == UInt32(LC_LOAD_UPWARD_DYLIB) {
                guard cmdSz >= MemoryLayout<dylib_command>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let dcmd = try ctx.headerWindow.extract(
                    dylib_command.self,
                    offset: offset,
                    swap: shouldSwap ? { MachOByteSwap.swapDylibCommand(&$0) } : nil
                )
                let path = String(
                    data: ctx.headerWindow,
                    offset: offset,
                    commandSize: cmdSz,
                    loadCommandString: dcmd.dylib.name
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
                let lc = try ctx.headerWindow.extract(
                    load_command.self,
                    offset: cursor,
                    swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil
                )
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
                    if allowLibSwiftRewrite, let repl = dylibReplaceMap[info.path],
                       let strData = repl.target.data(using: .utf8) {
                        let fixedSz = MemoryLayout<dylib_command>.size
                        let pad = 8 - (strData.count % 8)
                        let newSz = fixedSz + strData.count + pad
                        var dylibInfo = info.cmd.dylib
                        dylibInfo.name = lc_str(offset: UInt32(fixedSz))
                        var cmd = dylib_command(cmd: info.cmd.cmd, cmdsize: UInt32(newSz), dylib: dylibInfo)
                        if shouldSwap {
                            MachOByteSwap.swapDylibCommand(&cmd)
                        }
                        out.append(Data(bytes: &cmd, count: fixedSz))
                        out.append(strData)
                        out.append(Data(count: pad))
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
                out.append(Data(bytes: &catCmd, count: MemoryLayout<build_version_command>.size))
                keptCount += 1
            }

            for (cmdType, dylibPath) in injectDylibPaths where !presentInjectPaths.contains(dylibPath) {
                presentInjectPaths.insert(dylibPath)
                guard let strData = dylibPath.data(using: .utf8) else {
                    throw PlayCoverError.appCorrupted
                }
                let fixedSz = MemoryLayout<dylib_command>.size
                let pad = 8 - (strData.count % 8)
                let newSz = fixedSz + strData.count + pad
                var cmd = dylib_command(
                    cmd: cmdType,
                    cmdsize: UInt32(newSz),
                    dylib: dylib(
                        name: lc_str(offset: UInt32(fixedSz)),
                        timestamp: 2,
                        current_version: 0,
                        compatibility_version: 0
                    )
                )
                if shouldSwap {
                    MachOByteSwap.swapDylibCommand(&cmd)
                }
                out.append(Data(bytes: &cmd, count: fixedSz))
                out.append(strData)
                out.append(Data(count: pad))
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
            let maxAllowedEnd = try earliestContentOffset(in: ctx.headerWindow, totalSize: Int(ctx.sliceSize))
            let hasRoom = newCommandsEnd <= maxAllowedEnd
                && newCommandsEnd <= ctx.headerWindow.count
                && !ctx.headerWindow[commandsEnd..<newCommandsEnd].contains(where: { $0 != 0 })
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
                if newCommandsEnd > commandsEnd {
                    let maxEnd = try earliestContentOffset(in: ctx.headerWindow, totalSize: Int(ctx.sliceSize))
                    let needed = newCommandsEnd - commandsEnd
                    let avail = max(0, maxEnd - commandsEnd)
                    guard newCommandsEnd <= maxEnd, newCommandsEnd <= ctx.headerWindow.count else {
                        throw MachoCapacityError.insufficientLoadCommandSpace(needed: needed, available: avail)
                    }
                    if ctx.headerWindow[commandsEnd..<newCommandsEnd].contains(where: { $0 != 0 }) {
                        throw MachoCapacityError.insufficientLoadCommandSpace(needed: needed, available: 0)
                    }
                }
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
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&header)
        }
        ctx.headerWindow.replaceSubrange(0..<headerSize, with: Data(bytes: &header, count: headerSize))
        return true
    }

    public static func convertMacho(_ macho: URL, inPlace: Bool = false) throws {
        var ctx = try inspectArm64Slice(at: macho, includePadding: true)
        let didModify = try transformLoadCommandsInMemory(
            ctx: &ctx,
            machoURL: macho,
            removeDylibPaths: [],
            injectDylibPaths: []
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

        if let stamp = currentStamp(for: macho) {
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
            let loadCommand = try ctx.headerWindow.extract(load_command.self,
                                                       offset: offset,
                                                       swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
            if [LC_LOAD_WEAK_DYLIB, UInt32(LC_LOAD_DYLIB)].contains(loadCommand.cmd) {
                guard Int(loadCommand.cmdsize) >= MemoryLayout<dylib_command>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let dylibCommand = try ctx.headerWindow.extract(
                    dylib_command.self,
                    offset: offset,
                    swap: shouldSwap ? { MachOByteSwap.swapDylibCommand(&$0) } : nil
                )
                let name = String(data: ctx.headerWindow,
                                  offset: offset,
                                  commandSize: Int(dylibCommand.cmdsize),
                                  loadCommandString: dylibCommand.dylib.name)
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
            if let stamp = currentStamp(for: macho) {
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

        if let stamp = currentStamp(for: macho) {
            verifiedStampsLock.withLock { $0[macho.path] = stamp }
        }
        return outcome.rewroteBinary || outcome.createdSymlink || ctx.isFat || permissionsRepaired
    }

    private static func injectLoadCommandInMemory(
        ctx: inout SliceContext,
        cmdType: UInt32,
        dylibPath: String
    ) throws -> Bool {
        let headerSize = MemoryLayout<mach_header_64>.size
        var header = try ctx.headerWindow.extract(mach_header_64.self)
        let shouldSwap = (header.magic == MH_CIGAM_64)
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&header)
        }

        var alreadyExists = false
        let commandsEnd = try iterateLoadCommands(binary: ctx.headerWindow) { offset, swapCmd in
            let lc = try ctx.headerWindow.extract(
                load_command.self,
                offset: offset,
                swap: swapCmd ? { MachOByteSwap.swapLoadCommand(&$0) } : nil
            )
            if [
                UInt32(LC_REEXPORT_DYLIB),
                UInt32(LC_LOAD_UPWARD_DYLIB),
                UInt32(LC_LOAD_WEAK_DYLIB),
                UInt32(LC_LOAD_DYLIB)
            ].contains(lc.cmd) {
                guard Int(lc.cmdsize) >= MemoryLayout<dylib_command>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let dylibCmd = try ctx.headerWindow.extract(
                    dylib_command.self,
                    offset: offset,
                    swap: swapCmd ? { MachOByteSwap.swapDylibCommand(&$0) } : nil
                )
                let curPath = String(data: ctx.headerWindow,
                                     offset: offset,
                                     commandSize: Int(dylibCmd.cmdsize),
                                     loadCommandString: dylibCmd.dylib.name)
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

        let fixedSize = MemoryLayout<dylib_command>.size
        guard let strData = dylibPath.data(using: .utf8) else {
            throw PlayCoverError.appCorrupted
        }
        let rawLen = fixedSize + strData.count
        let padding = 8 - (rawLen % 8)
        let cmdSize = rawLen + padding
        let injectionEnd = commandsEnd + cmdSize

        let maxAllowedEnd = try earliestContentOffset(in: ctx.headerWindow, totalSize: Int(ctx.sliceSize))
        guard injectionEnd <= maxAllowedEnd,
              injectionEnd <= ctx.headerWindow.count else {
            throw MachoCapacityError.insufficientLoadCommandSpace(
                needed: cmdSize,
                available: max(0, maxAllowedEnd - commandsEnd)
            )
        }
        guard ctx.headerWindow[commandsEnd..<injectionEnd].allSatisfy({ $0 == 0 }) else {
            throw MachoCapacityError.insufficientLoadCommandSpace(needed: cmdSize, available: 0)
        }

        let dylibInfo = dylib(
            name: lc_str(offset: UInt32(fixedSize)),
            timestamp: 2,
            current_version: 0,
            compatibility_version: 0
        )
        var command = dylib_command(cmd: cmdType, cmdsize: UInt32(cmdSize), dylib: dylibInfo)
        if shouldSwap {
            MachOByteSwap.swapDylibCommand(&command)
        }
        var cmdData = Data(bytes: &command, count: fixedSize)
        cmdData.append(strData)
        cmdData.append(Data(count: padding))

        ctx.headerWindow.replaceSubrange(commandsEnd..<injectionEnd, with: cmdData)

        header.ncmds += 1
        header.sizeofcmds += UInt32(cmdSize)
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&header)
        }
        let headerData = Data(bytes: &header, count: headerSize)
        ctx.headerWindow.replaceSubrange(0..<headerSize, with: headerData)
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
            var header = try ctx.headerWindow.extract(mach_header_64.self)
            let shouldSwap = (header.magic == MH_CIGAM_64)
            if shouldSwap {
                MachOByteSwap.swapMachHeader64(&header)
            }

            var matchStart: Int?
            var matchSize: Int = 0
            _ = try iterateLoadCommands(binary: ctx.headerWindow) { offset, swapCmd in
                let lc = try ctx.headerWindow.extract(
                    load_command.self,
                    offset: offset,
                    swap: swapCmd ? { MachOByteSwap.swapLoadCommand(&$0) } : nil
                )
                if [
                    UInt32(LC_REEXPORT_DYLIB),
                    UInt32(LC_LOAD_UPWARD_DYLIB),
                    UInt32(LC_LOAD_WEAK_DYLIB),
                    UInt32(LC_LOAD_DYLIB)
                ].contains(lc.cmd) {
                    guard Int(lc.cmdsize) >= MemoryLayout<dylib_command>.size else {
                        throw PlayCoverError.appCorrupted
                    }
                    let dylibCmd = try ctx.headerWindow.extract(
                        dylib_command.self,
                        offset: offset,
                        swap: swapCmd ? { MachOByteSwap.swapDylibCommand(&$0) } : nil
                    )
                    let curPath = String(data: ctx.headerWindow,
                                         offset: offset,
                                         commandSize: Int(dylibCmd.cmdsize),
                                         loadCommandString: dylibCmd.dylib.name)
                    if targetSet.contains(curPath) {
                        matchStart = offset
                        matchSize = Int(dylibCmd.cmdsize)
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
            if shouldSwap {
                MachOByteSwap.swapMachHeader64(&header)
            }
            ctx.headerWindow.replaceSubrange(0..<headerSize, with: Data(bytes: &header, count: headerSize))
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
            let loadCommand = try commandData.extract(load_command.self,
                                                  offset: commandData.startIndex,
                                                  swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
            if ![LC_LOAD_WEAK_DYLIB,
                 UInt32(LC_LOAD_DYLIB),
                 UInt32(LC_REEXPORT_DYLIB),
                 UInt32(LC_LOAD_UPWARD_DYLIB)].contains(loadCommand.cmd) ||
                Int(loadCommand.cmdsize) < MemoryLayout<dylib_command>.size {
                return false
            }
            let dylibCommand = try commandData.extract(dylib_command.self,
                                                   offset: commandData.startIndex,
                                                   swap: shouldSwap ? { MachOByteSwap.swapDylibCommand(&$0) } : nil)
            if String(data: commandData,
                      offset: commandData.startIndex,
                      commandSize: Int(dylibCommand.cmdsize),
                      loadCommandString: dylibCommand.dylib.name) != rpath {
                return false
            }
            dylibCommandType = dylibCommand.cmd
            oldDylib = dylibCommand.dylib
            return true

        }, with: { shouldSwap in
            guard var newDylib = oldDylib else {
                return nil
            }

            let dylibCommandFixedSize = MemoryLayout<dylib_command>.size
            let stringLength = lib.lengthOfBytes(using: String.Encoding.utf8)
            let padding = 8 - (stringLength % 8)
            let newDylibCommandSize = dylibCommandFixedSize + stringLength + padding

            newDylib.name = lc_str(offset: UInt32(dylibCommandFixedSize))
            var command = dylib_command(cmd: dylibCommandType,
                                        cmdsize: UInt32(newDylibCommandSize),
                                        dylib: newDylib)
            guard let stringData = lib.data(using: String.Encoding.utf8) else {
                print("Failed to replace dylib command: unrecognized character in target path")
                return nil
            }
            if shouldSwap {
                MachOByteSwap.swapDylibCommand(&command)
            }
            var commandData = Data(bytes: &command, count: dylibCommandFixedSize)
            commandData.append(stringData)
            commandData.append(Data(count: padding))
            didReplace = true
            return commandData
        }, atEnd: false, totalSize: totalSize)
        return didReplace
    }

    public static func replaceVersionCommand(_ binary: inout Data, totalSize: Int? = nil) throws {
        if binary.startIndex != 0 {
            binary = Data(binary)
        }
        let headerSize = MemoryLayout<mach_header_64>.size
        guard binary.count >= headerSize else {
            throw PlayCoverError.appCorrupted
        }
        var header = try binary.extract(mach_header_64.self)
        let headerSwapped = (header.magic == MH_CIGAM_64)
        if headerSwapped {
            MachOByteSwap.swapMachHeader64(&header)
        }

        let commandsEnd = headerSize + Int(header.sizeofcmds)
        guard commandsEnd <= binary.count else {
            throw PlayCoverError.appCorrupted
        }

        var filteredCommands = Data()
        filteredCommands.reserveCapacity(Int(header.sizeofcmds) + MemoryLayout<build_version_command>.size)
        var keptCount: UInt32 = 0
        var foundVersionCommand = false

        _ = try iterateLoadCommands(binary: binary) { offset, needSwap in
            let loadCommand = try binary.extract(load_command.self,
                                                 offset: offset,
                                                 swap: needSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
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

        var macCatalystCommand = build_version_command(cmd: UInt32(LC_BUILD_VERSION),
                                                       cmdsize: 24,
                                                       platform: UInt32(PLATFORM_MACCATALYST),
                                                       minos: 0x000b0000,
                                                       sdk: 0x000e0000,
                                                       ntools: 0)
        if headerSwapped {
            MachOByteSwap.swapBuildVersionCommand(&macCatalystCommand)
        }
        filteredCommands.append(Data(bytes: &macCatalystCommand, count: MemoryLayout<build_version_command>.size))
        keptCount += 1

        let newCommandsEnd = headerSize + filteredCommands.count
        if newCommandsEnd > commandsEnd {
            let maxAllowedEnd = try earliestContentOffset(in: binary, totalSize: totalSize)
            let neededGrowth = newCommandsEnd - commandsEnd
            let availableSpace = max(0, maxAllowedEnd - commandsEnd)
            if newCommandsEnd > maxAllowedEnd || newCommandsEnd > binary.count {
                throw MachoCapacityError.insufficientLoadCommandSpace(
                    needed: neededGrowth,
                    available: availableSpace
                )
            }
            if binary[commandsEnd ..< newCommandsEnd].contains(where: { $0 != 0 }) {
                throw MachoCapacityError.insufficientLoadCommandSpace(
                    needed: neededGrowth,
                    available: 0
                )
            }
        } else if newCommandsEnd < commandsEnd {
            binary.replaceSubrange(newCommandsEnd ..< commandsEnd,
                                   with: Data(count: commandsEnd - newCommandsEnd))
        }

        binary.replaceSubrange(headerSize ..< newCommandsEnd, with: filteredCommands)
        header.ncmds = keptCount
        header.sizeofcmds = UInt32(filteredCommands.count)
        if headerSwapped {
            MachOByteSwap.swapMachHeader64(&header)
        }
        binary.replaceSubrange(0 ..< headerSize, with: Data(bytes: &header, count: headerSize))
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
        guard binary.count >= headerSize else {
            throw PlayCoverError.appCorrupted
        }
        var header = try binary.extract(mach_header_64.self)
        let headerSwapped = (header.magic == MH_CIGAM_64)
        if headerSwapped {
            MachOByteSwap.swapMachHeader64(&header)
        }
        var shouldSwap = headerSwapped

        var oldCommandStart = headerSize
        var oldCommandSize: UInt32 = 0
        var foundTarget = false

        let movedCommandsEnd = try iterateLoadCommands(binary: binary) { offset, needSwap in
            let loadCommand = try binary.extract(load_command.self,
                                             offset: offset,
                                             swap: needSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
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
        if injectionEnd > movedCommandsEnd {
            let maxAllowedEnd = try earliestContentOffset(in: binary, totalSize: totalSize)
            let neededGrowth = injectionEnd - movedCommandsEnd
            let availableSpace = max(0, maxAllowedEnd - movedCommandsEnd)
            if injectionEnd > maxAllowedEnd || injectionEnd > binary.count {
                throw MachoCapacityError.insufficientLoadCommandSpace(
                    needed: neededGrowth,
                    available: availableSpace
                )
            }
            if binary[movedCommandsEnd ..< injectionEnd].contains(where: { $0 != 0 }) {
                throw MachoCapacityError.insufficientLoadCommandSpace(
                    needed: neededGrowth,
                    available: 0
                )
            }
        }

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
        if headerSwapped {
            MachOByteSwap.swapMachHeader64(&header)
        }
        let newHeaderData = Data(bytes: &header, count: headerSize)
        binary.replaceSubrange(0..<headerSize, with: newHeaderData)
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
        guard binary.count >= headerSize else {
            throw PlayCoverError.appCorrupted
        }
        var header = try binary.extract(mach_header_64.self)
        guard header.magic == MH_MAGIC_64 || header.magic == MH_CIGAM_64 else {
            throw PlayCoverError.appCorrupted
        }
        var offset = headerSize
        let shouldSwap = header.magic == MH_CIGAM_64
        if shouldSwap {
            MachOByteSwap.swapMachHeader64(&header)
        }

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
            let loadCommand = try binary.extract(load_command.self,
                                             offset: offset,
                                             swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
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
            let loadCommand = try binary.extract(load_command.self,
                                             offset: offset,
                                             swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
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
            let loadCommand = try binary.extract(load_command.self,
                                             offset: offset,
                                             swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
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
            let loadCommand = try binary.extract(load_command.self,
                                             offset: offset,
                                             swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
            if loadCommand.cmd == UInt32(LC_LOAD_DYLIB) {
                guard Int(loadCommand.cmdsize) >= MemoryLayout<dylib_command>.size else {
                    throw PlayCoverError.appCorrupted
                }
                let dylibCommand = try binary.extract(dylib_command.self,
                                                  offset: offset,
                                                  swap: shouldSwap ? { MachOByteSwap.swapDylibCommand(&$0) } : nil)
                let dylibName = String(data: binary,
                                       offset: offset,
                                       commandSize: Int(dylibCommand.cmdsize),
                                       loadCommandString: dylibCommand.dylib.name)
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
