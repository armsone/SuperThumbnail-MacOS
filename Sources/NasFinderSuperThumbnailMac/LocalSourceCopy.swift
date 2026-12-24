import CryptoKit
import Darwin
import Foundation

/// Copies the already locked source descriptor (via `dup`, never a re-open) into the private workspace while hashing.
/// Within `copy`, only EINTR on `read` is retried: at most `maxReadInterruptRetries` times, on the same descriptor at the same offset.
/// Every other errno fails at once, naming the phase, errno and copied offset. Nothing is written, hashed or counted for a
/// read that did not return bytes. `copyRetryingSizeMismatch` may restart the whole copy once for the transient read errnos
/// (EIO, ETIMEDOUT, EAGAIN, ECONNRESET); writes are never retried.
enum LocalSourceCopier {
    static let maxReadInterruptRetries = 3
    static let defaultChunkSize = 512 * 1024

    /// Transient source-read failures worth one restart-from-zero attempt. Writes and every other read errno are never retried.
    private static let transientReadErrorCodes: Set<Int32> = [EIO, ETIMEDOUT, EAGAIN, ECONNRESET]
    /// Marks the read-phase NSError thrown for a transient errno so the outer copy can recognise it without retrying writes.
    private static let transientReadErrorMarkerKey = "com.nasfinder.localsourcecopier.transientReadError"
    /// A WebDAV cache can keep filling after a short read. Limit idle time as well as total wait.
    private static let maxIdleSizePollSeconds = 10.0
    private static let maxTransientSizePollSeconds = 120.0
    private static let transientSizePollIntervalSeconds = 0.5

    /// Injection seam; the defaults are the real syscalls.
    struct Hooks {
        var read: (Int32, UnsafeMutableRawPointer, Int) -> Int = { Darwin.read($0, $1, $2) }
        var write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    }

