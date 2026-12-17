import FileProvider
import Foundation
import UniformTypeIdentifiers
import os

/// Fernwerk's File Provider extension (plan 9): sandboxed, no network, only
/// the app group. Everything remote goes through fernwerkd's files service.
@objc(FernwerkProvider)
final class Provider: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    let domain: NSFileProviderDomain
    let mount: String
    let db: ItemDatabase
    let client = DaemonClient()
    let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "provider")
    private let lock = NSLock()
    private var lastListing: [String: ContinuousClock.Instant] = [:]
    /// Per item: where the last range ended and the next read-ahead.
    private var sequential: [String: (end: Int, readAhead: UInt64)] = [:]
    private var readOnly = false
    private var signalScheduled = false

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        mount = domain.identifier.rawValue
        let container =
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: XPCNames.appGroup)
            ?? FileManager.default.temporaryDirectory
        let dir = container.appendingPathComponent("Library/Application Support/Items", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(domain.identifier.rawValue).sqlite")
        do {
            db = try ItemDatabase(url: url)
        } catch {
            // A broken database is replaced; anchors of the old one expire.
            // With its journal: SQLite would replay a leftover one into the
            // new file (audit C6).
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            db = try! ItemDatabase(url: url)
        }
        super.init()
        // A new database has new identifiers: the system must drop what it
        // knew under the old ones, or every name appears twice.
        if db.isNew, let manager = NSFileProviderManager(for: domain) {
            manager.reimportItems(below: .rootContainer) { [log] error in
                if let error { log.error("reimport failed: \((error as NSError).code, privacy: .public)") }
            }
        }
        Task { await self.loadMountInfo() }
        Task.detached(priority: .background) { [self] in Self.removeOldTemporaryFiles(self.domain) }
    }

    func invalidate() {}

    /// Downloads land in the domain's temporary folder and are handed to the
    /// system; after a crash they stay, up to 256 MiB each. The header gives
    /// that folder to the extension. Only files older than an hour, so a
    /// transfer of another process of this domain is never touched (audit
    /// C14).
    static func removeOldTemporaryFiles(_ domain: NSFileProviderDomain) {
        guard let manager = NSFileProviderManager(for: domain), let dir = try? manager.temporaryDirectoryURL(),
            let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
        else { return }
        let limit = Date().addingTimeInterval(-3600)
        for name in names {
            let path = dir.appendingPathComponent(name).path
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                attrs[.type] as? FileAttributeType == .typeRegular,
                let modified = attrs[.modificationDate] as? Date, modified < limit
            else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func loadMountInfo() async {
        guard let mounts = try? await client.call([MountInfo].self, { s, r in s.mounts(reply: r) }),
            let me = mounts.first(where: { $0.name == mount })
        else { return }
        let changed = lock.withLock {
            defer { readOnly = me.readOnly }
            return readOnly != me.readOnly
        }
        if changed { signal(ItemDatabase.rootID) }
    }

    func readAhead(for id: String, at r: NSRange) -> UInt64 {
        lock.withLock {
            guard let s = sequential[id], r.location >= s.end - Int(Self.minReadAhead), r.location <= s.end else {
                return Self.minReadAhead
            }
            return s.readAhead
        }
    }

    /// `used`: the read-ahead this range was fetched with; a jump elsewhere
    /// started again at the minimum.
    func finishedRange(_ id: String, _ r: NSRange, used: UInt64) {
        lock.withLock {
            let grown = min(used * 4, Self.maxReadAhead)
            if sequential.count > 64 { sequential.removeAll() }
            sequential[id] = (r.location + r.length, grown)
        }
    }

    func item(_ row: ItemDatabase.Row) -> NSFileProviderItem {
        Item(row, readOnly: lock.withLock { readOnly }, rootName: domain.displayName)
    }

    // MARK: Lookup and enumeration

    func item(
        for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        do {
            guard let row = try db.row(id: Item.databaseID(identifier)) else {
                completionHandler(nil, NSFileProviderError(.noSuchItem))
                return Progress()
            }
            completionHandler(item(row), nil)
            // V6 fallback (plan 9.6): a folder looked up is re-listed in the background.
            if row.kind == .directory { refreshInBackground(row.id) }
        } catch {
            completionHandler(nil, fileProviderError(error))
        }
        return Progress()
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws
        -> NSFileProviderEnumerator
    {
        if containerItemIdentifier == .workingSet { return WorkingSetEnumerator(provider: self) }
        if containerItemIdentifier == .trashContainer { throw NSFileProviderError(.noSuchItem) }
        guard let row = try db.row(id: Item.databaseID(containerItemIdentifier)), row.kind == .directory else {
            throw NSFileProviderError(.noSuchItem)
        }
        // Refresh on open, no timers (plan 9.6).
        refreshInBackground(row.id)
        return FolderEnumerator(provider: self, folderID: row.id)
    }

    /// Lists a folder through the daemon and applies the diff. At most once
    /// per 5 s per folder unless forced. Signals the system on changes.
    func relist(folderID: String, force: Bool = false) async throws {
        let now = ContinuousClock.now
        let skip = lock.withLock {
            if !force, let last = lastListing[folderID], now - last < .seconds(5) { return true }
            lastListing[folderID] = now
            return false
        }
        if skip { return }
        // The listing is applied only if nothing changed below the folder
        // meanwhile (a create or rename would be undone); then listed again.
        for attempt in 1 ... 3 {
            guard let folder = try db.row(id: folderID), folder.kind == .directory else { return }
            let path = folder.path
            let result = try await client.call(ListResult.self) { s, r in
                s.list(XPCCoding.encode(PathRequest(mount: self.mount, path: path)) ?? Data(), reply: r)
            }
            do {
                let changed = try db.applyListing(
                    folder: folder, entries: result.entries, now: Int64(Date().timeIntervalSince1970), expectedTree: folder.tree)
                if changed && !force { signal(folderID) }
                return
            } catch ItemDatabase.Failure.staleListing where attempt < 3 {
                continue
            }
        }
    }

    func refreshInBackground(_ folderID: String) {
        Task { try? await self.relist(folderID: folderID) }
    }

    func signal(_ folderID: String) {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        manager.signalEnumerator(for: .workingSet) { _ in }
        manager.signalEnumerator(for: Item.identifier(folderID)) { _ in }
    }

    /// For errors the system should simply try again (header: any error it
    /// does not know is transient; this is the code it names for that).
    static var transient: NSError { NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionReplyInvalid) }

    /// Lists `folderID` again; if it is gone on the server, the folder above
    /// it, and so on, until one listing works and takes the rest away.
    func relistUpwards(from folderID: String) async {
        var id = folderID
        for _ in 0 ..< 64 {
            guard let folder = try? db.row(id: id) else { break }
            do {
                try await relist(folderID: id, force: true)
                signal(id)
                break
            } catch let e as RemoteError where e.code == .noSuchItem && !folder.path.isEmpty {
                id = folder.parentID
            } catch { break }
        }
        signalWorkingSet()
    }

    func signalWorkingSet() {
        NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
    }

    /// A create, rename, upload or delete of the system's own gives the folders
    /// above it new versions. Until the system takes them from the working
    /// set, its base versions are old and a delete of such a folder is
    /// refused; without a signal that lasted until its next poll, about 30
    /// seconds. Coalesced, so copying many files signals a few times only.
    func signalWorkingSetSoon() {
        let schedule = lock.withLock {
            guard !signalScheduled else { return false }
            signalScheduled = true
            return true
        }
        guard schedule else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            lock.withLock { signalScheduled = false }
            signalWorkingSet()
        }
    }

    /// The last working-set anchor the system enumerated changes from: it
    /// has applied everything up to there.
    func confirmedAnchor() -> Int64 {
        (try? db.meta("confirmed")).flatMap { $0.flatMap { Int64($0) } } ?? 0
    }

    func confirm(_ anchor: NSFileProviderSyncAnchor) {
        guard let value = Anchor.decode(anchor, generation: db.generation), value > confirmedAnchor() else { return }
        try? db.setMeta("confirmed", String(value))
    }

    func currentAnchor() -> NSFileProviderSyncAnchor {
        Anchor.encode((try? db.currentAnchor()) ?? 0, generation: db.generation)
    }

    /// Returns true if changes were handed over and no further page follows.
    @discardableResult
    func replayChanges(_ observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor, parent: String?)
        -> Bool
    {
        guard let value = Anchor.decode(anchor, generation: db.generation) else {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return false
        }
        do {
            let c = try db.changes(after: value, parent: parent)
            if !c.deleted.isEmpty { observer.didDeleteItems(withIdentifiers: c.deleted.map(Item.identifier)) }
            if !c.updated.isEmpty { observer.didUpdate(c.updated.filter { $0.id != ItemDatabase.rootID || parent == nil }.map(item)) }
            observer.finishEnumeratingChanges(upTo: Anchor.encode(c.anchor, generation: db.generation), moreComing: c.moreComing)
            return c.anchor > value && !c.moreComing
        } catch ItemDatabase.Failure.anchorExpired {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
        } catch {
            observer.finishEnumeratingWithError(fileProviderError(error))
        }
        return false
    }

    // MARK: Manual refresh (plan 9.6)

    static func readRefreshGeneration(_ mount: String) -> String? {
        guard
            let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: XPCNames.appGroup)?
                .appendingPathComponent("Library/Application Support/Refresh/\(mount)"),
            let data = try? Data(contentsOf: url), data.count < 100
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The last generation seen is kept in the database: the extension may
    /// be started by the very signal that announces a new one.
    func checkManualRefresh() {
        guard let current = Self.readRefreshGeneration(mount) else { return }
        let due = lock.withLock {
            guard (try? db.meta("refresh")) != current else { return false }
            try? db.setMeta("refresh", current)
            return true
        }
        guard due else { return }
        Task { await self.refreshAll() }
    }

    /// Every folder with `listed_at`, breadth-first, four at a time.
    func refreshAll() async {
        guard let folders = try? db.listedFolders() else { return }
        var index = 0
        while index < folders.count {
            let batch = folders[index ..< min(index + 4, folders.count)]
            await withTaskGroup(of: Void.self) { group in
                for f in batch { group.addTask { try? await self.relist(folderID: f.id, force: true) } }
            }
            index += 4
        }
        signal(ItemDatabase.rootID)
        // Uploads that failed for good (a full disk, a server error) wait for
        // the file to change. A manual refresh is the user saying the cause
        // may be gone: the system tries them again (D27). Not
        // excludedFromSync, which would make it delete items on the server.
        if let manager = NSFileProviderManager(for: domain) {
            for code in [NSFileProviderError.Code.cannotSynchronize, .insufficientQuota] {
                manager.signalErrorResolved(NSFileProviderError(code)) { [log] error in
                    if let error { log.error("signalErrorResolved: \((error as NSError).code, privacy: .public)") }
                }
            }
        }
        log.info("\(self.mount, privacy: .public): manual refresh of \(folders.count) folders")
    }

    // MARK: Contents

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let done = Completion3(completionHandler)
        guard let row = try? db.row(id: Item.databaseID(itemIdentifier)), row.kind == .file else {
            done.call(nil, nil, NSFileProviderError(.noSuchItem))
            return progress
        }
        progress.totalUnitCount = Int64(max(row.size, 1))
        let transferID = UUID().uuidString
        let client = self.client
        progress.cancellationHandler = { client.cancel(transferID) }
        Task {
            var url: URL?
            do {
                guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
                let dir = try manager.temporaryDirectoryURL()
                let target = dir.appendingPathComponent(UUID().uuidString)
                url = target
                guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                    let handle = FileHandle(forWritingAtPath: target.path)
                else { throw NSFileProviderError(.cannotSynchronize) }
                client.onProgress(transferID) { d, t in
                    progress.totalUnitCount = Int64(max(t, 1))
                    progress.completedUnitCount = Int64(d)
                }
                defer { client.onProgress(transferID, nil) }
                let path = row.path
                let entry = try await client.call(RemoteEntry.self) { s, r in
                    s.download(
                        XPCCoding.encode(TransferRequest(mount: self.mount, path: path, transferID: transferID)) ?? Data(),
                        to: handle, reply: r)
                }
                try handle.close()
                // Renamed meanwhile: no row at the old path.
                // The item returned must be the current one, also after a
                // rename during the download (audit C11).
                var updated = row
                if let now = try db.row(id: row.id) {
                    updated = try db.upsert(path: now.path, parentID: now.parentID, entry: entry)
                }
                progress.completedUnitCount = progress.totalUnitCount
                done.call(target, item(updated), nil)
            } catch {
                if let url { try? FileManager.default.removeItem(at: url) }
                done.call(nil, nil, fileProviderError(error))
            }
        }
        return progress
    }

    // MARK: Mutations (M4)

    func createItem(
        basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
        options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let done = Completion4(completionHandler)
        let name = itemTemplate.filename
        let type = itemTemplate.contentType ?? .data
        // Symlinks and aliases created locally are excluded from sync (plan 9.3).
        if type.conforms(to: .symbolicLink) || type.conforms(to: .aliasFile) {
            done.call(nil, [], false, NSFileProviderError(.excludedFromSync))
            return progress
        }
        let isFolder = type.conforms(to: .folder) || type.conforms(to: .directory)
        guard case .success = NamePolicy.check(name, isDirectory: isFolder), !Self.isTemporaryName(name) else {
            done.call(nil, [], false, NSFileProviderError(.excludedFromSync))
            return progress
        }
        guard let parent = try? db.row(id: Item.databaseID(itemTemplate.parentItemIdentifier)), parent.kind == .directory else {
            done.call(nil, [], false, NSFileProviderError(.noSuchItem))
            return progress
        }
        let path = ItemDatabase.join(parent.path, name)
        // No contents for a file that is not empty: the system does not have
        // them (a dataless item during reimport). Never write an empty file
        // in its place.
        // Only an explicitly empty file may be created without contents.
        let mayExist = options.contains(.mayAlreadyExist)
        if !isFolder, url == nil, itemTemplate.documentSize??.uint64Value != 0 {
            guard mayExist else {
                done.call(nil, [], false, NSFileProviderError(.cannotSynchronize))
                return progress
            }
            // A reimport: take the server's file if there is one, else tell
            // the system there is nothing to match, as the header asks
            // (audit C10).
            Task {
                do {
                    let existing = try await self.stat(path)
                    guard existing.kind == .file else { return done.call(nil, [], false, nil) }
                    let row = try self.db.upsert(path: path, parentID: parent.id, entry: existing)
                    done.call(self.item(row), [], false, nil)
                } catch let e as RemoteError where e.code == .noSuchItem {
                    done.call(nil, [], false, nil)
                } catch {
                    done.call(nil, [], false, self.fileProviderError(error))
                }
            }
            return progress
        }
        let transferID = UUID().uuidString
        let client = self.client
        progress.cancellationHandler = { client.cancel(transferID) }
        let localTime = (itemTemplate.contentModificationDate ?? nil).map { UInt64(max(0, $0.timeIntervalSince1970)) }
        Task {
            do {
                // Creating never replaces anything on the server (plan 9.7):
                // mkdir and exclusive upload. If the name exists, the server's
                // item is taken when the system said it may already exist
                // (same type only), otherwise it is a collision.
                let entry: RemoteEntry
                var takenFromServer = false
                var finalPath = path
                do {
                    if isFolder {
                        entry = try await client.call(RemoteEntry.self) { s, r in
                            s.mkdir(XPCCoding.encode(PathRequest(mount: self.mount, path: path)) ?? Data(), reply: r)
                        }
                    } else {
                        do {
                            entry = try await upload(url, to: path, replacing: false, transferID: transferID, progress: progress)
                        } catch let e as RemoteError where e.code == .noSuchItem {
                            // The folder was renamed during the upload: once
                            // more at its new path, or the system would make
                            // the folder again beside it (audit C14).
                            guard let now = try? db.row(id: parent.id), now.kind == .directory,
                                Array(now.path.utf8) != Array(parent.path.utf8)
                            else { throw e }
                            finalPath = ItemDatabase.join(now.path, name)
                            // A new id: the daemon may not have released the
                            // first one yet when its reply arrives.
                            let retryID = UUID().uuidString
                            progress.cancellationHandler = {
                                client.cancel(transferID)
                                client.cancel(retryID)
                            }
                            entry = try await upload(url, to: finalPath, replacing: false, transferID: retryID, progress: progress)
                        }
                    }
                } catch let e as RemoteError where e.code == .stopped && !isFolder {
                    // Cancelled from the menu: the new file stays on the Mac,
                    // not synced, until it changes (D25). Only for creating:
                    // after excludedFromSync the system deletes the item on
                    // the server, which for a new file does not exist yet.
                    throw NSFileProviderError(.excludedFromSync)
                } catch let e as RemoteError where e.code == .exists && mayExist {
                    let existing = try await self.stat(finalPath)
                    guard existing.kind == (isFolder ? .directory : .file) else { throw NSFileProviderError(.filenameCollision) }
                    // Taking the server's file replaces the local one. Only
                    // when size and modification time agree; otherwise a
                    // collision, so the system keeps the local copy under a
                    // new name and uploads it (audit C10, review of D27).
                    if !isFolder, let url {
                        if Self.fileSize(url) != existing.size || localTime != existing.mtime {
                            throw NSFileProviderError(.filenameCollision)
                        }
                    }
                    entry = existing
                    takenFromServer = !isFolder
                }
                let row = try db.upsert(path: finalPath, parentID: parent.id, entry: entry)
                done.call(item(row), [], takenFromServer, nil)
                signalWorkingSetSoon()
            } catch {
                done.call(nil, [], false, fileProviderError(error))
            }
        }
        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
        contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let done = Completion4(completionHandler)
        // noSuchItem makes the system delete the local item, with the
        // changes it wanted to upload. So it is the answer only where nothing
        // is lost; otherwise a transient error, and the system learns of the
        // deletion through the working set, where it keeps local changes as
        // a conflict (audit C1).
        let found: ItemDatabase.Row?
        do { found = try db.row(id: Item.databaseID(item.itemIdentifier)) } catch {
            done.call(nil, [], false, Self.transient)
            return progress
        }
        guard var row = found, !row.path.isEmpty else {
            if found == nil, changedFields.contains(.contents) {
                signalWorkingSet()
                done.call(nil, [], false, Self.transient)
            } else {
                done.call(nil, [], false, NSFileProviderError(.noSuchItem))
            }
            return progress
        }
        let transferID = UUID().uuidString
        let client = self.client
        progress.cancellationHandler = { client.cancel(transferID) }
        let newParent = item.parentItemIdentifier
        let newName = item.filename
        Task {
            do {
                // Rename or move first, then contents (last writer wins, plan 9.7).
                if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                    guard let parent = try db.row(id: Item.databaseID(newParent)), parent.kind == .directory
                    else { throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: newParent) }
                    guard case .success = NamePolicy.check(newName, isDirectory: row.kind == .directory),
                        !Self.isTemporaryName(newName)
                    else {
                        // Refused by answering with the server's name, which
                        // the system puts back on disk. Not excludedFromSync:
                        // after it the system deletes the item on the server.
                        guard !changedFields.contains(.contents) else { throw NSFileProviderError(.cannotSynchronize) }
                        done.call(self.item(row), [], false, nil)
                        return
                    }
                    let newPath = ItemDatabase.join(parent.path, newName)
                    if Array(newPath.utf8) != Array(row.path.utf8) {
                        let from = row.path
                        let entry = try await client.call(RemoteEntry.self) { s, r in
                            s.rename(
                                XPCCoding.encode(RenameRequest(mount: self.mount, from: from, to: newPath, overwrite: false))
                                    ?? Data(), reply: r)
                        }
                        row = try db.move(id: row.id, toPath: newPath, parentID: parent.id, entry: entry)
                    }
                }
                // Without a contents file nothing is uploaded: an empty upload
                // would replace the server's data.
                if changedFields.contains(.contents), row.kind == .file, let newContents {
                    let entry = try await upload(newContents, to: row.path, replacing: true, transferID: transferID, progress: progress)
                    row = try db.upsert(path: row.path, parentID: row.parentID, entry: entry)
                }
                // Tags, Finder info, dates and xattrs are not stored: acknowledged and dropped.
                done.call(self.item(row), [], false, nil)
                signalWorkingSetSoon()
            } catch let e as RemoteError where e.code == .noSuchItem && changedFields.contains(.contents) {
                // The file or a folder above it is gone or renamed on the
                // server. Listed again from where the server still agrees.
                log.notice("\(self.mount, privacy: .public): modify: path gone, listing again")
                await relistUpwards(from: row.parentID)
                done.call(nil, [], false, Self.transient)
            } catch {
                done.call(nil, [], false, fileProviderError(error))
            }
        }
        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let done = Completion1(completionHandler)
        let id = Item.databaseID(identifier)
        let lookup: ItemDatabase.Row?
        do { lookup = try db.row(id: id) } catch {
            // Not "unknown": the item would stay on the server and never be
            // shown again (audit C7).
            done.call(Self.transient)
            return Progress()
        }
        guard let found = lookup else {
            done.call(nil)  // not found counts as success
            return Progress()
        }
        guard !found.path.isEmpty else {
            done.call(rejectedDeletion(id))
            return Progress()
        }
        // Only what the system was shown may be deleted (plan 9.7, D19):
        // its base version must be the current one, for a folder including
        // everything below it (tree counter), and nothing in the subtree may
        // be newer than what the system has taken from the working set.
        // Checked and collected in one locked step. Otherwise refused, and
        // the item is reported again with a new version, so a retried old
        // request is refused as well.
        let confirmed = confirmedAnchor()
        var versionMatched = false
        // A folder's version carries `seen`, which the system's own deletes
        // below it do not raise: `rm -rf` deletes the children first and
        // then the folder with the version from before (D27).
        let plan = try? db.deletionPlan(id: id, confirmed: confirmed) { r in
            let current = Item(r, readOnly: false, rootName: "").itemVersion
            versionMatched =
                version.contentVersion == current.contentVersion && version.metadataVersion == current.metadataVersion
            return versionMatched
        }
        guard let (row, below) = plan else {
            log.notice(
                "delete refused: version \(versionMatched ? "current" : "old", privacy: .public), confirmed \(confirmed, privacy: .public), latest \((try? self.db.currentAnchor()) ?? -1, privacy: .public)"
            )
            try? db.touch(id: id)
            done.call(rejectedDeletion(id))
            signal(found.parentID)
            return Progress()
        }
        // The header of deleteItem: without the recursive option a folder
        // that is not empty must be refused (audit C4).
        if row.kind == .directory, !options.contains(.recursive), !below.isEmpty {
            log.notice("delete refused: folder not empty and not recursive")
            try? db.touch(id: id)
            done.call(rejectedDeletion(id))
            signal(found.parentID)
            return Progress()
        }
        Task {
            do {
                var known: [String: WorkerVersion]?
                if row.kind == .directory {
                    var map: [String: WorkerVersion] = [:]
                    let prefix = row.path.unicodeScalars.count + 1
                    for d in below {
                        map[String(String.UnicodeScalarView(d.path.unicodeScalars.dropFirst(prefix)))] = d.entry.version
                    }
                    known = map
                }
                let path = row.path
                let request = RemoveRequest(mount: mount, path: path, expected: row.entry.version, known: known)
                _ = try await client.call(Int.self) { s, r in s.remove(XPCCoding.encode(request) ?? Data(), reply: r) }
                try db.remove(id: row.id, own: true)
                done.call(nil)
                signalWorkingSetSoon()
            } catch let e as RemoteError where e.code == .noSuchItem {
                try? db.remove(id: row.id, own: true)
                done.call(nil)
                signalWorkingSetSoon()
            } catch let e as RemoteError where [.refused, .permissionDenied, .deletionRejected].contains(e.code) {
                // Also when the server refused part of a folder: what was
                // deleted before that is gone and must not stay listed.
                // Changed on the server or unknown children: refused (V4). The
                // item and what is now in it are listed again and reported as
                // updated, so the system puts them back.
                if row.kind == .directory { try? await relist(folderID: row.id, force: true) }
                try? await relist(folderID: row.parentID, force: true)
                try? db.touch(id: row.id)
                done.call(rejectedDeletion(row.id))
                signal(row.parentID)
            } catch let e as RemoteError where e.code == .readOnly {
                done.call(rejectedDeletion(row.id))
            } catch {
                done.call(fileProviderError(error))
            }
        }
        return Progress()
    }

    // MARK: Helpers

    static func fileSize(_ url: URL) -> UInt64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value
    }

    /// A refusal carries the item's current state: only with it does the
    /// system put the item back on disk; a bare `deletionRejected` made it
    /// retry the delete with backoff and left the folder missing (D23).
    private func rejectedDeletion(_ id: String) -> Error {
        guard let row = try? db.row(id: id) else { return NSFileProviderError(.deletionRejected) }
        return NSError.fileProviderErrorForRejectedDeletion(of: item(row))
    }

    private func stat(_ path: String) async throws -> RemoteEntry {
        try await client.call(RemoteEntry.self) { s, r in
            s.stat(XPCCoding.encode(PathRequest(mount: self.mount, path: path)) ?? Data(), reply: r)
        }
    }

    /// Uploads `url` (nil: an empty file) through the daemon.
    private func upload(_ url: URL?, to path: String, replacing: Bool, transferID: String, progress: Progress) async throws
        -> RemoteEntry
    {
        var source = url
        var temporary: URL?
        if source == nil {
            guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
            let empty = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
            FileManager.default.createFile(atPath: empty.path, contents: nil)
            source = empty
            temporary = empty
        }
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        guard let source, let handle = FileHandle(forReadingAtPath: source.path) else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        defer { try? handle.close() }
        client.onProgress(transferID) { d, t in
            progress.totalUnitCount = Int64(max(t, 1))
            progress.completedUnitCount = Int64(d)
        }
        defer { client.onProgress(transferID, nil) }
        return try await client.call(RemoteEntry.self) { s, r in
            s.upload(
                XPCCoding.encode(TransferRequest(mount: self.mount, path: path, transferID: transferID, replacing: replacing))
                    ?? Data(), from: handle, reply: r)
        }
    }

    static func isTemporaryName(_ name: String) -> Bool { name.hasPrefix(".fernwerk-") && name.hasSuffix(".part") }

    /// Plan 9.9. Logged with the error's kind only (no paths or names).
    func fileProviderError(_ error: Error) -> Error {
        let kind: String
        if let e = error as? RemoteError {
            kind = "remote \(e.code.rawValue)"
        } else {
            let n = error as NSError
            kind = "\(n.domain) \(n.code)"
        }
        log.error("\(self.mount, privacy: .public): \(kind, privacy: .public)")
        return mapError(error)
    }

    private func mapError(_ error: Error) -> Error {
        if (error as NSError).domain == NSFileProviderErrorDomain { return error }
        guard let e = error as? RemoteError else { return NSFileProviderError(.cannotSynchronize) }
        switch e.code {
        case .noSuchItem: return NSFileProviderError(.noSuchItem)
        case .permissionDenied, .readOnly: return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        case .cancelled, .stopped: return CocoaError(.userCancelled)
        case .serverUnreachable: return NSFileProviderError(.serverUnreachable)
        case .notAuthenticated: return NSFileProviderError(.notAuthenticated)
        case .insufficientQuota: return NSFileProviderError(.insufficientQuota)
        case .exists: return NSFileProviderError(.filenameCollision)
        case .deletionRejected: return NSFileProviderError(.deletionRejected)
        case .refused: return NSFileProviderError(.cannotSynchronize)
        // Not excludedFromSync: for an existing item the system would then
        // delete it on the server (header of NSFileProviderErrorExcludedFromSync).
        case .invalidPath: return NSFileProviderError(.cannotSynchronize)
        case .unknownMount, .pendingReload: return NSFileProviderError(.providerNotFound)
        case .failed: return NSFileProviderError(.cannotSynchronize)
        }
    }
}

