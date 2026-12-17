import Foundation
import SQLite3

/// The extension's item database (plan 9.1): one SQLite file per domain in
/// the app group container, WAL mode, prepared statements with bound
/// parameters only. Identity is path-based: SFTP v3 has no inode, so a
/// local rename rewrites paths and a rename on the server appears as
/// delete plus create.
///
/// All methods are serialized by a lock; each mutation is one transaction.
public final class ItemDatabase: @unchecked Sendable {
    public static let rootID = "root"
    public static let changeLogLimit = 50_000
    static let schemaVersion: Int64 = 3

    public struct Row: Equatable, Sendable {
        public var id: String
        public var path: String
        public var parentID: String
        public var kind: RemoteEntry.Kind
        public var size: UInt64
        public var mtime: UInt64
        public var mode: UInt32
        public var linkTarget: String?
        public var listedAt: Int64?
        /// Folders: raised whenever anything below them changes, so a
        /// folder's version names the whole subtree the system was shown.
        public var tree: Int64 = 0
        /// Folders: like `tree`, but not raised by the system's own accepted
        /// deletes below them. This is what the folder's version carries:
        /// `rm -rf` deletes the children and then the folder with the
        /// version from before, while a new child from the server or a
        /// `touch` must still give a new version (D27, review of D27).
        public var seen: Int64 = 0
        /// Anchor of the last change logged for this item.
        public var changedAt: Int64 = 0

        public var name: String { path.isEmpty ? "" : (path as NSString).lastPathComponent }

        public var entry: RemoteEntry {
            RemoteEntry(name: name, kind: kind, size: size, mtime: mtime, mode: mode, linkTarget: linkTarget)
        }
    }

    public struct Changes: Sendable {
        public var updated: [Row]
        public var deleted: [String]
        public var anchor: Int64
        public var moreComing: Bool
    }

    public enum Failure: Error, Equatable {
        case sqlite(String)
        case anchorExpired
        /// The folder changed while its listing was on the way.
        case staleListing
    }

    private var db: OpaquePointer?
    private let lock = NSLock()
    public private(set) var generation = ""
    /// True when this open created the database (first use or a lost one).
    public private(set) var isNew = false

