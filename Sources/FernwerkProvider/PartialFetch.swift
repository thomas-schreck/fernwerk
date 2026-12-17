import FileProvider
import Foundation

/// Plan 9.8: Quick Look and other readers get a range of a large file
/// without the whole download. The range is widened to the alignment and to
/// the read-ahead, read at the version the system asked for and written at
/// its own offsets into a sparse file.
///
/// Read-ahead starts at 1 MiB and grows fourfold, up to 256 MiB, while a
/// reader goes through the file in order: every range costs a few round
/// trips (LSTAT, OPEN, FSTAT), so a sequential read in 1 MiB steps ran at
/// about 1 MB/s (D21).
extension Provider: NSFileProviderPartialContentFetching {
    static let minReadAhead: UInt64 = 1 << 20
    static let maxReadAhead: UInt64 = 256 << 20

    func fetchPartialContents(
        for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
        request: NSFileProviderRequest, minimalRange requestedRange: NSRange, aligningTo alignment: Int,
        options: NSFileProviderFetchContentsOptions = [],
        completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let done = Completion5(completionHandler)
        guard let row = try? db.row(id: Item.databaseID(itemIdentifier)), row.kind == .file else {
            done.call(nil, nil, NSRange(location: 0, length: 0), [], NSFileProviderError(.noSuchItem))
            return progress
        }
        // The system's version must be the one we know; otherwise the file
        // changed and the folder is listed again.
        let current = Item(row, readOnly: false, rootName: "").itemVersion
        // The header names versionNoLongerAvailable for this: the system
        // then asks for the new version instead of retrying the old one
        // (audit C12).
        guard requestedVersion.contentVersion == current.contentVersion else {
            refreshInBackground(row.parentID)
            done.call(nil, nil, NSRange(location: 0, length: 0), [], NSFileProviderError(.versionNoLongerAvailable))
            return progress
        }
        let ahead = readAhead(for: row.id, at: requestedRange)
        let range = Self.aligned(requestedRange, alignment: alignment, size: row.size, readAhead: ahead)
        log.debug(
            "partial: asked \(requestedRange.location, privacy: .public)+\(requestedRange.length, privacy: .public) align \(alignment, privacy: .public) -> \(range.location, privacy: .public)+\(range.length, privacy: .public)"
        )
        progress.totalUnitCount = Int64(max(range.length, 1))
        let transferID = UUID().uuidString
        let client = self.client
        progress.cancellationHandler = { client.cancel(transferID) }
        Task {
            var url: URL?
            do {
                guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
                let target = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
                url = target
                guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                    let handle = FileHandle(forWritingAtPath: target.path)
                else { throw NSFileProviderError(.cannotSynchronize) }
                client.onProgress(transferID) { d, _ in progress.completedUnitCount = Int64(d) }
                defer { client.onProgress(transferID, nil) }
                let byteRange = ByteRange(
                    offset: UInt64(range.location), length: UInt64(range.length), expected: row.entry.version)
                let path = row.path
                _ = try await client.call(RemoteEntry.self) { s, r in
                    s.download(
                        XPCCoding.encode(TransferRequest(mount: self.mount, path: path, transferID: transferID, range: byteRange))
                            ?? Data(), to: handle, reply: r)
                }
                try handle.close()
                progress.completedUnitCount = progress.totalUnitCount
                finishedRange(row.id, range, used: ahead)
                done.call(target, item(row), range, [], nil)
            } catch let e as RemoteError where e.isChangedOnServer {
                if let url { try? FileManager.default.removeItem(at: url) }
                refreshInBackground(row.parentID)
                done.call(nil, nil, NSRange(location: 0, length: 0), [], NSFileProviderError(.versionNoLongerAvailable))
            } catch {
                if let url { try? FileManager.default.removeItem(at: url) }
                done.call(nil, nil, NSRange(location: 0, length: 0), [], fileProviderError(error))
            }
        }
        return progress
    }

    /// Start rounded down, end rounded up to `alignment`, at least
    /// `readAhead` long, never past the end of the file.
    static func aligned(_ r: NSRange, alignment: Int, size: UInt64, readAhead: UInt64 = minReadAhead) -> NSRange {
        let a = UInt64(max(alignment, 1))
        let start = UInt64(max(r.location, 0)) / a * a
        let wanted = max(UInt64(max(r.location, 0) + max(r.length, 0)), start + readAhead)
        let end = min((wanted + a - 1) / a * a, size)
        return NSRange(location: Int(min(start, size)), length: Int(end - min(start, size)))
    }
}

final class Completion5: @unchecked Sendable {
    typealias Handler = (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, Error?) -> Void
    private var f: Handler?
    private let lock = NSLock()
    init(_ f: @escaping Handler) { self.f = f }
    func call(_ u: URL?, _ i: NSFileProviderItem?, _ r: NSRange, _ fl: NSFileProviderMaterializationFlags, _ e: Error?) {
        let g = lock.withLock { () -> Handler? in
            defer { f = nil }
            return f
        }
        g?(u, i, r, fl, e)
    }
}
