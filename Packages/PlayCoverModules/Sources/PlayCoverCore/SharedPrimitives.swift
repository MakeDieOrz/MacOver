import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Security

public struct FileStatStamp: Codable, Equatable, Hashable, Sendable {
    public let inode: UInt64
    public let size: Int64
    public let mtimeSec: Int
    public let mtimeNSec: Int

    public init(inode: UInt64, size: Int64, mtimeSec: Int, mtimeNSec: Int) {
        self.inode = inode
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNSec = mtimeNSec
    }

    public init?(url: URL, followSymlinks: Bool = true) {
        var st = Darwin.stat()
        let rc = followSymlinks ? stat(url.path, &st) : Darwin.lstat(url.path, &st)
        guard rc == 0 else { return nil }
        self.inode = UInt64(st.st_ino)
        self.size = st.st_size
        self.mtimeSec = st.st_mtimespec.tv_sec
        self.mtimeNSec = st.st_mtimespec.tv_nsec
    }
}

public enum POSIXFileIO {
    public static func preadExact(
        fd: Int32,
        buffer: UnsafeMutableRawPointer,
        count: Int,
        offset: off_t
    ) -> Bool {
        var totalRead = 0
        while totalRead < count {
            let n = Darwin.pread(fd, buffer.advanced(by: totalRead), count - totalRead, offset + off_t(totalRead))
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                return false
            } else if errno != EINTR {
                return false
            }
        }
        return true
    }

    public static func pwriteAll(fd: Int32, data: Data, offset: UInt64 = 0) throws {
        var currentOffset = offset
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), rawBuf.count - written, off_t(currentOffset))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw POSIXError(.EIO)
                }
                written += n
                currentOffset += UInt64(n)
            }
        }
    }

    public static func writeAll(fd: Int32, buffer: UnsafeRawPointer, count: Int) throws {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, buffer.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 {
                throw POSIXError(.EIO)
            }
            offset += n
        }
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            try writeAll(fd: fd, buffer: base, count: rawBuf.count)
        }
    }

    public static func writevAll(fd: Int32, header: Data, body: Data) throws {
        try header.withUnsafeBytes { hRaw in
            try body.withUnsafeBytes { bRaw in
                let hBase = hRaw.baseAddress
                let bBase = bRaw.baseAddress
                var hOff = 0
                var bOff = 0
                while hOff < hRaw.count || bOff < bRaw.count {
                    var iovs: [iovec] = []
                    if hOff < hRaw.count, let hBase {
                        iovs.append(iovec(iov_base: UnsafeMutableRawPointer(mutating: hBase.advanced(by: hOff)),
                                          iov_len: hRaw.count - hOff))
                    }
                    if bOff < bRaw.count, let bBase {
                        iovs.append(iovec(iov_base: UnsafeMutableRawPointer(mutating: bBase.advanced(by: bOff)),
                                          iov_len: bRaw.count - bOff))
                    }
                    let wrote = iovs.withUnsafeMutableBufferPointer { buf -> Int in
                        guard let ptr = buf.baseAddress else { return 0 }
                        return Darwin.writev(fd, ptr, Int32(buf.count))
                    }
                    if wrote < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if wrote == 0 { throw POSIXError(.EIO) }
                    var rem = wrote
                    if hOff < hRaw.count {
                        let take = min(rem, hRaw.count - hOff)
                        hOff += take
                        rem -= take
                    }
                    if rem > 0 {
                        bOff += min(rem, bRaw.count - bOff)
                    }
                }
            }
        }
    }

    public static func connectUnixSocket(path: String, timeoutSeconds: TimeInterval? = nil) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        if let timeoutSeconds {
            let clampedSec = max(1, Int(ceil(timeoutSeconds)))
            var tv = timeval(tv_sec: clampedSec, tv_usec: 0)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathUTF8 = Array(path.utf8CString)
        guard pathUTF8.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            _ = Darwin.close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (idx, byte) in pathUTF8.enumerated() {
                raw[idx] = UInt8(bitPattern: byte)
            }
        }
        let len = socklen_t(MemoryLayout<sa_family_t>.size + 1 + pathUTF8.count)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, len)
            }
        }
        if rc != 0 {
            let err = errno
            _ = Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ECONNREFUSED)
        }
        return fd
    }

    public static func randomHexToken(byteCount: Int = 24) -> String {
        var bytes = [UInt8](repeating: 0, count: max(1, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    public static func readRegularFileNoFollow(at url: URL, maxBytes: Int = 64 * 1024 * 1024) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EFTYPE)
        }
        var data = Data()
        if st.st_size > 0 && st.st_size <= Int64(maxBytes) {
            data.reserveCapacity(Int(st.st_size))
        }
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            if n > maxBytes - data.count {
                throw POSIXError(.EFBIG)
            }
            data.append(buf, count: n)
        }
        return data
    }

    public static func writeFileAtomicallyNoFollow(
        data: Data,
        to destinationURL: URL,
        permissions: mode_t = 0o600,
        directoryPermissions: mode_t? = nil
    ) throws {
        let parentDir = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentDir.path) {
            let attrs: [FileAttributeKey: Any]? = directoryPermissions.map {
                [.posixPermissions: NSNumber(value: $0)]
            }
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: attrs
            )
        }
        var isParentDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isParentDir),
              isParentDir.boolValue else {
            throw POSIXError(.ENOTDIR)
        }
        var parentLinkStat = stat()
        if let directoryPermissions,
           Darwin.lstat(parentDir.path, &parentLinkStat) == 0,
           (parentLinkStat.st_mode & S_IFMT) == S_IFDIR,
           parentLinkStat.st_uid == Darwin.geteuid() {
            _ = Darwin.chmod(parentDir.path, directoryPermissions)
        }
        var destStat = stat()
        if Darwin.lstat(destinationURL.path, &destStat) == 0,
           (destStat.st_mode & S_IFMT) != S_IFREG {
            throw POSIXError(.EFTYPE)
        }

        let tmpURL = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var moved = false
        var fdClosed = false
        defer {
            if !fdClosed { _ = Darwin.close(fd) }
            if !moved { _ = Darwin.unlink(tmpURL.path) }
        }
        try writeAll(fd: fd, data: data)
        if Darwin.fchmod(fd, permissions) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        _ = Darwin.fsync(fd)
        fdClosed = true
        if Darwin.close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.rename(tmpURL.path, destinationURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        moved = true
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func sha256Hex(fileAt url: URL) throws -> String {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EACCES)
        }
        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: 128 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            buf.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: n))
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public enum POSIXDirWalker {
    public struct Entry {
        public let namePtr: UnsafePointer<CChar>
        public let nameLen: Int
        public let objType: fsobj_type_t
        public let allocatedBytes: UInt64
        public let extFlags: UInt64
    }

    public static func walkEntries(
        dirFD: Int32,
        includeAllocSize: Bool = false,
        includeExtFlags: Bool = false,
        bulkBuf: UnsafeMutableRawPointer,
        bulkBufSize: Int,
        visitor: (Entry) -> Void
    ) {
        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE))
        if includeAllocSize {
            al.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
        }
        if includeExtFlags {
            al.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
        }
        let options = UInt64(FSOPT_NOFOLLOW) | (includeExtFlags ? UInt64(FSOPT_ATTR_CMN_EXTENDED) : 0)
        var needsFallback = false
        var yieldedAny = false

        while true {
            let count = getattrlistbulk(dirFD, &al, bulkBuf, bulkBufSize, options)
            if count < 0 {
                if errno == EINTR { continue }
                needsFallback = !yieldedAny
                break
            }
            if count == 0 { break }
            var offset = 0
            for _ in 0..<count {
                guard offset + 4 <= bulkBufSize else { break }
                let entryPtr = bulkBuf.advanced(by: offset)
                let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLen >= 4 + MemoryLayout<attribute_set_t>.size,
                      offset + entryLen <= bulkBufSize else { break }
                offset += entryLen
                let ret = entryPtr.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
                var cursor = 4 + MemoryLayout<attribute_set_t>.size
                guard (ret.commonattr & UInt32(ATTR_CMN_NAME)) != 0,
                      cursor + MemoryLayout<attrreference_t>.size <= entryLen else { continue }
                let ref = entryPtr.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
                guard ref.attr_dataoffset >= 0 else { continue }
                let nameOffset = cursor + Int(ref.attr_dataoffset)
                guard nameOffset >= 0, nameOffset < entryLen else { continue }
                let namePtr = entryPtr.advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
                let nameLen = strnlen(namePtr, entryLen - nameOffset)
                guard nameLen > 0, !isDotOrDotDot(namePtr, len: nameLen) else { continue }
                cursor += MemoryLayout<attrreference_t>.size

                var objType: fsobj_type_t = 0
                if (ret.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    guard cursor + MemoryLayout<fsobj_type_t>.size <= entryLen else { continue }
                    objType = entryPtr.loadUnaligned(fromByteOffset: cursor, as: fsobj_type_t.self)
                    cursor += MemoryLayout<fsobj_type_t>.size
                } else {
                    var childSt = stat()
                    if Darwin.fstatat(dirFD, namePtr, &childSt, AT_SYMLINK_NOFOLLOW) == 0 {
                        let mode = childSt.st_mode & S_IFMT
                        if mode == S_IFDIR {
                            objType = UInt32(VDIR.rawValue)
                        } else if mode == S_IFREG {
                            objType = UInt32(VREG.rawValue)
                        } else if mode == S_IFLNK {
                            objType = UInt32(VLNK.rawValue)
                        }
                    }
                }
                var allocLen: Int64 = -1
                var dataLen: Int64 = -1
                if (ret.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
                    guard cursor + MemoryLayout<Int64>.size <= entryLen else { continue }
                    allocLen = entryPtr.loadUnaligned(fromByteOffset: cursor, as: Int64.self)
                    cursor += MemoryLayout<Int64>.size
                }
                if (ret.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                    guard cursor + MemoryLayout<Int64>.size <= entryLen else { continue }
                    dataLen = entryPtr.loadUnaligned(fromByteOffset: cursor, as: Int64.self)
                    cursor += MemoryLayout<Int64>.size
                }
                var extFlags: UInt64 = 0
                if (ret.forkattr & UInt32(ATTR_CMNEXT_EXT_FLAGS)) != 0 {
                    guard cursor + MemoryLayout<UInt64>.size <= entryLen else { continue }
                    extFlags = entryPtr.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                }
                let bytes: UInt64 = allocLen >= 0 ? UInt64(allocLen) : (dataLen >= 0 ? UInt64(dataLen) : 0)
                yieldedAny = true
                visitor(Entry(
                    namePtr: namePtr,
                    nameLen: nameLen,
                    objType: objType,
                    allocatedBytes: bytes,
                    extFlags: extFlags
                ))
            }
        }

        if needsFallback {
            let dupFD = Darwin.dup(dirFD)
            guard dupFD >= 0 else { return }
            guard let dir = Darwin.fdopendir(dupFD) else {
                _ = Darwin.close(dupFD)
                return
            }
            defer { _ = Darwin.closedir(dir) }
            Darwin.rewinddir(dir)
            while let ent = Darwin.readdir(dir) {
                var nameTuple = ent.pointee.d_name
                let namLen = Int(ent.pointee.d_namlen)
                withUnsafePointer(to: &nameTuple) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { namePtr in
                        guard namLen > 0, !isDotOrDotDot(namePtr, len: namLen) else { return }
                        var childSt = stat()
                        var objType: fsobj_type_t = 0
                        var bytes: UInt64 = 0
                        if includeAllocSize || ent.pointee.d_type == DT_UNKNOWN {
                            guard Darwin.fstatat(dirFD, namePtr, &childSt, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                            let mode = childSt.st_mode & S_IFMT
                            if mode == S_IFREG {
                                objType = UInt32(VREG.rawValue)
                                let alloc = Int64(childSt.st_blocks) * 512
                                bytes = UInt64(max(0, alloc > 0 ? alloc : Int64(childSt.st_size)))
                            } else if mode == S_IFDIR {
                                objType = UInt32(VDIR.rawValue)
                            } else if mode == S_IFLNK {
                                objType = UInt32(VLNK.rawValue)
                            }
                        } else if ent.pointee.d_type == DT_DIR {
                            objType = UInt32(VDIR.rawValue)
                        } else if ent.pointee.d_type == DT_REG {
                            objType = UInt32(VREG.rawValue)
                        } else if ent.pointee.d_type == DT_LNK {
                            objType = UInt32(VLNK.rawValue)
                        }
                        visitor(Entry(
                            namePtr: namePtr,
                            nameLen: namLen,
                            objType: objType,
                            allocatedBytes: bytes,
                            extFlags: 0
                        ))
                    }
                }
            }
        }
    }

    private static func isDotOrDotDot(_ namePtr: UnsafePointer<CChar>, len: Int) -> Bool {
        if len == 1 && namePtr[0] == 0x2E { return true }
        if len == 2 && namePtr[0] == 0x2E && namePtr[1] == 0x2E { return true }
        return false
    }
}