    public init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
        else { throw Failure.sqlite("open") }
        // Another instance of the extension may hold the write lock for a
        // moment; without this the open fails at once and the caller takes
        // the database for broken (audit C6).
        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA foreign_keys=OFF")
        try exec(
            """
            CREATE TABLE IF NOT EXISTS items(
              id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, parent_id TEXT NOT NULL,
              type INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL, mode INTEGER NOT NULL,
              link_target TEXT, listed_at INTEGER, tree INTEGER NOT NULL DEFAULT 0,
              changed_at INTEGER NOT NULL DEFAULT 0)
            """)
        try exec("CREATE INDEX IF NOT EXISTS items_parent ON items(parent_id)")
        try exec(
            """
            CREATE TABLE IF NOT EXISTS changes(
              anchor INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, parent_id TEXT NOT NULL, kind INTEGER NOT NULL)
            """)
        try exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        // Schema changes migrate in place: identifiers must survive, or the
        // system sees every item twice under the same name.
        // In one transaction: a second process opening the database at the
        // same time sees the migration whole or not at all, and a crash in
        // the middle leaves no `seen` at 0 (review of 1e53af8).
        try exec("BEGIN IMMEDIATE")
        do {
            let columns = try query("PRAGMA table_info(items)", [], { $0.text(1) ?? "" })
            if !columns.contains("tree") { try exec("ALTER TABLE items ADD COLUMN tree INTEGER NOT NULL DEFAULT 0") }
            if !columns.contains("seen") {
                // Starts equal to `tree`, so no version changes by the migration.
                try exec("ALTER TABLE items ADD COLUMN seen INTEGER NOT NULL DEFAULT 0")
                try exec("UPDATE items SET seen = tree")
            }
            if !columns.contains("changed_at") {
                try exec("ALTER TABLE items ADD COLUMN changed_at INTEGER NOT NULL DEFAULT 0")
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
        try exec("PRAGMA user_version = \(Self.schemaVersion)")
        if let g = try query("SELECT value FROM meta WHERE key = 'generation'", [], { $0.text(0) }).first {
            generation = g ?? ""
        }
        if generation.isEmpty {
            isNew = true
            generation = UUID().uuidString
            try run("INSERT OR REPLACE INTO meta(key, value) VALUES('generation', ?)", [.text(generation)])
        }
        if try row(id: Self.rootID) == nil {
            try run(
                "INSERT INTO items(id, path, parent_id, type, size, mtime, mode) VALUES(?, '', ?, 1, 0, 0, 493)",
                [.text(Self.rootID), .text(Self.rootID)])
        }
    }

    deinit { sqlite3_close_v2(db) }

    // MARK: Metadata

    public func meta(_ key: String) throws -> String? {
        try locked { try query("SELECT value FROM meta WHERE key = ?", [.text(key)], { $0.text(0) }).first ?? nil }
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try locked { try run("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)", [.text(key), .text(value)]) }
    }

    // MARK: Reading

    public func row(id: String) throws -> Row? {
        try locked { try query("SELECT \(Self.columns) FROM items WHERE id = ?", [.text(id)], Self.decodeRow).first }
    }

    public func row(path: String) throws -> Row? {
        try locked { try query("SELECT \(Self.columns) FROM items WHERE path = ?", [.text(path)], Self.decodeRow).first }
    }

    /// Children ordered by path, for paging: `after` is the last path of
    /// the previous page. A mark instead of an offset, so rows that a
    /// listing adds or removes meanwhile shift nothing (audit C9).
    public func children(of parentID: String, after: String? = nil, limit: Int = .max) throws -> [Row] {
        try locked {
            try query(
                "SELECT \(Self.columns) FROM items WHERE parent_id = ? AND id != ? AND path > ? ORDER BY path LIMIT ?",
                [.text(parentID), .text(Self.rootID), .text(after ?? ""), .int(Int64(min(limit, Int(Int64.max))))],
                Self.decodeRow)
        }
    }

    /// All descendants of a folder (paths below it).
    public func descendants(of row: Row) throws -> [Row] {
        try locked { try descendantsUnlocked(of: row) }
    }

    /// Folders that were listed at least once (manual refresh, plan 9.6).
    /// Every item but the root, ordered by path, for the working set; paged
    /// by the last path like `children`.
    public func all(after: String?, limit: Int) throws -> [Row] {
        try locked {
            try query(
                "SELECT \(Self.columns) FROM items WHERE id != ? AND path > ? ORDER BY path LIMIT ?",
                [.text(Self.rootID), .text(after ?? ""), .int(Int64(limit))], Self.decodeRow)
        }
    }

    /// Everything a deletion needs, read in one locked step so no listing
    /// can slip in between (independent review M3): the item as it is now
    /// (passed to `accept`, which compares the system's base version) and
    /// its descendants. Nil when `accept` refuses, or when the item or
    /// anything below it changed after `confirmed`, the last anchor the
    /// system has taken from the working set: the system may then show a
    /// folder version whose new children it has not received yet.
    public func deletionPlan(id: String, confirmed: Int64, accept: (Row) -> Bool) throws -> (Row, [Row])? {
        try locked {
            guard let r = try query("SELECT \(Self.columns) FROM items WHERE id = ?", [.text(id)], Self.decodeRow).first,
                accept(r)
            else { return nil }
            let below = try descendantsUnlocked(of: r)
            guard r.changedAt <= confirmed, below.allSatisfy({ $0.changedAt <= confirmed }) else { return nil }
            return (r, below)
        }
    }

    public func listedFolders() throws -> [Row] {
        try locked {
            try query("SELECT \(Self.columns) FROM items WHERE listed_at IS NOT NULL ORDER BY length(path)", [], Self.decodeRow)
        }
    }

    public func currentAnchor() throws -> Int64 {
        try locked { try query("SELECT IFNULL(MAX(anchor), 0) FROM changes", [], { $0.int(0) }).first ?? 0 }
    }

    /// Changes after `anchor`, optionally only those of one folder's
    /// children. An anchor older than the kept log is expired.
    public func changes(after anchor: Int64, parent: String? = nil, limit: Int = 2000) throws -> Changes {
        try locked {
            let oldest = try query("SELECT IFNULL(MIN(anchor), 0) FROM changes", [], { $0.int(0) }).first ?? 0
            if oldest > 0 && anchor < oldest - 1 { throw Failure.anchorExpired }
            var sql = "SELECT anchor, id, kind FROM changes WHERE anchor > ?"
            var params: [Value] = [.int(anchor)]
            if let parent {
                sql += " AND parent_id = ?"
                params.append(.text(parent))
            }
            sql += " ORDER BY anchor LIMIT ?"
            params.append(.int(Int64(limit + 1)))
            let rows = try query(sql, params) { ($0.int(0), $0.text(1) ?? "", $0.int(2)) }
            let page = rows.prefix(limit)
            var latest: [String: Int64] = [:]
            for (_, id, kind) in page { latest[id] = kind }
            var updated: [Row] = []
            var deleted: [String] = []
            // Decided by whether the row exists, not by the last kind: a move
            // logs a deletion for the old folder, and a page may end between
            // that and the update (audit C8). For one folder's changes, a row
            // that now lives elsewhere left it.
            for id in latest.keys {
                if let r = try query("SELECT \(Self.columns) FROM items WHERE id = ?", [.text(id)], Self.decodeRow).first,
                    parent == nil || r.parentID == parent
                {
                    updated.append(r)
                } else {
                    deleted.append(id)
                }
            }
            let maxAnchor = try query("SELECT IFNULL(MAX(anchor), 0) FROM changes", [], { $0.int(0) }).first ?? 0
            let end = page.last?.0 ?? max(anchor, maxAnchor)
            return Changes(
                updated: updated.sorted { $0.path < $1.path }, deleted: deleted.sorted(), anchor: end, moreComing: rows.count > limit)
        }
    }

    // MARK: Writing

    /// Applies a fresh listing of a folder: new names are inserted, gone
    /// names deleted with their descendants, changed items updated (a type
    /// change is delete plus insert). Returns whether anything changed.
    @discardableResult
    public func applyListing(folder: Row, entries: [RemoteEntry], now: Int64, expectedTree: Int64? = nil) throws -> Bool {
        try locked {
            try transaction {
                // A create, rename or listing below the folder since the
                // listing was requested: applying it would delete what was
                // just added (independent review M3).
                if let expectedTree {
                    let tree = try query("SELECT tree FROM items WHERE id = ?", [.text(folder.id)], { $0.int(0) }).first
                    guard tree == expectedTree else { throw Failure.staleListing }
                    // The folder or one above it renamed since: the listing
                    // is of the old path, and new entries would get paths
                    // below it (audit C3). A rename does not count in `tree`.
                    let path = try query("SELECT path FROM items WHERE id = ?", [.text(folder.id)], { $0.text(0) ?? "" }).first
                    guard let path, Array(path.utf8) == Array(folder.path.utf8) else { throw Failure.staleListing }
                }
                let current = try query(
                    "SELECT \(Self.columns) FROM items WHERE parent_id = ? AND id != ?", [.text(folder.id), .text(Self.rootID)],
                    Self.decodeRow)
                // Keys are the name's bytes: Swift's String equality is
                // canonical, so NFC and NFD forms would count as one name.
                var byName: [[UInt8]: Row] = [:]
                for r in current { byName[Array(r.name.utf8)] = r }
                var changed = false
                var seen: Set<[UInt8]> = []
                for e in entries {
                    seen.insert(Array(e.name.utf8))
                    let path = Self.join(folder.path, e.name)
                    if let old = byName[Array(e.name.utf8)] {
                        if old.kind != e.kind {
                            try deleteUnlocked(old)
                            try insertUnlocked(path: path, parentID: folder.id, entry: e)
                            changed = true
                        } else if old.entry != e {
                            try updateUnlocked(old, with: e)
                            changed = true
                        }
                    } else {
                        try insertUnlocked(path: path, parentID: folder.id, entry: e)
                        changed = true
                    }
                }
                for r in current where !seen.contains(Array(r.name.utf8)) {
                    try deleteUnlocked(r)
                    changed = true
                }
                if changed { try bumpUnlocked(folder.id) }
                try run("UPDATE items SET listed_at = ? WHERE id = ?", [.int(now), .text(folder.id)])
                try pruneUnlocked()
                return changed
            }
        }
    }

    /// Inserts or updates one item (after stat, create or modify).
    @discardableResult
    public func upsert(path: String, parentID: String, entry: RemoteEntry) throws -> Row {
        try locked {
            try transaction {
                if let old = try query("SELECT \(Self.columns) FROM items WHERE path = ?", [.text(path)], Self.decodeRow).first {
                    if old.kind != entry.kind {
                        try deleteUnlocked(old)
                        let r = try insertUnlocked(path: path, parentID: parentID, entry: entry)
                        try bumpUnlocked(parentID)
                        return r
                    }
                    if old.entry != entry {
                        try updateUnlocked(old, with: entry)
                        try bumpUnlocked(parentID)
                    }
                    var r = old
                    r.size = entry.size
                    r.mtime = entry.mtime
                    r.mode = entry.mode
                    r.linkTarget = entry.linkTarget
                    return r
                }
                let r = try insertUnlocked(path: path, parentID: parentID, entry: entry)
                try bumpUnlocked(parentID)
                return r
            }
        }
    }

    /// Removes an item and its descendants. `own`: the system's own delete,
    /// which it knows of, so the folders above keep their `seen`.
    public func remove(id: String, own: Bool = false) throws {
        try locked {
            try transaction {
                guard id != Self.rootID,
                    let r = try query("SELECT \(Self.columns) FROM items WHERE id = ?", [.text(id)], Self.decodeRow).first
                else { return }
                try deleteUnlocked(r)
                try bumpUnlocked(r.parentID, seen: !own)
            }
        }
    }

    /// Logs an update for an item and all its descendants without changing
    /// them: after a refused deletion the system must be told they exist.
    public func touch(id: String) throws {
        try locked {
            try transaction {
                guard let r = try query("SELECT \(Self.columns) FROM items WHERE id = ?", [.text(id)], Self.decodeRow).first
                else { return }
                for d in try descendantsUnlocked(of: r) { try logChange(id: d.id, parentID: d.parentID, kind: 1) }
                // A new version for the item itself, so a request the system
                // retries with the old base version is refused again.
                if r.kind == .directory { try bumpUnlocked(r.id) } else { try logChange(id: r.id, parentID: r.parentID, kind: 1) }
            }
        }
    }

    /// A local rename or move: the item keeps its identifier, its path and
    /// those of all descendants are rewritten in one transaction.
    @discardableResult
    public func move(id: String, toPath newPath: String, parentID: String, entry: RemoteEntry) throws -> Row {
        try locked {
            try transaction {
                guard let r = try query("SELECT \(Self.columns) FROM items WHERE id = ?", [.text(id)], Self.decodeRow).first else {
                    throw Failure.sqlite("no such item")
                }
                // Whatever the database still has at the target is gone on the server.
                if let other = try query("SELECT \(Self.columns) FROM items WHERE path = ?", [.text(newPath)], Self.decodeRow).first,
                    other.id != id
                {
                    try deleteUnlocked(other)
                }
                let descendants = try descendantsUnlocked(of: r)
                try run(
                    "UPDATE items SET path = ?, parent_id = ?, size = ?, mtime = ?, mode = ?, link_target = ? WHERE id = ?",
                    [
                        .text(newPath), .text(parentID), .int(Int64(entry.size)), .int(Int64(entry.mtime)), .int(Int64(entry.mode)),
                        entry.linkTarget.map(Value.text) ?? .null, .text(id),
                    ])
                // Old folder first: the latest change of an id wins per enumerator.
                if r.parentID != parentID { try logChange(id: id, parentID: r.parentID, kind: 2) }
                try logChange(id: id, parentID: parentID, kind: 1)
                for d in descendants {
                    // By scalars, not characters: a "/" after a prepend
                    // character (U+0600 and others) is no character of its
                    // own and would be dropped with the prefix (audit C2).
                    let suffix = String(String.UnicodeScalarView(d.path.unicodeScalars.dropFirst(r.path.unicodeScalars.count)))
                    try run("UPDATE items SET path = ? WHERE id = ?", [.text(newPath + suffix), .text(d.id)])
                    try logChange(id: d.id, parentID: d.parentID, kind: 1)
                }
                try bumpUnlocked(r.parentID)
                if r.parentID != parentID { try bumpUnlocked(parentID) }
                var moved = r
                moved.path = newPath
                moved.parentID = parentID
                moved.size = entry.size
                moved.mtime = entry.mtime
                moved.mode = entry.mode
                moved.linkTarget = entry.linkTarget
                return moved
            }
        }
    }

    // MARK: Internals (caller holds the lock)

    @discardableResult
    private func insertUnlocked(path: String, parentID: String, entry: RemoteEntry) throws -> Row {
        let id = UUID().uuidString
        try run(
            "INSERT INTO items(id, path, parent_id, type, size, mtime, mode, link_target) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            [
                .text(id), .text(path), .text(parentID), .int(Self.typeCode(entry.kind)), .int(Int64(entry.size)),
                .int(Int64(entry.mtime)), .int(Int64(entry.mode)), entry.linkTarget.map(Value.text) ?? .null,
            ])
        try logChange(id: id, parentID: parentID, kind: 1)
        return Row(
            id: id, path: path, parentID: parentID, kind: entry.kind, size: entry.size, mtime: entry.mtime, mode: entry.mode,
            linkTarget: entry.linkTarget, listedAt: nil)
    }

