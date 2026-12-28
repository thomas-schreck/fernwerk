import Foundation

extension SFTPClient {
    /// Recursive delete on the client (plan 7.7, 9.7). The server never
    /// recurses, so no symlink is ever followed into: symlinks and files are
    /// removed as entries, only real directories are descended into.
    ///
    /// Two phases: first the whole tree is listed and every entry must be
    /// approved by `approve` (the extension's known children with matching
    /// versions); only if all are approved is anything deleted. Before the
    /// entries of a directory are removed, the directory is checked again with
    /// LSTAT, which narrows (but cannot close, SFTP v3 has no `openat`) the
    /// window in which another user could swap it for a symlink.
    ///
    /// `progress` gets the number of steps done, at most once per
    /// `progressInterval`: a large tree takes minutes, and the caller must be
    /// able to tell that from a server that hangs. There are at most
    /// `removeTreeSteps(entries:)` steps.
    ///
    /// - Returns: the number of entries removed below `path`.
    public func removeTree(
        _ path: String, progressInterval: Duration = .seconds(1),
        approve: @Sendable (_ relative: String, _ attributes: Attributes) -> Bool,
        progress: @Sendable (_ steps: Int) -> Void = { _ in }
    ) async throws -> Int {
        var steps = 0
        var reported = ContinuousClock.now
        func step() {
            steps += 1
            let now = ContinuousClock.now
            guard now - reported >= progressInterval else { return }
            reported = now
            progress(steps)
        }
        guard try await lstat(path).type == .directory else { throw SFTPError.refused("not a directory") }

        struct Directory {
            let path: String
            let relative: String
            var leaves: [String] = []
        }
        var directories = [Directory(path: path, relative: "")]
        var count = 0
        var next = 0
        // Something below vanishing meanwhile is a change, not success: the
        // caller would take the folder as deleted while it is still there
        // (review of 1e53af8). Refused, so it is listed again and put back.
        do {
            while next < directories.count {
                let dir = directories[next]
                for entry in try await listDirectory(dir.path) {
                    // "/" stands for a name too long to keep (Operations): a
                    // refusal, so the folder is put back, like any other name it
                    // cannot delete safely.
                    if entry.name == [0x2F] { throw SFTPError.refused("name too long") }
                    guard let name = entry.nameString, Self.isPlainName(name) else {
                        throw SFTPError.protocolViolation("unsafe name in listing")
                    }
                    count += 1
                    guard count <= configuration.maxRecursiveDeleteEntries else {
                        throw SFTPError.refused("more than \(configuration.maxRecursiveDeleteEntries) entries")
                    }
                    let child = PathJoin.child(dir.path, name)
                    let relative = dir.relative.isEmpty ? name : dir.relative + "/" + name
                    var attributes = entry.attributes
                    if attributes.type == .unknown { attributes = try await lstat(child) }
                    guard approve(relative, attributes) else { throw SFTPError.refused("unknown or changed entry") }
                    if attributes.type == .directory {
                        directories.append(Directory(path: child, relative: relative))
                    } else {
                        directories[next].leaves.append(child)
                    }
                    step()
                }
                next += 1
                step()
            }
        } catch SFTPError.noSuchFile {
            throw SFTPError.refused("changed during delete")
        }

        for dir in directories {
            let type: FileType
            do { type = try await lstat(dir.path).type } catch SFTPError.noSuchFile {
                throw SFTPError.refused("changed during delete")
            }
            guard type == .directory else { throw SFTPError.refused("directory changed") }
            step()
            for leaf in dir.leaves {
                do { try await remove(leaf) } catch SFTPError.noSuchFile {}
                step()
            }
        }
        // Breadth-first order reversed: children before their parents.
        for dir in directories.reversed() {
            do { try await rmdir(dir.path) } catch SFTPError.noSuchFile {}
            step()
        }
        return count
    }

    /// The most steps `removeTree` takes for a tree of `entries` entries:
    /// every entry is seen once and a file removed once; every directory, with
    /// the top one, is listed, checked and removed.
    public static func removeTreeSteps(entries: Int) -> Int { 4 * (entries + 1) }

    /// The minimum a name must satisfy before SFTPKit builds a path from it.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2F) && !name.utf8.contains(0)
    }
}
