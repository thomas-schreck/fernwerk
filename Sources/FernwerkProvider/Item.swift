import FileProvider
import Foundation
import UniformTypeIdentifiers

/// One item as the system sees it (plan 9.2).
final class Item: NSObject, NSFileProviderItem {
    let row: ItemDatabase.Row
    let readOnly: Bool
    let rootName: String

    init(_ row: ItemDatabase.Row, readOnly: Bool, rootName: String) {
        self.row = row
        self.readOnly = readOnly
        self.rootName = rootName
    }

    static func identifier(_ id: String) -> NSFileProviderItemIdentifier {
        id == ItemDatabase.rootID ? .rootContainer : NSFileProviderItemIdentifier(id)
    }

    static func databaseID(_ identifier: NSFileProviderItemIdentifier) -> String {
        identifier == .rootContainer ? ItemDatabase.rootID : identifier.rawValue
    }

    var itemIdentifier: NSFileProviderItemIdentifier { Self.identifier(row.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { Self.identifier(row.parentID) }
    var filename: String { row.path.isEmpty ? rootName : row.name }

    var contentType: UTType {
        switch row.kind {
        case .directory: .folder
        case .symlink: .symbolicLink
        case .file: UTType(filenameExtension: (row.name as NSString).pathExtension) ?? .data
        }
    }

    var documentSize: NSNumber? { row.kind == .file ? NSNumber(value: row.size) : nil }
    var contentModificationDate: Date? { Date(timeIntervalSince1970: TimeInterval(row.mtime)) }
    var creationDate: Date? { contentModificationDate }

    var capabilities: NSFileProviderItemCapabilities {
        switch (row.kind, readOnly) {
        case (.directory, true): [.allowsReading, .allowsContentEnumerating]
        case (.directory, false):
            row.path.isEmpty
                ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems]
                : [
                    .allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsDeleting, .allowsRenaming,
                    .allowsReparenting,
                ]
        case (_, true): [.allowsReading]
        case (.file, false): [.allowsReading, .allowsWriting, .allowsDeleting, .allowsRenaming, .allowsReparenting]
        case (.symlink, false): [.allowsReading, .allowsDeleting, .allowsRenaming, .allowsReparenting]
        }
    }

    /// Content: mtime and size. Metadata adds mode, name and parent, and for
    /// a folder the subtree counter (deleteItem relies on it, plan 9.7).
    /// A folder's metadata version without its trailing `-t<tree>`. A file's
    /// ends in its parent's UUID, which has no `t`.
    static func withoutTree(_ metadata: Data) -> Data {
        let bytes = [UInt8](metadata)
        guard let dash = bytes.lastIndex(of: 0x2D), dash + 2 < bytes.count, bytes[dash + 1] == 0x74,
            bytes[(dash + 2)...].allSatisfy({ (0x30 ... 0x39).contains($0) })
        else { return metadata }
        return Data(bytes[..<dash])
    }

    var itemVersion: NSFileProviderItemVersion {
        let content = "\(row.mtime)-\(row.size)"
        var meta = "\(content)-\(row.mode)-\(row.name)-\(row.parentID)"
        if row.kind == .directory { meta += "-t\(row.tree)" }
        return NSFileProviderItemVersion(contentVersion: Data(content.utf8), metadataVersion: Data(meta.utf8))
    }

    /// Readable; folders traversable; files writable on a writable mount and
    /// never executable (F6, A6).
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        var f: NSFileProviderFileSystemFlags = [.userReadable]
        if row.kind == .directory { f.insert(.userExecutable) }
        if !readOnly { f.insert(.userWritable) }
        return f
    }

    var symlinkTargetPath: String? { row.kind == .symlink ? row.linkTarget : nil }
}