    private func updateUnlocked(_ old: Row, with e: RemoteEntry) throws {
        try run(
            "UPDATE items SET size = ?, mtime = ?, mode = ?, link_target = ? WHERE id = ?",
            [.int(Int64(e.size)), .int(Int64(e.mtime)), .int(Int64(e.mode)), e.linkTarget.map(Value.text) ?? .null, .text(old.id)])
        try logChange(id: old.id, parentID: old.parentID, kind: 1)
    }

    private func deleteUnlocked(_ r: Row) throws {
        for d in try descendantsUnlocked(of: r) {
            try run("DELETE FROM items WHERE id = ?", [.text(d.id)])
            try logChange(id: d.id, parentID: d.parentID, kind: 2)
        }
        try run("DELETE FROM items WHERE id = ?", [.text(r.id)])
        try logChange(id: r.id, parentID: r.parentID, kind: 2)
    }

    private func descendantsUnlocked(of r: Row) throws -> [Row] {
        guard r.kind == .directory else { return [] }
        // Prefix match without LIKE (no wildcard escaping): substr counts
        // code points, as unicodeScalars does.
        let prefix = r.path.isEmpty ? "" : r.path + "/"
        return try query(
            "SELECT \(Self.columns) FROM items WHERE id != ? AND substr(path, 1, ?) = ? AND path != ''",
            [.text(Self.rootID), .int(Int64(prefix.unicodeScalars.count)), .text(prefix)], Self.decodeRow)
    }

