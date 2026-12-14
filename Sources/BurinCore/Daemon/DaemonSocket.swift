//
//  DaemonSocket.swift
//  BurinCore
//
//  Unix-domain-socket helpers for workspace service clients.
//
//  All `sockaddr_un` setup, raw `read`/`write` loops, and pointer rebinding
//  live in this file. Both sides of the wire must speak the same framing and
//  the same platform-quirk rules (SIGPIPE, sun_path length, backlog size), and
//  duplicating that across the server and client historically drifted. Keeping
//  it here means a future migration to swift-nio (or swift-system sockets,
//  when they ship) is a single-file swap.
//
//  Framing is newline-delimited JSON: each message is a JSON object followed by
//  a single 0x0A. Responses are always a single line.
//
//  Threading: every helper is synchronous and safe to call from any thread.
//  The server dispatches each client onto a background GCD queue and the
//  client blocks on the calling thread.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum DaemonSocket {

    static let defaultBacklog: Int32 = 64
    static let maxRequestBytes = 16 * 1024 * 1024

    enum ReadOutcome {
        /// Full line read; `Data` excludes the newline terminator.
        case line(Data)
        /// Peer closed the connection before any bytes were read.
        case empty
        /// Peer closed after sending a partial payload that did not terminate with a newline.
        case eof(partial: Data)
        /// `read(2)` failed with the given errno and human-readable detail.
        case error(errno: Int32, detail: String)
        /// Request exceeded `maxRequestBytes` without a newline; connection should be dropped.
        case oversized(bytesRead: Int)
    }

    enum WriteOutcome {
        case success
        case shortWrite(written: Int, expected: Int)
        case error(errno: Int32, detail: String)
    }

    // MARK: - Socket creation

    /// Open a client-side AF_UNIX/SOCK_STREAM socket and connect it to `path`.
    /// Returns the fd on success, nil on failure. SIGPIPE is disabled via the
    /// platform-appropriate mechanism — SO_NOSIGPIPE on Darwin, process-level
    /// SIG_IGN on Linux via `ProcessSignalSupport.ignoreSIGPIPE`.
    static func openUnixClientSocket(path: String) -> Int32? {
        let fd = makeStreamSocket()
        guard fd >= 0 else { return nil }
        disableSigPipe(fd: fd)

        guard connectUnixSocket(fd: fd, path: path) else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Create + bind + listen an AF_UNIX/SOCK_STREAM server socket at `path`.
    /// Removes any stale socket file first. The socket file is created
    /// owner-only (mode 0600) so other local users cannot connect to it.
    static func openUnixServerSocket(path: String, backlog: Int32 = defaultBacklog) -> Int32? {
        unlink(path)
        let fd = makeStreamSocket()
        guard fd >= 0 else { return nil }
        disableSigPipe(fd: fd)

        // An AF_UNIX socket inherits the process umask at bind time. The default
        // 0022 umask would create it world-connectable (0755) in a shared /tmp,
        // letting any local user drive the daemon's RPC surface. Tighten umask
        // across the bind so the file is created 0600 atomically (no exposure
        // window), restore it, then chmod as a belt-and-suspenders in case a
        // looser umask was somehow already in effect.
        let previousMask = umask(0o177)
        let didBind = bindUnixSocket(fd: fd, path: path)
        umask(previousMask)
        guard didBind else {
            close(fd)
            return nil
        }
        chmod(path, 0o600)

        guard listen(fd, backlog) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Accept the next pending client. Returns nil when the listener was closed
    /// (normal shutdown) or when `accept` returned a recoverable error.
    static func acceptClient(listenerFD: Int32) -> Int32? {
        let clientFD = accept(listenerFD, nil, nil)
        guard clientFD >= 0 else { return nil }
        disableSigPipe(fd: clientFD)
        return clientFD
    }

    /// Close a listener fd, issuing `shutdown(SHUT_RDWR)` first so pending
    /// accepts wake up. The inout parameter is reset to -1 on success.
    static func closeListener(fd: inout Int32) {
        guard fd >= 0 else { return }
        _ = shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
        fd = -1
    }

    /// Apply `SO_RCVTIMEO` so reads fail with EAGAIN after `seconds`. Callers
    /// may still see 0 (EOF) or a successful read before the deadline.
    static func setReadTimeout(fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    // MARK: - Line-based framing

    /// Read until the next 0x0A newline, at most `maxBytes` total. The newline
    /// is consumed but not included in the returned data. Uses chunked reads
    /// (4 KiB at a time) rather than byte-by-byte to keep syscall counts low
    /// even when the daemon is under CPU contention.
    static func readLine(fd: Int32, maxBytes: Int = maxRequestBytes) -> ReadOutcome {
        var buffer = Data()
        let chunkSize = 4096
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let n = chunk.withUnsafeMutableBufferPointer { ptr in
                read(fd, ptr.baseAddress, ptr.count)
            }

            if n > 0 {
                let count = Int(n)
                if let newlineOffset = chunk.prefix(count).firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: chunk[0..<newlineOffset])
                    return .line(buffer)
                }
                buffer.append(contentsOf: chunk[0..<count])
                if buffer.count > maxBytes {
                    return .oversized(bytesRead: buffer.count)
                }
                continue
            }

            if n == 0 {
                return buffer.isEmpty ? .empty : .eof(partial: buffer)
            }

            let capturedErrno = errno
            return .error(errno: capturedErrno, detail: String(cString: strerror(capturedErrno)))
        }
    }

    /// Write `payload` followed by a 0x0A newline. Loops until the full buffer
    /// is flushed or an error / short-write occurs.
    static func writeLine(fd: Int32, payload: Data) -> WriteOutcome {
        var frame = payload
        frame.append(0x0A)

        return frame.withUnsafeBytes { ptr -> WriteOutcome in
            guard let base = ptr.baseAddress else { return .success }
            var sent = 0
            while sent < frame.count {
                let remaining = frame.count - sent
                let result = write(fd, base.advanced(by: sent), remaining)
                if result < 0 {
                    let capturedErrno = errno
                    return .error(
                        errno: capturedErrno,
                        detail: String(cString: strerror(capturedErrno))
                    )
                }
                if result == 0 {
                    return .shortWrite(written: sent, expected: frame.count)
                }
                sent += result
            }
            return .success
        }
    }

    // MARK: - Internals

    private static func makeStreamSocket() -> Int32 {
        #if canImport(Glibc)
        return socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        return socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
    }

    private static func disableSigPipe(fd: Int32) {
        #if canImport(Darwin)
        var value: Int32 = 1
        _ = withUnsafePointer(to: &value) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
        }
        #endif
        // Linux has no SO_NOSIGPIPE; ProcessSignalSupport.ignoreSIGPIPE() sets
        // SIG_IGN process-wide instead. Both the daemon and the CLI invoke that
        // at startup.
    }

    private static func withSockaddrUn<T>(
        path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
    ) -> T? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            pathBytes.withUnsafeBufferPointer { buf in
                raw.copyMemory(from: buf.baseAddress!, byteCount: buf.count)
            }
        }
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                body(sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func bindUnixSocket(fd: Int32, path: String) -> Bool {
        guard let result = withSockaddrUn(path: path, { sockPtr, length in
            bind(fd, sockPtr, length)
        }) else {
            return false
        }
        return result == 0
    }

    private static func connectUnixSocket(fd: Int32, path: String) -> Bool {
        guard let result = withSockaddrUn(path: path, { sockPtr, length in
            connect(fd, sockPtr, length)
        }) else {
            return false
        }
        return result == 0
    }
}