public enum SecCodeHelper {
    public struct SigningInfo: Sendable {
        public let isSigned: Bool
        public let infoPlistSealed: Bool
        public let teamIdentifier: String?
        public let cdHashData: Data?
        public let certificateSubjectSummaries: [String]
    }

    public static func signingInfo(for url: URL) -> SigningInfo? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }
        return signingInfo(for: code)
    }

    public static func signingInfo(for code: SecStaticCode) -> SigningInfo? {
        var infoCF: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        if status == errSecCSUnsigned {
            return SigningInfo(
                isSigned: false, infoPlistSealed: false, teamIdentifier: nil,
                cdHashData: nil, certificateSubjectSummaries: []
            )
        }
        guard status == errSecSuccess, let info = infoCF as? [String: Any] else {
            return nil
        }
        let certs = (info[kSecCodeInfoCertificates as String] as? [SecCertificate]) ?? []
        let summaries = certs.compactMap { SecCertificateCopySubjectSummary($0) as String? }
        return SigningInfo(
            isSigned: true,
            infoPlistSealed: info[kSecCodeInfoPList as String] != nil,
            teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
            cdHashData: info[kSecCodeInfoUnique as String] as? Data,
            certificateSubjectSummaries: summaries
        )
    }

    public static func entitlementsDictionary(for url: URL) -> [String: Any]? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        if status == errSecCSUnsigned { return [:] }
        guard status == errSecSuccess, let info = infoCF as? [String: Any] else { return nil }
        return info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
    }
}