    /// Raises `tree` of a folder and all its ancestors and reports them as
    /// updated.
    private func bumpUnlocked(_ folderID: String, seen: Bool = true) throws {
        var id = folderID
        for _ in 0 ..< 4096 {
            try run(
                seen ? "UPDATE items SET tree = tree + 1, seen = seen + 1 WHERE id = ?" : "UPDATE items SET tree = tree + 1 WHERE id = ?",
                [.text(id)])
            guard let parent = try query("SELECT parent_id FROM items WHERE id = ?", [.text(id)], { $0.text(0) }).first ?? nil
            else { return }
            try logChange(id: id, parentID: parent, kind: 1)
            if id == Self.rootID { return }
            id = parent
        }
    }

    private func logChange(id: String, parentID: String, kind: Int64) throws {
        try run("INSERT INTO changes(id, parent_id, kind) VALUES(?, ?, ?)", [.text(id), .text(parentID), .int(kind)])
        if kind == 1 { try run("UPDATE items SET changed_at = last_insert_rowid() WHERE id = ?", [.text(id)]) }
    }

    private func pruneUnlocked() throws {
        try run(
            "DELETE FROM changes WHERE anchor <= (SELECT IFNULL(MAX(anchor), 0) FROM changes) - ?",
            [.int(Int64(Self.changeLogLimit))])
    }

    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    static func typeCode(_ k: RemoteEntry.Kind) -> Int64 {
        switch k {
        case .file: 0
        case .directory: 1
        case .symlink: 2
        }
    }

