import FileProvider
import Foundation

/// The extension's connection to fernwerkd's files service. The extension
/// pins the daemon's requirement (plan 8.1) and exports the progress
/// callback.
final class DaemonClient: NSObject, ProgressXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var progressHandlers: [String: @Sendable (UInt64, UInt64) -> Void] = [:]

    private func current() -> NSXPCConnection {
        lock.withLock {
            if let connection { return connection }
            let c = NSXPCConnection(machServiceName: XPCNames.files, options: [])
            c.setCodeSigningRequirement(XPCNames.daemon)
            c.remoteObjectInterface = NSXPCInterface(with: FilesXPC.self)
            c.exportedInterface = NSXPCInterface(with: ProgressXPC.self)
            c.exportedObject = self
            c.invalidationHandler = { [weak self] in self?.lock.withLock { self?.connection = nil } }
            c.interruptionHandler = { [weak self] in self?.lock.withLock { self?.connection = nil } }
            c.resume()
            connection = c
            return c
        }
    }

    func progress(_ transferID: String, done: UInt64, total: UInt64) {
        let handler = lock.withLock { progressHandlers[transferID] }
        handler?(done, total)
    }

    func onProgress(_ id: String, _ handler: (@Sendable (UInt64, UInt64) -> Void)?) {
        lock.withLock { progressHandlers[id] = handler }
    }

    /// One call; a broken connection is `serverUnreachable`.
    func call<T: Decodable & Sendable>(
        _ type: T.Type, _ body: @escaping (FilesXPC, @escaping @Sendable (Data?, Data?) -> Void) -> Void
    ) async throws -> T {
        let connection = current()
        return try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                if once.take() { continuation.resume(throwing: RemoteError(.serverUnreachable, error.localizedDescription)) }
            }
            guard let service = proxy as? FilesXPC else {
                if once.take() { continuation.resume(throwing: RemoteError(.serverUnreachable)) }
                return
            }
            body(service) { @Sendable data, error in
                guard once.take() else { return }
                if let error {
                    let e = (try? XPCCoding.decode(RemoteError.self, error)) ?? RemoteError(.failed)
                    continuation.resume(throwing: e)
                    return
                }
                do { continuation.resume(returning: try XPCCoding.decode(type, data)) } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func cancel(_ transferID: String) {
        (current().remoteObjectProxyWithErrorHandler { @Sendable _ in } as? FilesXPC)?.cancel(transferID)
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}