public struct RingBuffer<Element: Sendable>: Sendable {
    private var storage: [Element?]
    private var head: Int = 0
    public private(set) var count: Int = 0
    public let capacity: Int

    public init(capacity: Int = 60) {
        self.capacity = max(1, capacity)
        self.storage = Array(repeating: nil, count: self.capacity)
    }

    public mutating func append(_ element: Element) {
        storage[head] = element
        head = (head + 1) % capacity
        if count < capacity { count += 1 }
    }

    public func orderedElements() -> [Element] {
        guard count > 0 else { return [] }
        var result: [Element] = []
        result.reserveCapacity(count)
        let start = (head - count + capacity) % capacity
        for idx in 0..<count {
            if let item = storage[(start + idx) % capacity] {
                result.append(item)
            }
        }
        return result
    }
}

public enum SystemProxyConfig {
    public struct Endpoint: Equatable, Sendable {
        public let host: String
        public let port: UInt16?
        public let isSOCKS: Bool
        public let exceptions: [String]
    }

    public static func currentSettings() -> [String: Any]? {
        CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
    }

    public static func preferredUpstreamProxy(
        from settings: [String: Any]? = currentSettings(),
        requirePort: Bool = false
    ) -> Endpoint? {
        guard let settings else { return nil }
        let exceptions = settings[kCFNetworkProxiesExceptionsList as String] as? [String] ?? []
        let candidates: [(String, String, String, Bool)] = [
            (kCFNetworkProxiesHTTPSEnable as String, kCFNetworkProxiesHTTPSProxy as String,
             kCFNetworkProxiesHTTPSPort as String, false),
            (kCFNetworkProxiesHTTPEnable as String, kCFNetworkProxiesHTTPProxy as String,
             kCFNetworkProxiesHTTPPort as String, false),
            (kCFNetworkProxiesSOCKSEnable as String, kCFNetworkProxiesSOCKSProxy as String,
             kCFNetworkProxiesSOCKSPort as String, true)
        ]
        for (enableKey, hostKey, portKey, isSOCKS) in candidates {
            if let endpoint = validEndpoint(
                settings: settings,
                enableKey: enableKey,
                hostKey: hostKey,
                portKey: portKey,
                requirePort: requirePort
            ) {
                return Endpoint(host: endpoint.host, port: endpoint.port, isSOCKS: isSOCKS, exceptions: exceptions)
            }
        }
        return nil
    }

