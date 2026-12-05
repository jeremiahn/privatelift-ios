import Foundation

/// File-level safety net for the SwiftData store. Nothing here deletes user data:
/// a reset moves the live files aside, and daily snapshots are copied before SwiftData opens the store.
/// Foundation-only so `scripts/StoreFilesCheck` can exercise it with plain `swiftc`.
enum StoreFiles {
    static let storeName = "PrivateLift.store"
    /// SQLite keeps recent commits in -wal until a checkpoint, so the three files only make sense together.
    static let suffixes = ["", "-wal", "-shm"]
    static let backupsFolder = "Backups"
    static let dailyPrefix = "daily-"
    static let dailyKeep = 7

    static func storeURL(in dir: URL) -> URL { dir.appendingPathComponent(storeName) }

    static func backupsURL(in dir: URL) -> URL { dir.appendingPathComponent(backupsFolder, isDirectory: true) }

    /// True when the store exists but cannot be opened for reading: the device has not been
    /// unlocked since boot (data protection), so a load attempt now would fail and must be retried later.
    static func isStoreLocked(in dir: URL) -> Bool {
        let url = storeURL(in: dir)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return true }
        try? handle.close()
        return false
    }

    /// Copies the store trio to Backups/daily-<yyyy-MM-dd>/ once per day and keeps the newest `dailyKeep`.
    /// Call before SwiftData opens the store, so the files are not being written while copied.
    /// Returns the new snapshot folder, or nil when there is no store yet or today's snapshot exists.
    @discardableResult
    static func snapshotIfDue(in dir: URL, now: Date = Date()) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storeURL(in: dir).path) else { return nil }
        let dest = backupsURL(in: dir).appendingPathComponent(dailyPrefix + stamp(now, format: "yyyy-MM-dd"), isDirectory: true)
        guard !fm.fileExists(atPath: dest.path) else { return nil }
        // Copy into a temp folder and rename, so a half-written snapshot never looks complete.
        let partial = backupsURL(in: dir).appendingPathComponent(".partial-" + UUID().uuidString, isDirectory: true)
        try copyTrio(from: dir, to: partial)
        try fm.moveItem(at: partial, to: dest)
        // ponytail: retention counts days with a launch, not calendar days; 7 snapshots of a
        // fresh empty store can rotate out older good ones. Reset folders are never pruned.
        for old in dailySnapshots(in: dir).dropFirst(dailyKeep) {
            try? fm.removeItem(at: old)
        }
        return dest
    }

    /// Daily snapshot folders, newest first (ISO dates sort lexically).
    static func dailySnapshots(in dir: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupsURL(in: dir).path)) ?? []
        return names.filter { $0.hasPrefix(dailyPrefix) }
            .sorted(by: >)
            .map { backupsURL(in: dir).appendingPathComponent($0, isDirectory: true) }
    }

    /// "2026-12-05" from "daily-2026-12-05", for display.
    static func snapshotDay(_ snapshot: URL) -> String {
        String(snapshot.lastPathComponent.dropFirst(dailyPrefix.count))
    }

    /// Moves the live store trio into Backups/<label>-<timestamp>/ and returns that folder.
    /// Used instead of deleting, so "start fresh" can always be undone by hand.
    @discardableResult
    static func moveAside(in dir: URL, label: String, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let dest = backupsURL(in: dir).appendingPathComponent("\(label)-" + stamp(now, format: "yyyy-MM-dd'T'HHmmss"), isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for suffix in suffixes {
            let src = dir.appendingPathComponent(storeName + suffix)
            if fm.fileExists(atPath: src.path) {
                try fm.moveItem(at: src, to: dest.appendingPathComponent(storeName + suffix))
            }
        }
        return dest
    }

    /// Replaces the live store with a snapshot. The current files are moved aside first, never deleted.
    static func restore(snapshot: URL, in dir: URL, now: Date = Date()) throws {
        guard FileManager.default.fileExists(atPath: snapshot.appendingPathComponent(storeName).path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: snapshot.path])
        }
        try moveAside(in: dir, label: "before-restore", now: now)
        try copyTrio(from: snapshot, to: dir)
    }

    private static func copyTrio(from src: URL, to dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for suffix in suffixes {
            let file = src.appendingPathComponent(storeName + suffix)
            if fm.fileExists(atPath: file.path) {
                try fm.copyItem(at: file, to: dest.appendingPathComponent(storeName + suffix))
            }
        }
    }

    private static func stamp(_ date: Date, format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = format
        return f.string(from: date)
    }
}
