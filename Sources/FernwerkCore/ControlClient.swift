import Foundation

/// The app's and CLI's connection to fernwerkd's control service. The
/// client pins the daemon's requirement too (plan 8.1).
public final class ControlClient: @unchecked Sendable {
    public enum Failure: Error, CustomStringConvertible {
        case unreachable(String)
        case remote(RemoteError)
        case timeout

        public var description: String {
            switch self {
            case .unreachable(let m): L("fernwerkd is not reachable: %@", m)
            case .remote(let e): e.description
            case .timeout: L("fernwerkd did not answer in time.")
            }
        }
    }

    private let connection: NSXPCConnection

    public init() {
        connection = NSXPCConnection(machServiceName: XPCNames.control, options: [])
        connection.setCodeSigningRequirement(XPCNames.daemon)
        connection.remoteObjectInterface = NSXPCInterface(with: ControlXPC.self)
        connection.resume()
    }

    deinit { connection.invalidate() }

    /// Calls the service and waits up to `timeout` seconds.
    public func call<T: Decodable>(
        _ type: T.Type, timeout: TimeInterval = 30,
        _ body: (ControlXPC, @escaping @Sendable (Data?, Data?) -> Void) -> Void
    ) throws(Failure) -> T {
        let box = ResultBox()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            box.set(.failure(.unreachable(error.localizedDescription)))
        }
        guard let service = proxy as? ControlXPC else { throw .unreachable("no proxy") }
        body(service) { data, error in
            if let error, let e = try? XPCCoding.decode(RemoteError.self, error) {
                box.set(.failure(.remote(e)))
            } else {
                box.set(.success(data ?? Data()))
            }
        }
        guard let result = box.wait(timeout) else { throw .timeout }
        switch result {
        case .failure(let f): throw f
        case .success(let data):
            do { return try XPCCoding.decode(type, data) } catch { throw .unreachable("bad reply") }
        }
    }

    public func ping(timeout: TimeInterval = 5) throws(Failure) -> String {
        let box = ResultBox()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            box.set(.failure(.unreachable(error.localizedDescription)))
        }
        guard let service = proxy as? ControlXPC else { throw .unreachable("no proxy") }
        service.ping { box.set(.success(Data($0.utf8))) }
        guard let result = box.wait(timeout) else { throw .timeout }
        switch result {
        case .failure(let f): throw f
        case .success(let d): return String(decoding: d, as: UTF8.self)
        }
    }
}

final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: Result<Data, ControlClient.Failure>?

    func set(_ r: Result<Data, ControlClient.Failure>) {
        let first = lock.withLock {
            guard result == nil else { return false }
            result = r
            return true
        }
        if first { semaphore.signal() }
    }

    func wait(_ timeout: TimeInterval) -> Result<Data, ControlClient.Failure>? {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        return lock.withLock { result }
    }
}
