import FernwerkCore
import Foundation
import Testing

@testable import FernwerkDaemon

/// Cancelling from the menu or the CLI names a transfer by its token.
@Suite struct TransferTableTests {
    func sleeper() -> Task<Void, Never> { Task { try? await Task.sleep(for: .seconds(60)) } }

    @Test func cancelsOnlyTheNamedTransfer() {
        let table = TransferTable()
        let owner = ObjectIdentifier(table)
        let a = sleeper(), b = sleeper()
        let status = TransferStatus(mount: "m", name: "f", upload: true, done: 0, total: 0)
        #expect(table.add(owner: owner, id: "1", task: a, status: status))
        #expect(table.add(owner: owner, id: "2", task: b, status: status))
        let tokens = table.all.map(\.token)
        #expect(Set(tokens).count == 2 && !tokens.contains(""))

        let first = table.all.first { $0.token == tokens[0] }!
        #expect(table.cancel(token: first.token) == 1)
        #expect(table.cancel(token: "no-such-token") == 0)
        #expect(a.isCancelled != b.isCancelled)
        #expect(table.cancel(token: nil) == 2)
        #expect(a.isCancelled && b.isCancelled)
    }
}

extension TransferTableTests {
    /// An upload that replaces a file is never cancelled from outside: the
    /// extension would answer excludedFromSync and the system would then
    /// delete the file on the server (D25).
    @Test func neverCancelsAReplacingUpload() {
        let table = TransferTable()
        let owner = ObjectIdentifier(table)
        let replacing = sleeper(), creating = sleeper()
        var status = TransferStatus(mount: "m", name: "f", upload: true, done: 0, total: 0)
        status.cancellable = false
        #expect(table.add(owner: owner, id: "r", task: replacing, status: status))
        status.cancellable = true
        #expect(table.add(owner: owner, id: "c", task: creating, status: status))
        let token = table.all.first { !$0.cancellable }!.token

        #expect(table.cancel(token: token) == 0)
        #expect(table.cancel(token: nil) == 1)
        #expect(!replacing.isCancelled && creating.isCancelled)
        #expect(table.isStopped(owner: owner, id: "c") && !table.isStopped(owner: owner, id: "r"))
        replacing.cancel()
    }

    /// Pausing a mount cancels its transfers as the system would: not
    /// stopped, so they are retried after resuming.
    @Test func pauseCancelsWithoutStopping() {
        let table = TransferTable()
        let owner = ObjectIdentifier(table)
        let a = sleeper(), b = sleeper()
        #expect(table.add(owner: owner, id: "a", task: a, status: TransferStatus(mount: "m", name: "f", upload: true, done: 0, total: 0)))
        #expect(table.add(owner: owner, id: "b", task: b, status: TransferStatus(mount: "n", name: "f", upload: true, done: 0, total: 0)))
        table.cancel(mount: "m")
        #expect(a.isCancelled && !b.isCancelled)
        #expect(!table.isStopped(owner: owner, id: "a"))
        b.cancel()
    }
}

extension TransferTableTests {
    /// A second request with an id in use never runs, and must not take the
    /// first one out of the table (audit B1).
    @Test func duplicateIDLeavesTheOriginal() {
        let table = TransferTable()
        let owner = ObjectIdentifier(table)
        let status = TransferStatus(mount: "m", name: "f", upload: true, done: 0, total: 0)
        #expect(table.reserve(owner: owner, id: "x", status: status))
        #expect(!table.reserve(owner: owner, id: "x", status: status))
        #expect(table.all.count == 1)
        let task = sleeper()
        table.start(owner: owner, id: "x", task: task)
        #expect(table.cancel(token: nil) == 1 && task.isCancelled)
    }

    /// Cancelled between `reserve` and `start`: the task is cancelled as it
    /// arrives.
    @Test func cancelBeforeStartIsKept() {
        let table = TransferTable()
        let owner = ObjectIdentifier(table)
        #expect(table.reserve(owner: owner, id: "x", status: TransferStatus(mount: "m", name: "f", upload: true, done: 0, total: 0)))
        table.cancel(mount: "m")
        let task = sleeper()
        table.start(owner: owner, id: "x", task: task)
        #expect(task.isCancelled)
    }
}
