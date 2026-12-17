import Foundation

/// The byte stream an SFTP session runs on. In the worker it is the ssh
/// process's stdin and stdout (inherited descriptors, plan 4.2); in tests a
/// local `sftp-server` or a pipe pair.
public protocol ByteTransport: Sendable {
    /// Up to `maxLength` bytes; empty at end of stream.
    func read(maxLength: Int) async throws -> Data
    /// Queues `data` for writing, in call order. Write errors surface as end
    /// of stream on the reading side (the peer is gone).
    func send(_ data: Data)
    /// Closes the writing side after queued data; the peer sees end of input.
    func close()
}

/// A transport over two file descriptors, which it owns.
public final class FileDescriptorTransport: ByteTransport, @unchecked Sendable {
    private let readFD: Int32
    private let writeFD: Int32
    private let readQueue = DispatchQueue(label: "de.schreck-thomas.fernwerk.sftp.read")
    private let writeQueue = DispatchQueue(label: "de.schreck-thomas.fernwerk.sftp.write")
    // Only touched on writeQueue.
    private var writeClosed = false

    public init(readFD: Int32, writeFD: Int32) {
        self.readFD = readFD
        self.writeFD = writeFD
        // A write to a pipe whose reader died must be an error, not SIGPIPE
        // killing the whole process.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
    }

    deinit {
        Darwin.close(readFD)
        if !writeClosed { Darwin.close(writeFD) }
    }

    public func read(maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            // Holds self: the descriptor stays open (and its number unused by
            // anything else) until this read has returned.
            readQueue.async { [self] in
                var buffer = [UInt8](repeating: 0, count: maxLength)
                while true {
                    let n = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, maxLength) }
                    if n >= 0 {
                        c.resume(returning: Data(buffer[0 ..< n]))
                        return
                    }
                    if errno != EINTR {
                        c.resume(throwing: SFTPError.connectionLost)
                        return
                    }
                }
            }
        }
    }

    public func send(_ data: Data) {
        writeQueue.async { [self] in
            guard !writeClosed else { return }
            let ok = data.withUnsafeBytes { raw -> Bool in
                var done = 0
                while done < raw.count {
                    let n = Darwin.write(writeFD, raw.baseAddress! + done, raw.count - done)
                    if n > 0 {
                        done += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            if !ok { closeWriteSide() }
        }
    }

    public func close() {
        writeQueue.async { [self] in closeWriteSide() }
    }

    private func closeWriteSide() {
        guard !writeClosed else { return }
        writeClosed = true
        Darwin.close(writeFD)
    }
}

/// A child process speaking SFTP on stdin/stdout: `sftp-server` in tests,
/// ssh in tools outside the worker.
public final class ProcessTransport: ByteTransport, @unchecked Sendable {
    public let process: Process
    private let inner: FileDescriptorTransport

    public init(executable: URL, arguments: [String], stderr: FileHandle? = FileHandle.nullDevice) throws {
        let input = Pipe()
        let output = Pipe()
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = stderr
        try process.run()
        inner = FileDescriptorTransport(
            readFD: dup(output.fileHandleForReading.fileDescriptor),
            writeFD: dup(input.fileHandleForWriting.fileDescriptor))
        try? input.fileHandleForReading.close()
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
    }

    public func read(maxLength: Int) async throws -> Data { try await inner.read(maxLength: maxLength) }
    public func send(_ data: Data) { inner.send(data) }

    public func close() {
        inner.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
    }

    /// Kills the process (tests: the connection drops).
    public func kill() { process.terminate() }
}
