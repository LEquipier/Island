import Darwin
import Foundation

/// The remote may disconnect while bytes are in flight. SIGPIPE defaults to
/// terminating a GUI process, so suppress that signal on this descriptor only.
enum PipeWriter {
    static func send(_ data: Data, to handle: FileHandle, timeout: TimeInterval) throws {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1, fcntl(fd, F_SETNOSIGPIPE, 1) >= 0,
            fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0
        else { throw POSIXError(.EBADF) }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw POSIXError(.ETIMEDOUT) }
                var watch = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&watch, 1, Int32(min(250, ceil(remaining * 1000))))
                if ready == 0 || ready == -1 && errno == EINTR { continue }
                guard ready > 0, watch.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0 else {
                    throw POSIXError(.EPIPE)
                }
                let written = Darwin.write(fd, base.advanced(by: offset), min(32 * 1024, bytes.count - offset))
                if written < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard written > 0 else { throw POSIXError(.EPIPE) }
                offset += written
            }
        }
    }
}