    private static func isTransientReadError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.userInfo[transientReadErrorMarkerKey] != nil
    }

    private static func markTransientReadError(_ error: NSError) -> NSError {
        var userInfo = error.userInfo
        userInfo[transientReadErrorMarkerKey] = true
        return NSError(domain: error.domain, code: error.code, userInfo: userInfo)
    }

    /// A cancellable, interrupted-sleep-tolerant pause. Cancellation is checked before and after every chunk.
    private static func cancellableSleep(_ interval: TimeInterval) throws {
        var remaining = UInt64(max(0, interval) * 1_000_000_000)
        while remaining > 0 {
            try Task.checkCancellation()
            let chunk = min(remaining, UInt64(100_000_000))
            var request = timespec(tv_sec: 0, tv_nsec: Int(chunk))
            var unsleptRequest = request
            let status = nanosleep(&request, &unsleptRequest)
            if status != 0 {
                let err = errno
                if err == EINTR {
                    // nanosleep reports the unslept remainder; resume from that instead of overshooting.
                    let unslept = UInt64(max(0, unsleptRequest.tv_sec)) * 1_000_000_000 + UInt64(max(0, unsleptRequest.tv_nsec))
                    remaining = min(remaining, unslept)
                    continue
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "원본 크기 대기 중 대기 실패 (errno \(err))"])
            }
            remaining -= chunk
        }
        try Task.checkCancellation()
    }

    /// Waits while the locked source has the same dev/inode but a temporarily smaller size.
    /// Returns nil when the identity changes, the size overshoots, or either deadline expires.
    private static func waitForSourceSize(
        sourceFD: Int32,
        starting: LocalFileIdentity,
        expected: LocalFileIdentity,
        inspect: (Int32) throws -> LocalFileIdentity,
        onProgress: (Double, String) -> Void
    ) throws -> LocalFileIdentity? {
        var current = starting
        guard current.device == expected.device, current.inode == expected.inode else { return nil }
        if current.size == expected.size { return current }
        guard current.size < expected.size else { return nil }

        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + maxTransientSizePollSeconds
        var idleDeadline = start + maxIdleSizePollSeconds
        var highWater = current.size
        onProgress(0, "원본 크기 확인 중 · NAS 응답 대기")
        while current.size < expected.size {
            try Task.checkCancellation()
            let remaining = min(idleDeadline, deadline) - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            try cancellableSleep(min(transientSizePollIntervalSeconds, remaining))
            try Task.checkCancellation()
            let next = try inspect(sourceFD)
            guard next.device == expected.device, next.inode == expected.inode else { return nil }
            if next.size > highWater {
                highWater = next.size
                idleDeadline = ProcessInfo.processInfo.systemUptime + maxIdleSizePollSeconds
                onProgress(0, "원본 크기 확인 중 · NAS 응답 대기")
            }
            current = next
        }
        guard current.size == expected.size else { return nil }
        return current
    }

    /// One bounded recovery for transient source-read failures and for a transient byte-count discrepancy (e.g. WebDAV
    /// returning more/fewer bytes than the file size). A transient read error gets at most one restart from offset 0 after the
    /// locked descriptor is confirmed unchanged; a size discrepancy restarts the copy once after that same confirmation.
    /// A temporarily smaller source size is polled (same dev/inode, cancellable short sleeps) for at most 10 seconds without growth or 120 seconds total before
    /// the restart. Changed identity or a size that never matches `expected` is never accepted. The second result is returned
    /// as is; the caller still requires an exact byte count and the unchanged identity checks. No trimming, padding or size
    /// acceptance happens here.
    static func copyRetryingSizeMismatch(
        sourceFD: Int32,
        to destURL: URL,
        fileSize: Int64,
        expected: LocalFileIdentity,
        inspect: (Int32) throws -> LocalFileIdentity = { try LocalFileIdentity.inspect(fd: $0) },
        chunkSize: Int = defaultChunkSize,
        hooks: Hooks = Hooks(),
        onProgress: (Double, String) -> Void
    ) throws -> (sha256: String, copiedBytes: Int64, retried: Bool) {
        var transientReadRetryUsed = false

        // Runs one copy; a transient read error gets exactly one restart from zero after the identity is confirmed.
        func copyAllowingTransientReadRetry() throws -> (sha256: String, copiedBytes: Int64) {
            do {
                return try copy(sourceFD: sourceFD, to: destURL, fileSize: fileSize, chunkSize: chunkSize, hooks: hooks, onProgress: onProgress)
            } catch {
                guard !transientReadRetryUsed, LocalSourceCopier.isTransientReadError(error) else { throw error }
                try Task.checkCancellation()
                let observed = try inspect(sourceFD)
                guard let settled = try waitForSourceSize(sourceFD: sourceFD, starting: observed, expected: expected,
                                                         inspect: inspect, onProgress: onProgress),
                      settled.isSameFile(as: expected) else { throw error }
                // Own workspace partial only (the copy is read-only 0400 and was created by this attempt); never touches the source.
                try withFileErrorPhase("원본 복사 재시도 준비") {
                    try FileManager.default.removeItem(at: destURL)
                }
                transientReadRetryUsed = true
                return try copy(sourceFD: sourceFD, to: destURL, fileSize: fileSize, chunkSize: chunkSize, hooks: hooks, onProgress: onProgress)
            }
        }

        let first = try copyAllowingTransientReadRetry()
        guard first.copiedBytes != fileSize else { return (first.sha256, first.copiedBytes, transientReadRetryUsed) }
        try Task.checkCancellation()

        var inspected = try inspect(sourceFD)
        if inspected.size != expected.size {
            guard let settled = try waitForSourceSize(sourceFD: sourceFD, starting: inspected, expected: expected, inspect: inspect, onProgress: onProgress) else {
                return (first.sha256, first.copiedBytes, transientReadRetryUsed)
            }
            inspected = settled
        }
        // A changed identity or a size that never reaches the expected value is never accepted; return the first result.
        guard inspected.isSameFile(as: expected) else { return (first.sha256, first.copiedBytes, transientReadRetryUsed) }
        // Own workspace partial only (the copy is read-only 0400 and was created by this attempt); never touches the source.
        try withFileErrorPhase("원본 복사 크기 불일치 재시도 준비") {
            try FileManager.default.removeItem(at: destURL)
        }
        let second = try copyAllowingTransientReadRetry()
        return (second.sha256, second.copiedBytes, true)
    }

    static func copy(
        sourceFD: Int32,
        to destURL: URL,
        fileSize: Int64,
        chunkSize: Int = defaultChunkSize,
        hooks: Hooks = Hooks(),
        onProgress: (Double, String) -> Void
    ) throws -> (sha256: String, copiedBytes: Int64) {
        let dupSourceFD = dup(sourceFD)
        guard dupSourceFD >= 0 else {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "원본 디스크립터 복제 실패 (errno \(err))"])
        }
        let sourceHandle = FileHandle(fileDescriptor: dupSourceFD, closeOnDealloc: true)
        defer { withExtendedLifetime(sourceHandle) {} } // the duplicate stays open (and is closed) with the copy
        // The retry promise is a restart from zero: never assume the offset, require the actual result.
        let seekResult = lseek(dupSourceFD, 0, SEEK_SET)
        guard seekResult == 0 else {
            let err = seekResult < 0 ? errno : 0
            throw fileErrorAddingPhase(
                NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "원본 읽기 위치를 처음으로 되돌리지 못했습니다 (errno \(err), 결과 \(seekResult))"]),
                phase: "원본 복사 시작 위치 설정"
            )
        }

        let destFD = open(destURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard destFD >= 0 else {
            let err = errno
            throw fileErrorAddingPhase(
                NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "복사 대상 파일 생성 실패 (errno \(err))"]),
                phase: "원본 복사 대상 생성"
            )
        }
        let destHandle = FileHandle(fileDescriptor: destFD, closeOnDealloc: true)
        defer { try? destHandle.close() }

        var hasher = SHA256()
        var copied: Int64 = 0
        var lastReportedPercent = -1
        var buffer = [UInt8](repeating: 0, count: max(1, chunkSize))
        onProgress(0, "다운로드 중")
        while true {
            try Task.checkCancellation()
            var retries = 0
            var count = 0
            while true {
                count = buffer.withUnsafeMutableBytes { hooks.read(dupSourceFD, $0.baseAddress!, $0.count) }
                if count >= 0 { break }
                let err = errno
                let phase = "원본 복사 읽기 (offset \(copied)/\(fileSize))"
                guard err == EINTR else {
                    let error = fileErrorAddingPhase(
                        NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "원본 복사 읽기 실패 (errno \(err))"]),
                        phase: phase
                    ) as NSError
                    guard transientReadErrorCodes.contains(err) else { throw error }
                    throw markTransientReadError(error)
                }
                if retries >= maxReadInterruptRetries {
                    throw fileErrorAddingPhase(
                        NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "원본 복사 읽기 실패 (errno \(err), \(maxReadInterruptRetries)회 재시도 후)"]),
                        phase: phase
                    )
                }
                retries += 1
                try Task.checkCancellation()
            }
            if count == 0 { break }

            let chunk = Data(buffer[0..<count])
            try withFileErrorPhase("원본 복사 쓰기 (offset \(copied)/\(fileSize))") { try hooks.write(destHandle, chunk) }
            hasher.update(data: chunk)
            copied += Int64(count)
            if fileSize > 0 {
                // Cap at 0.99 until the copy size and source identity are verified.
                let fraction = min(0.99, Double(copied) / Double(fileSize))
                let percent = Int(fraction * 100)
                if percent != lastReportedPercent {
                    lastReportedPercent = percent
                    onProgress(fraction, "다운로드 중")
                }
            }
        }
        try withFileErrorPhase("원본 복사 동기화 (offset \(copied)/\(fileSize))") { try destHandle.synchronize() }
        try withFileErrorPhase("원본 복사본 권한 설정") {
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: destURL.path)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), copied)
    }
}