    static let columns = "id, path, parent_id, type, size, mtime, mode, link_target, listed_at, tree, changed_at, seen"

    static func decodeRow(_ s: Statement) -> Row {
        let kind: RemoteEntry.Kind =
            switch s.int(3) {
            case 1: .directory
            case 2: .symlink
            default: .file
            }
        return Row(
            id: s.text(0) ?? "", path: s.text(1) ?? "", parentID: s.text(2) ?? "", kind: kind, size: UInt64(max(0, s.int(4))),
            mtime: UInt64(max(0, s.int(5))), mode: UInt32(truncatingIfNeeded: s.int(6)), linkTarget: s.text(7),
            listedAt: s.isNull(8) ? nil : s.int(8), tree: s.int(9), seen: s.int(11), changedAt: s.int(10))
    }

    // MARK: SQLite

    enum Value {
        case int(Int64)
        case text(String)
        case null
    }

    struct Statement {
        let handle: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(handle, i) }
        func text(_ i: Int32) -> String? {
            guard let p = sqlite3_column_text(handle, i) else { return nil }
            return String(cString: p)
        }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(handle, i) == SQLITE_NULL }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let r = try body()
            try exec("COMMIT")
            return r
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.sqlite(String(cString: sqlite3_errmsg(db))) }
    }

    private func prepare(_ sql: String, _ params: [Value]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Failure.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, transient)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        return stmt
    }

    private func run(_ sql: String, _ params: [Value]) throws {
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.sqlite(String(cString: sqlite3_errmsg(db))) }
    }

    private func query<T>(_ sql: String, _ params: [Value], _ map: (Statement) throws -> T) throws -> [T] {
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw Failure.sqlite(String(cString: sqlite3_errmsg(db))) }
            out.append(try map(Statement(handle: stmt)))
        }
        return out
    }
}