    public static func validEndpoint(
        settings: [String: Any],
        enableKey: String,
        hostKey: String,
        portKey: String,
        requirePort: Bool = false
    ) -> (host: String, port: UInt16?)? {
        guard (settings[enableKey] as? NSNumber)?.boolValue == true,
              let rawHost = settings[hostKey] as? String else { return nil }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              !host.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              !host.contains(" "),
              !host.contains("@") else { return nil }
        if let rawPort = (settings[portKey] as? NSNumber)?.intValue, rawPort > 0, rawPort <= 65_535 {
            return (host, UInt16(rawPort))
        }
        return requirePort ? nil : (host, nil)
    }
}

public enum AtomicDirectorySwap {
    public static func swapFileOrDirectory(tempURL: URL, into destinationURL: URL, permissions: UInt16? = nil) throws {
        if let permissions {
            _ = Darwin.chmod(tempURL.path, mode_t(permissions))
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            if Darwin.renamex_np(tempURL.path, destinationURL.path, UInt32(RENAME_SWAP)) == 0 {
                _ = Darwin.unlink(tempURL.path)
                try? fm.removeItem(at: tempURL)
                return
            }
            if Darwin.rename(tempURL.path, destinationURL.path) == 0 {
                return
            }
            _ = try fm.replaceItemAt(
                destinationURL,
                withItemAt: tempURL,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
            return
        }
        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            if errno == EXDEV {
                try fm.moveItem(at: tempURL, to: destinationURL)
                return
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
    }
}

public enum HostIPClassifier {
    public enum Category: Equatable, Sendable {
        case loopback
        case unspecified
        case linkLocal
        case privateLAN
        case cgnat
        case multicastReserved
        case publicRoute
    }

    public static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    public static func classify(_ rawHost: String, allowInetAton: Bool = true) -> Category? {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return nil }
        if host == "localhost" { return .loopback }

        var ipv4 = in_addr()
        if Darwin.inet_pton(AF_INET, host, &ipv4) == 1 || (allowInetAton && Darwin.inet_aton(host, &ipv4) == 1) {
            return classifyIPv4(UInt32(bigEndian: ipv4.s_addr))
        }

        var ipv6 = in6_addr()
        if Darwin.inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            guard bytes.count == 16 else { return nil }
            if bytes[0] == 0xFF { return .multicastReserved }
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return .linkLocal }
            if (bytes[0] & 0xFE) == 0xFC { return .privateLAN }
            if bytes[0] == 0x20 && bytes[1] == 0x02 {
                // 6to4 (2002::/16): inspect embedded IPv4 unless treating all 6to4 as reserved.
                let embedded = (UInt32(bytes[2]) << 24)
                    | (UInt32(bytes[3]) << 16)
                    | (UInt32(bytes[4]) << 8)
                    | UInt32(bytes[5])
                let inner = classifyIPv4(embedded)
                return inner == .publicRoute ? .multicastReserved : inner
            }
            let isWellKnownNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64
                && bytes[2] == 0xFF && bytes[3] == 0x9B
                && bytes[4..<12].allSatisfy { $0 == 0 }
            let isLocalNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64
                && bytes[2] == 0xFF && bytes[3] == 0x9B
                && bytes[4] == 0x00 && bytes[5] == 0x01
            if isWellKnownNAT64 || isLocalNAT64 {
                let inner = classifyIPv4(embeddedIPv4(bytes))
                return inner == .publicRoute ? .multicastReserved : inner
            }
            let first10Zero = bytes[0..<10].allSatisfy { $0 == 0 }
            let isCompat = first10Zero && bytes[10] == 0 && bytes[11] == 0
            let isMapped = first10Zero && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isCompat {
                if bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0 {
                    if bytes[15] == 0 { return .unspecified }
                    if bytes[15] == 1 { return .loopback }
                }
                return classifyIPv4(embeddedIPv4(bytes))
            }
            if isMapped {
                return classifyIPv4(embeddedIPv4(bytes))
            }
            return .publicRoute
        }
        return nil
    }

    private static func embeddedIPv4(_ bytes: [UInt8]) -> UInt32 {
        (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
    }

    private static func classifyIPv4(_ hostOrder: UInt32) -> Category {
        let firstOctet = hostOrder >> 24
        if firstOctet == 127 { return .loopback }
        if firstOctet == 0 { return .unspecified }
        if firstOctet >= 224 { return .multicastReserved }
        if (hostOrder & 0xFFFF_0000) == 0xA9FE_0000 { return .linkLocal }
        if firstOctet == 10 || (hostOrder & 0xFFF0_0000) == 0xAC10_0000 || (hostOrder & 0xFFFF_0000) == 0xC0A8_0000 {
            return .privateLAN
        }
        if (hostOrder & 0xFFC0_0000) == 0x6440_0000 { return .cgnat }
        return .publicRoute
    }
}