// Completion handlers are called exactly once (plan 9.7).
final class Completion1: @unchecked Sendable {
    private var f: ((Error?) -> Void)?
    private let lock = NSLock()
    init(_ f: @escaping (Error?) -> Void) { self.f = f }
    func call(_ e: Error?) {
        let g = lock.withLock { () -> ((Error?) -> Void)? in
            defer { f = nil }
            return f
        }
        g?(e)
    }
}

final class Completion3: @unchecked Sendable {
    private var f: ((URL?, NSFileProviderItem?, Error?) -> Void)?
    private let lock = NSLock()
    init(_ f: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) { self.f = f }
    func call(_ u: URL?, _ i: NSFileProviderItem?, _ e: Error?) {
        let g = lock.withLock { () -> ((URL?, NSFileProviderItem?, Error?) -> Void)? in
            defer { f = nil }
            return f
        }
        g?(u, i, e)
    }
}

final class Completion4: @unchecked Sendable {
    private var f: ((NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void)?
    private let lock = NSLock()
    init(_ f: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) { self.f = f }
    func call(_ i: NSFileProviderItem?, _ fields: NSFileProviderItemFields, _ b: Bool, _ e: Error?) {
        let g = lock.withLock { () -> ((NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void)? in
            defer { f = nil }
            return f
        }
        g?(i, fields, b, e)
    }
}
