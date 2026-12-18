import CPlayCoverLumineShm
import Darwin
import Foundation
import PlayCoverCore

public enum LumineSHMError: Error, LocalizedError, Equatable, Sendable {
    case invalidBundleID(String)
    case directoryCreationFailed(String)
    case fileOpenFailed(String, Int32)
    case symlinkRejected(String)
    case nonRegularFile(String)
    case shmInitFailed(String)
    case shmWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBundleID(let id):
            return "Invalid bundle identifier '\(id)' for synthetic input SHM."
        case .directoryCreationFailed(let path):
            return "Failed to create synthetic input directory at '\(path)'."
        case .fileOpenFailed(let path, let err):
            return "Failed to open synthetic input SHM '\(path)': errno=\(err)."
        case .symlinkRejected(let path):
            return "Refused symlinked synthetic input SHM path '\(path)'."
        case .nonRegularFile(let path):
            return "Synthetic input SHM path is not a regular file: '\(path)'."
        case .shmInitFailed(let path):
            return "Failed to initialize synthetic input SHM page at '\(path)'."
        case .shmWriteFailed(let path):
            return "Failed to write synthetic input slot to '\(path)'."
        }
    }
}

public final class LuminePlayToolsSHMClient: LumineInputExecutor, @unchecked Sendable {
    public let bundleID: String
    public let shmFileURL: URL
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var mapped: UnsafeMutablePointer<pt_synth_shm_v1_t>?
    private var seq: UInt64 = 0
    private var generation: UInt32 = 1
    private var hostInitialized = false

    public init(bundleID: String, baseDirectoryURL: URL? = nil) {
        self.bundleID = bundleID
        let sanitized = Self.sanitizeBundleID(bundleID)
        let dir = baseDirectoryURL ?? Self.defaultDirectoryURL()
        self.shmFileURL = dir.appendingPathComponent("\(sanitized).shm", isDirectory: false)
    }

    deinit {
        closeDescriptor()
    }

