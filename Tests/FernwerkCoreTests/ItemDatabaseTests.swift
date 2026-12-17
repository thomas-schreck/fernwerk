import Foundation
import SQLite3
import Testing

@testable import FernwerkCore

@Suite struct ItemDatabaseTests {
    func database() throws -> (ItemDatabase, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-db-\(UUID().uuidString).sqlite")
        return (try ItemDatabase(url: url), url)
    }

    func file(_ name: String, size: UInt64 = 1, mtime: UInt64 = 1) -> RemoteEntry {
        RemoteEntry(name: name, kind: .file, size: size, mtime: mtime, mode: 0o644)
    }

    func dir(_ name: String) -> RemoteEntry { RemoteEntry(name: name, kind: .directory, size: 0, mtime: 0, mode: 0o755) }

    /// The extension keeps the last refresh generation here across restarts.
    @Test func metaSurvivesReopen() throws {
        let (db, url) = try database()
        #expect(try db.meta("refresh") == nil)
        try db.setMeta("refresh", "g1")
        let generation = db.generation
        let again = try ItemDatabase(url: url)
        #expect(try again.meta("refresh") == "g1")
        #expect(again.generation == generation)
    }

    /// A change anywhere below a folder changes its tree counter, so a
    /// deletion based on an older view of the subtree is recognised.
    @Test func treeCounterCoversSubtree() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("d"), file("other")], now: 1)
        var d = try #require(try db.row(path: "d"))
        try db.applyListing(folder: d, entries: [dir("e")], now: 2)
        let e = try #require(try db.row(path: "d/e"))
        d = try #require(try db.row(path: "d"))
        let before = (d.tree, try #require(try db.row(id: ItemDatabase.rootID)).tree)
        // Unchanged listing: no change.
        #expect(try !db.applyListing(folder: e, entries: [], now: 3))
        #expect(try db.row(path: "d")?.tree == before.0)
        // A new file two levels down raises d and root, and reports d.
        let a = try db.currentAnchor()
        try db.applyListing(folder: e, entries: [file("unknown")], now: 4)
        #expect(try db.row(path: "d")!.tree > before.0)
        #expect(try db.row(id: ItemDatabase.rootID)!.tree > before.1)
        #expect(try db.changes(after: a).updated.map(\.path).contains("d"))
        // So do upsert and remove.
        let t1 = try db.row(path: "d")!.tree
        try db.upsert(path: "d/new", parentID: d.id, entry: file("new"))
        let t2 = try db.row(path: "d")!.tree
        #expect(t2 > t1)
        try db.remove(id: try db.row(path: "d/new")!.id)
        #expect(try db.row(path: "d")!.tree > t2)
    }

    /// A database from before the tree counter keeps its identifiers.
    @Test func migratesWithoutLosingIdentifiers() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-db-\(UUID().uuidString).sqlite")
        var raw: OpaquePointer?
        #expect(sqlite3_open(url.path, &raw) == SQLITE_OK)
        let old = """
            CREATE TABLE items(id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, parent_id TEXT NOT NULL,
              type INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL, mode INTEGER NOT NULL,
              link_target TEXT, listed_at INTEGER);
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta VALUES('generation', 'g-old');
            INSERT INTO items VALUES('root', '', 'root', 1, 0, 0, 493, NULL, 1);
            INSERT INTO items VALUES('keep-me', 'a', 'root', 0, 1, 1, 420, NULL, NULL);
            """
        #expect(sqlite3_exec(raw, old, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(raw)
        let db = try ItemDatabase(url: url)
        #expect(db.generation == "g-old")
        #expect(try db.row(path: "a")?.id == "keep-me")
        #expect(try db.all(after: nil, limit: 10).map(\.id) == ["keep-me"])
    }

    @Test func touchReportsSubtree() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("d"), file("other")], now: 1)
        let d = try #require(try db.row(path: "d"))
        try db.applyListing(folder: d, entries: [file("x")], now: 2)
        let a = try db.currentAnchor()
        try db.touch(id: d.id)
        let c = try db.changes(after: a)
        #expect(Set(c.updated.map(\.path)) == ["", "d", "d/x"])
        #expect(c.deleted.isEmpty)
        #expect(try db.row(path: "d")!.tree > d.tree)  // a new version: old requests fail
    }

    /// Version check and descendants in one step; nothing newer than the
    /// anchor the system has confirmed.
    @Test func deletionPlanNeedsConfirmedState() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("d")], now: 1)
        let d = try #require(try db.row(path: "d"))
        try db.applyListing(folder: d, entries: [file("seen")], now: 2)
        let confirmed = try db.currentAnchor()
        let plan = try #require(try db.deletionPlan(id: d.id, confirmed: confirmed) { _ in true })
        #expect(plan.1.map(\.path) == ["d/seen"])
        #expect(try db.deletionPlan(id: d.id, confirmed: confirmed) { _ in false } == nil)
        // A child the system has not taken yet: refused, even if the
        // version check (here: always true) passes.
        try db.applyListing(folder: try #require(try db.row(path: "d")), entries: [file("seen"), file("unseen")], now: 3)
        #expect(try db.deletionPlan(id: d.id, confirmed: confirmed) { _ in true } == nil)
        #expect(try db.deletionPlan(id: d.id, confirmed: try db.currentAnchor()) { _ in true } != nil)
    }

    /// A listing requested before a create in the same folder must not
    /// delete the new item.
    @Test func staleListingIsRefused() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        let before = root.tree
        try db.upsert(path: "new", parentID: root.id, entry: file("new"))
        #expect(throws: ItemDatabase.Failure.staleListing) {
            try db.applyListing(folder: root, entries: [], now: 1, expectedTree: before)
        }
        #expect(try db.row(path: "new") != nil)
    }

    /// NFC and NFD forms are different names on the server.
    @Test func namesCompareByBytes() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [file("caf\u{e9}")], now: 1)
        try db.applyListing(folder: root, entries: [file("cafe\u{301}")], now: 2)
        let rows = try db.children(of: root.id)
        #expect(rows.count == 1)
        #expect(Array(rows[0].path.utf8) == Array("cafe\u{301}".utf8))
    }

    @Test func listingDiffAndAnchors() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        #expect(try db.applyListing(folder: root, entries: [file("a"), dir("d")], now: 1))
        let a0 = try db.currentAnchor()
        #expect(try !db.applyListing(folder: root, entries: [file("a"), dir("d")], now: 2))  // unchanged
        #expect(try db.currentAnchor() == a0)
        let d = try #require(try db.row(path: "d"))
        try db.applyListing(folder: d, entries: [file("x"), file("y")], now: 3)
        let aID = try #require(try db.row(path: "a")).id
        // a changed, d removed (with its children), b new.
        #expect(try db.applyListing(folder: root, entries: [file("a", size: 9), file("b")], now: 4))
        let c = try db.changes(after: a0)
        #expect(Set(c.updated.map(\.path)) == ["", "a", "b"])  // root: its tree counter changed
        #expect(c.deleted.count == 3)  // d, d/x, d/y
        #expect(try db.row(path: "a")?.id == aID)  // identity kept
        #expect(try db.row(path: "d/x") == nil)
        // Folder enumerator: only the root's children.
        let rootOnly = try db.changes(after: a0, parent: ItemDatabase.rootID)
        #expect(rootOnly.deleted.count == 1)
    }

    /// A move logs a deletion for the old folder and then an update; a page
    /// that ends between them must not report the item as deleted (C8).
    @Test func moveAtAPageBoundaryIsNotADeletion() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("a"), dir("b")], now: 1)
        let a = try #require(try db.row(path: "a"))
        let b = try #require(try db.row(path: "b"))
        try db.applyListing(folder: a, entries: [file("f")], now: 2)
        let f = try #require(try db.row(path: "a/f"))
        let start = try db.currentAnchor()
        try db.move(id: f.id, toPath: "b/f", parentID: b.id, entry: file("f"))
        var anchor = start
        var deleted: [String] = []
        var updated: [String] = []
        for _ in 0 ..< 20 {
            let page = try db.changes(after: anchor, limit: 1)
            deleted += page.deleted
            updated += page.updated.map(\.id)
            if !page.moreComing { break }
            anchor = page.anchor
        }
        #expect(!deleted.contains(f.id))
        #expect(updated.contains(f.id))
        // For the old folder alone, the item left it.
        #expect(try db.changes(after: start, parent: a.id).deleted == [f.id])
    }

    /// Pages are marked by the last path, so rows added meanwhile shift
    /// nothing (C9).
    @Test func pagingByPathSkipsNothing() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: ["b", "d", "f", "h"].map { file($0) }, now: 1)
        let first = try db.all(after: nil, limit: 2)
        #expect(first.map(\.path) == ["b", "d"])
        // Rows before the mark appear meanwhile; the next page is unaffected.
        try db.applyListing(folder: root, entries: ["a", "b", "c", "d", "f", "h"].map { file($0) }, now: 2)
        #expect(try db.all(after: first.last!.path, limit: 10).map(\.path) == ["f", "h"])
        #expect(try db.children(of: root.id, after: "c", limit: 2).map(\.path) == ["d", "f"])
    }

    /// The folder's version (`seen`) ignores only the system's own deletes:
    /// a new child from the server and a `touch` after a refusal still give
    /// a new version, so an old delete request is refused (review of D27).
    @Test func seenIgnoresOnlyOwnDeletes() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("f")], now: 1)
        var f = try #require(try db.row(path: "f"))
        try db.applyListing(folder: f, entries: [file("a"), file("b")], now: 2)
        f = try #require(try db.row(path: "f"))
        let a = try #require(try db.row(path: "f/a"))

        try db.remove(id: a.id, own: true)
        let afterOwn = try #require(try db.row(path: "f"))
        #expect(afterOwn.seen == f.seen)
        #expect(afterOwn.tree > f.tree)  // a listing in flight is still stale

        try db.applyListing(folder: afterOwn, entries: [file("b"), file("new")], now: 3)
        let afterServer = try #require(try db.row(path: "f"))
        #expect(afterServer.seen > afterOwn.seen)

        try db.touch(id: f.id)
        #expect(try #require(try db.row(path: "f")).seen > afterServer.seen)

        let b = try #require(try db.row(path: "f/b"))
        try db.remove(id: b.id)
        #expect(try #require(try db.row(path: "f")).seen > afterServer.seen + 1)
    }

    @Test func typeChangeIsDeletePlusInsert() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [file("n")], now: 1)
        let old = try #require(try db.row(path: "n")).id
        try db.applyListing(folder: root, entries: [dir("n")], now: 2)
        let new = try #require(try db.row(path: "n"))
        #expect(new.id != old)
        #expect(new.kind == .directory)
    }

    @Test func moveRewritesDescendants() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("d"), dir("e"), dir("d2")], now: 1)
        let d = try #require(try db.row(path: "d"))
        try db.applyListing(folder: d, entries: [file("x"), dir("s")], now: 1)
        let s = try #require(try db.row(path: "d/s"))
        try db.applyListing(folder: s, entries: [file("deep")], now: 1)
        let e = try #require(try db.row(path: "e"))
        let before = try db.currentAnchor()
        try db.move(id: d.id, toPath: "e/d", parentID: e.id, entry: dir("d"))
        #expect(try db.row(path: "e/d")?.id == d.id)
        #expect(try db.row(path: "e/d/s/deep") != nil)
        #expect(try db.row(path: "d/x") == nil)
        #expect(try db.row(path: "d2") != nil)  // a sibling with the same prefix is untouched
        let rootChanges = try db.changes(after: before, parent: ItemDatabase.rootID)
        #expect(rootChanges.deleted == [d.id])
        let all = try db.changes(after: before)
        #expect(all.updated.contains { $0.id == d.id && $0.path == "e/d" })
    }

    @Test func boundParametersOnly() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        let evil = "x'); DROP TABLE items; --"
        try db.applyListing(folder: root, entries: [file(evil), file("100%_a")], now: 1)
        #expect(try db.row(path: evil) != nil)
        #expect(try db.children(of: ItemDatabase.rootID).count == 2)
    }

    @Test func expiredAnchor() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [file("a")], now: 1)
        for i in 0 ..< (ItemDatabase.changeLogLimit / 2 + 10) {
            try db.applyListing(folder: root, entries: [file("a", size: UInt64(i + 2))], now: 1)
            try db.applyListing(folder: root, entries: [file("a", size: 1)], now: 1)
        }
        #expect(throws: ItemDatabase.Failure.anchorExpired) { try db.changes(after: 1) }
    }

    @Test func survivesReopen() throws {
        let (db, url) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [file("a")], now: 1)
        let g = db.generation
        let again = try ItemDatabase(url: url)
        #expect(again.generation == g)
        #expect(try again.row(path: "a") != nil)
    }
}

