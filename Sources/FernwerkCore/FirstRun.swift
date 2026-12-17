import Foundation

public enum FirstRun {
    public static let example = """
        {
          "mounts": [
          ]
        }

        """

    /// Creates `settings.json` with no mounts if none exists (plan 5). Never
    /// touches an existing file or any other file under the user's config
    /// folders.
    @discardableResult
    public static func createExampleConfig() -> Bool {
        let file = FernwerkPaths.settingsFile()
        guard !FileManager.default.fileExists(atPath: file.path) else { return false }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return FileManager.default.createFile(
            atPath: file.path, contents: Data(example.utf8), attributes: [.posixPermissions: 0o600])
    }
}