public enum LoopbackPeerIdentity {
    public static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        constantTimeEquals(Data(lhs.utf8), Data(rhs.utf8))
    }

    public static func bsdInfo(for pid: pid_t) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let copied = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return copied >= size ? info : nil
    }

    public static func executablePath(for pid: pid_t, resolvingSymlinks: Bool = false) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        guard let rawPath = String(bytes: bytes, encoding: .utf8), !rawPath.isEmpty else {
            return nil
        }
        return resolvingSymlinks ? URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path : rawPath
    }

    public static func process(
        _ pid: pid_t,
        ownsLocalTCPPort port: UInt16,
        connectedToPort remotePort: UInt16 = 0
    ) -> Bool {
        guard pid > 0, port > 0 else { return false }
        let fdInfoSize = MemoryLayout<proc_fdinfo>.stride
        var fdInfos = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
        var actualSize = fdInfos.withUnsafeMutableBytes { raw -> Int32 in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        if actualSize >= Int32(fdInfos.count * fdInfoSize) {
            let estimatedSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            if estimatedSize > actualSize {
                let count = Int(estimatedSize) / fdInfoSize + 32
                fdInfos = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
                actualSize = fdInfos.withUnsafeMutableBytes { raw -> Int32 in
                    proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
                }
            }
        }
        guard actualSize > 0 else { return false }
        let fdCount = Int(actualSize) / fdInfoSize
        let targetNetPort = Int32(port.bigEndian)
        let expectedRemoteNetPort = Int32(remotePort.bigEndian)
        for idx in 0..<fdCount {
            let info = fdInfos[idx]
            guard info.proc_fdtype == PROX_FDTYPE_SOCKET else { continue }
            var sockInfo = socket_fdinfo()
            let sockSize = proc_pidfdinfo(
                pid,
                info.proc_fd,
                PROC_PIDFDSOCKETINFO,
                &sockInfo,
                Int32(MemoryLayout<socket_fdinfo>.size)
            )
            guard sockSize == Int32(MemoryLayout<socket_fdinfo>.size) else { continue }
            let family = sockInfo.psi.soi_family
            guard family == AF_INET || family == AF_INET6 else { continue }
            guard sockInfo.psi.soi_kind == SOCKINFO_TCP else { continue }
            let ini = sockInfo.psi.soi_proto.pri_tcp.tcpsi_ini
            if ini.insi_lport == targetNetPort,
               remotePort == 0 || ini.insi_fport == expectedRemoteNetPort {
                return true
            }
        }
        return false
    }

    public static func findSameUIDPeerPID(peerPort: UInt16, listenPort: UInt16) -> pid_t? {
        let uid = Darwin.getuid()
        let estimatedBytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard estimatedBytes > 0 else { return nil }
        let count = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 32
        var pids = [pid_t](repeating: 0, count: count)
        let actualBytes = pids.withUnsafeMutableBytes { raw -> Int32 in
            proc_listpids(UInt32(PROC_UID_ONLY), uid, raw.baseAddress, Int32(raw.count))
        }
        guard actualBytes > 0 else { return nil }
        let pidCount = Int(actualBytes) / MemoryLayout<pid_t>.stride
        for idx in 0..<pidCount {
            let pid = pids[idx]
            guard pid > 0 else { continue }
            if process(pid, ownsLocalTCPPort: peerPort, connectedToPort: listenPort) {
                return pid
            }
        }
        return nil
    }
}