    public static func defaultDirectoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.makedie.MacOver/SyntheticInput", isDirectory: true)
    }

    public static func sanitizeBundleID(_ bundleID: String) -> String {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        var out = String(trimmed.map { ch in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-") {
                return ch
            }
            return "_"
        })
        while out.hasPrefix(".") {
            out.replaceSubrange(out.startIndex...out.startIndex, with: "_")
        }
        while out.contains("..") {
            out = out.replacingOccurrences(of: "..", with: "__")
        }
        if out.isEmpty || out == "." || out == ".." {
            return "unknown"
        }
        return out
    }

    public func openAndInitialize() throws {
        try lock.withLock {
            guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LumineSHMError.invalidBundleID(bundleID)
            }
            try ensureOpenLocked()
            guard let ptr = try ensureMappedLocked(initializeIfUndersized: true) else {
                throw LumineSHMError.shmInitFailed(shmFileURL.path)
            }
            generation = nextMonotonicGenerationLocked(ptr: ptr)
            seq = 0
            guard pc_lumine_shm_init_mapped(ptr, getpid(), generation) else {
                throw LumineSHMError.shmInitFailed(shmFileURL.path)
            }
            hostInitialized = true
        }
    }

    public func setAgentActive(_ active: Bool) throws {
        try lock.withLock {
            try ensureOpenLocked()
            guard let ptr = try ensureMappedLocked(initializeIfUndersized: false),
                  pc_lumine_shm_set_active_mapped(ptr, active) else {
                throw LumineSHMError.shmWriteFailed(shmFileURL.path)
            }
        }
    }

    @discardableResult
    public func sendHeartbeat() -> Bool {
        lock.withLock {
            guard let ptr = mapped else { return false }
            return pc_lumine_shm_touch_heartbeat_mapped(ptr)
        }
    }

    public func setControlMode(_ mode: LumineControlMode) async throws {
        let idleSlice = LuminePreparedSlice(
            desiredMode: mode,
            keyCodes: [],
            mouseButtons: 0,
            dx: 0,
            dy: 0,
            wheel: 0,
            cursorNormX: 0.5,
            cursorNormY: 0.5,
            hasCursorPos: mode == .arbitraryClick,
            linearCamera: mode == .cameraRotate,
            endCameraSwipe: true,
            cameraScale: 1.0
        )
        try await applySlice(idleSlice)
    }

    public func applySlice(_ slice: LuminePreparedSlice) async throws {
        try applySliceSync(slice)
    }

    public func applySliceSync(_ slice: LuminePreparedSlice) throws {
        try lock.withLock {
            try ensureOpenLocked()
            guard let ptr = try ensureMappedLocked(initializeIfUndersized: true) else {
                throw LumineSHMError.shmInitFailed(shmFileURL.path)
            }
            if !hostInitialized {
                generation = nextMonotonicGenerationLocked(ptr: ptr)
                seq = 0
                guard pc_lumine_shm_init_mapped(ptr, getpid(), generation) else {
                    throw LumineSHMError.shmInitFailed(shmFileURL.path)
                }
                hostInitialized = true
            }
            seq &+= 1
            var rawSlot = Self.makeRawSlot(
                seq: seq,
                generation: generation,
                flags: Self.flags(for: slice, active: true),
                slice: slice
            )
            let ok = withUnsafePointer(to: &rawSlot) { slotPtr in
                pc_lumine_shm_write_slot_mapped(ptr, slotPtr, true)
            }
            guard ok else {
                throw LumineSHMError.shmWriteFailed(shmFileURL.path)
            }
        }
    }

    public func releaseAllInputsSync() {
        lock.withLock {
            guard fd >= 0 || (try? ensureOpenLocked()) != nil,
                  let ptr = try? ensureMappedLocked(initializeIfUndersized: false) else { return }
            generation &+= 1
            seq &+= 1
            let releaseSlice = LuminePreparedSlice(
                desiredMode: .off,
                keyCodes: [],
                mouseButtons: 0,
                dx: 0,
                dy: 0,
                wheel: 0,
                cursorNormX: 0.5,
                cursorNormY: 0.5,
                hasCursorPos: false,
                linearCamera: false,
                endCameraSwipe: true,
                cameraScale: 1.0
            )
            let flags = UInt32(PT_SYNTH_CMD_FLAG_RELEASE_ALL | PT_SYNTH_CMD_FLAG_END_CAMERA_SWIPE)
            var rawSlot = Self.makeRawSlot(
                seq: seq,
                generation: generation,
                flags: flags,
                slice: releaseSlice
            )
            _ = withUnsafePointer(to: &rawSlot) { slotPtr in
                pc_lumine_shm_write_slot_mapped(ptr, slotPtr, false)
            }
        }
    }

    public func releaseAllInputs() async {
        releaseAllInputsSync()
    }

    public func pollFeedback() async -> LumineGuestFeedback? {
        lock.withLock {
            if fd < 0 {
                do {
                    try ensureOpenLocked()
                } catch {
                    return nil
                }
            }
            guard let ptr = try? ensureMappedLocked(initializeIfUndersized: false) else {
                return nil
            }
            var guest = pt_synth_guest_page_t()
            guard pc_lumine_shm_read_guest_status_mapped(ptr, &guest, 5) else {
                return nil
            }
            let detail = withUnsafeBytes(of: &guest.guard_trip_detail) { raw -> String in
                let end = raw.firstIndex(of: 0) ?? raw.count
                return String(bytes: raw.prefix(end), encoding: .utf8) ?? ""
            }
            return LumineGuestFeedback(
                guestPID: guest.guest_pid,
                lastConsumedSeq: guest.last_consumed_seq,
                actualMode: LumineControlMode(rawValue: guest.actual_mode) ?? .off,
                agentAttached: guest.agent_attached != 0,
                guardTripReason: LuminePaymentGuardReason(rawValue: guest.guard_trip_reason) ?? .none,
                guardTripGeneration: guest.guard_trip_generation,
                guardTripDetail: detail
            )
        }
    }

    public func closeDescriptor() {
        lock.withLock {
            hostInitialized = false
            if let mapped {
                pc_lumine_shm_unmap(mapped)
                self.mapped = nil
            }
            if fd >= 0 {
                _ = Darwin.close(fd)
                fd = -1
            }
        }
    }

    private func nextMonotonicGenerationLocked(ptr: UnsafeMutablePointer<pt_synth_shm_v1_t>) -> UInt32 {
        var existingMax = generation
        if ptr.pointee.host.magic == PT_SYNTH_SHM_MAGIC,
           ptr.pointee.host.version == PT_SYNTH_SHM_VERSION {
            existingMax = max(existingMax, ptr.pointee.host.generation)
        }
        var existingGuest = pt_synth_guest_page_t()
        if pc_lumine_shm_read_guest_status_mapped(ptr, &existingGuest, 16),
           existingGuest.guard_trip_generation > 0 {
            let clampedGuestGen = UInt32(min(existingGuest.guard_trip_generation, UInt64(UInt32.max - 1)))
            existingMax = max(existingMax, clampedGuestGen)
        }
        let nextGen = existingMax &+ 1
        return (nextGen == 0) ? 1 : nextGen
    }

    private func ensureMappedLocked(initializeIfUndersized: Bool) throws -> UnsafeMutablePointer<pt_synth_shm_v1_t>? {
        if let mapped {
            return mapped
        }
        try ensureOpenLocked()
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw LumineSHMError.nonRegularFile(shmFileURL.path)
        }
        if st.st_size < off_t(PT_SYNTH_SHM_SIZE) {
            guard initializeIfUndersized, ftruncate(fd, off_t(PT_SYNTH_SHM_SIZE)) == 0 else {
                return nil
            }
        }
        guard let ptr = pc_lumine_shm_map(fd) else {
            return nil
        }
        self.mapped = ptr
        return ptr
    }

    private func ensureOpenLocked() throws {
        if fd >= 0 {
            return
        }
        let dirURL = shmFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw LumineSHMError.directoryCreationFailed(dirURL.path)
        }

        let path = shmFileURL.path
        var lst = stat()
        if lstat(path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
            throw LumineSHMError.symlinkRejected(path)
        }

        let opened = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if opened < 0 {
            if errno == ELOOP {
                throw LumineSHMError.symlinkRejected(path)
            }
            throw LumineSHMError.fileOpenFailed(path, errno)
        }

        var st = stat()
        guard fstat(opened, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(opened)
            throw LumineSHMError.nonRegularFile(path)
        }
        _ = Darwin.fchmod(opened, mode_t(0o600))

        self.fd = opened
    }

    private static func flags(for slice: LuminePreparedSlice, active: Bool) -> UInt32 {
        var result: UInt32 = active ? UInt32(PT_SYNTH_CMD_FLAG_ACTIVE) : 0
        if slice.linearCamera {
            result |= UInt32(PT_SYNTH_CMD_FLAG_LINEAR_CAMERA)
        }
        if slice.hasCursorPos {
            result |= UInt32(PT_SYNTH_CMD_FLAG_HAS_CURSOR_POS)
        }
        if slice.endCameraSwipe {
            result |= UInt32(PT_SYNTH_CMD_FLAG_END_CAMERA_SWIPE)
        }
        return result
    }

    private static func makeRawSlot(
        seq: UInt64,
        generation: UInt32,
        flags: UInt32,
        slice: LuminePreparedSlice
    ) -> pt_synth_input_slot_t {
        var slot = pt_synth_input_slot_t()
        slot.seq = seq
        slot.timestamp_ns = DispatchTime.now().uptimeNanoseconds
        slot.flags = flags
        slot.desired_mode = slice.desiredMode.rawValue
        slot.mouse_buttons = slice.mouseButtons
        slot.key_count = UInt8(min(slice.keyCodes.count, Int(PT_SYNTH_MAX_KEYS)))
        slot.dx = slice.dx
        slot.dy = slice.dy
        slot.wheel = slice.wheel
        slot.cursor_norm_x = slice.cursorNormX
        slot.cursor_norm_y = slice.cursorNormY
        slot.camera_scale = slice.cameraScale
        slot.generation = generation

        withUnsafeMutableBytes(of: &slot.key_codes) { raw in
            let typed = raw.bindMemory(to: UInt16.self)
            for idx in 0..<min(slice.keyCodes.count, typed.count) {
                typed[idx] = slice.keyCodes[idx]
            }
        }
        return slot
    }
}