extension ItemDatabaseTests {
    /// "/" after a prepend character is part of that character: counted by
    /// characters, the descendants lost their slash (audit C2).
    @Test func moveKeepsTheSlashAfterAPrependCharacter() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        let name = "dir\u{0D4E}"
        try db.applyListing(folder: root, entries: [dir(name)], now: 1)
        let d = try #require(try db.row(path: name))
        try db.applyListing(folder: d, entries: [file("child.txt")], now: 1)
        try db.move(id: d.id, toPath: "renamed", parentID: root.id, entry: dir("renamed"))
        #expect(try db.row(path: "renamed/child.txt") != nil)
        #expect(try db.row(path: "renamedchild.txt") == nil)
    }

    /// A listing asked for under the old path of a folder that was renamed
    /// meanwhile is not applied (audit C3).
    @Test func listingOfARenamedFolderIsStale() throws {
        let (db, _) = try database()
        let root = try #require(try db.row(id: ItemDatabase.rootID))
        try db.applyListing(folder: root, entries: [dir("a")], now: 1)
        let asked = try #require(try db.row(path: "a"))
        try db.move(id: asked.id, toPath: "b", parentID: root.id, entry: dir("b"))
        #expect(throws: ItemDatabase.Failure.staleListing) {
            try db.applyListing(folder: asked, entries: [file("x")], now: 2, expectedTree: asked.tree)
        }
        #expect(try db.row(path: "a/x") == nil)
        let current = try #require(try db.row(id: asked.id))
        try db.applyListing(folder: current, entries: [file("x")], now: 2, expectedTree: current.tree)
        #expect(try db.row(path: "b/x") != nil)
    }
}
