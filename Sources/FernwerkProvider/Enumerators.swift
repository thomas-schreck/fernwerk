import FileProvider
import Foundation

/// Anchors carry the database generation: a new database (deleted, reset)
/// makes old anchors expire instead of returning wrong changes.
enum Anchor {
    static func encode(_ value: Int64, generation: String) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data("\(generation):\(value)".utf8))
    }

    static func decode(_ anchor: NSFileProviderSyncAnchor, generation: String) -> Int64? {
        let text = String(decoding: anchor.rawValue, as: UTF8.self)
        let parts = text.split(separator: ":")
        guard parts.count == 2, parts[0] == generation, let v = Int64(parts[1]) else { return nil }
        return v
    }
}

/// A folder (plan 9.6): `enumerateItems` lists through the daemon and
/// pages; `enumerateChanges` replays the change log for its children.
final class FolderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let provider: Provider
    let folderID: String
    static let pageSize = 2000

    init(provider: Provider, folderID: String) {
        self.provider = provider
        self.folderID = folderID
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let provider = self.provider
        let folderID = self.folderID
        let observer = UncheckedObserver(observer)
        Task {
            do {
                var offset = 0
                let initial =
                    page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
                    || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
                if initial {
                    try await provider.relist(folderID: folderID, force: true)
                } else {
                    offset = Int(String(decoding: page.rawValue, as: UTF8.self)) ?? 0
                }
                let children = try provider.db.children(of: folderID)
                let slice = children.dropFirst(offset).prefix(Self.pageSize)
                observer.value.didEnumerate(slice.map(provider.item))
                let next = offset + slice.count
                observer.value.finishEnumerating(
                    upTo: next < children.count ? NSFileProviderPage(Data(String(next).utf8)) : nil)
            } catch {
                observer.value.finishEnumeratingWithError(provider.fileProviderError(error))
            }
        }
    }

    /// Changes come only through the working set: identifiers are global,
    /// and a move would appear here as a deletion from the old folder
    /// (independent review M3).
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard Anchor.decode(anchor, generation: provider.db.generation) != nil else {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return
        }
        observer.finishEnumeratingChanges(upTo: provider.currentAnchor(), moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(provider.currentAnchor())
    }
}

/// The working set: every known item, every change from the log. A
/// manual refresh request (daemon → generation file) re-lists all folders
/// the system has seen.
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let provider: Provider

    init(provider: Provider) { self.provider = provider }

    func invalidate() {}

    /// All known items. The system enumerates this after an expired anchor
    /// (new database) and drops every item it does not get back.
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let offset = Int(String(decoding: page.rawValue, as: UTF8.self)) ?? 0
        do {
            let rows = try provider.db.all(offset: offset, limit: FolderEnumerator.pageSize)
            observer.didEnumerate(rows.map(provider.item))
            observer.finishEnumerating(
                upTo: rows.count == FolderEnumerator.pageSize
                    ? NSFileProviderPage(Data(String(offset + rows.count).utf8)) : nil)
        } catch {
            observer.finishEnumeratingWithError(provider.fileProviderError(error))
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        provider.confirm(anchor)
        provider.checkManualRefresh()
        // The system confirms an anchor only by enumerating from it, and
        // deletes need the subtree confirmed (D19). After handing over
        // changes, ask once more, so that a folder just put back after a
        // refused delete can be deleted again (D23). The second round finds
        // nothing new and stops.
        if provider.replayChanges(observer, from: anchor, parent: nil) {
            let provider = provider
            Task {
                try? await Task.sleep(for: .seconds(1))
                provider.signalWorkingSet()
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(provider.currentAnchor())
    }
}

/// Observers are used from one task at a time; the system's types are not
/// marked Sendable.
struct UncheckedObserver<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}
