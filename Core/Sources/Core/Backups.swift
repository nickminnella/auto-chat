import Foundation

/// Keeps a secret the phone was handed out of its backups.
public enum Backups {
    /// Marks `folder` as left out of backups, then moves `name` into it from
    /// `inbox` if a new one is waiting there.
    public static func keepOut(_ name: String, from inbox: URL, in folder: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var marked = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try marked.setResourceValues(values)
        let incoming = inbox.appendingPathComponent(name), kept = folder.appendingPathComponent(name)
        guard files.fileExists(atPath: incoming.path) else { return }
        try? files.removeItem(at: kept)
        try files.moveItem(at: incoming, to: kept)
    }
}
