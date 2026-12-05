// Self-check for StoreFiles. Run:
// swiftc -o /tmp/sfc PrivateLift/PrivateLift/Services/StoreFiles.swift scripts/StoreFilesCheck/main.swift && /tmp/sfc
import Foundation

func check(_ cond: Bool, _ msg: String) {
    if !cond { print("FAIL: \(msg)"); exit(1) }
}

let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent("StoreFilesCheck-\(UUID().uuidString)")
try fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }

func write(_ name: String, _ text: String, in folder: URL = dir) {
    try! text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
}
func read(_ name: String, in folder: URL = dir) -> String? {
    try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
}
func day(_ d: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(d) * 86_400) }

// No store yet: nothing to snapshot, not locked.
check(try StoreFiles.snapshotIfDue(in: dir, now: day(0)) == nil, "snapshot with no store")
check(!StoreFiles.isStoreLocked(in: dir), "missing store reported locked")

write("PrivateLift.store", "db-v1")
write("PrivateLift.store-wal", "wal-v1")
check(!StoreFiles.isStoreLocked(in: dir), "readable store reported locked")

// First snapshot copies the trio; same day is a no-op.
let snap = try StoreFiles.snapshotIfDue(in: dir, now: day(0))
check(snap != nil, "first snapshot not taken")
check(read("PrivateLift.store", in: snap!) == "db-v1", "snapshot store content")
check(read("PrivateLift.store-wal", in: snap!) == "wal-v1", "snapshot wal content")
check(try StoreFiles.snapshotIfDue(in: dir, now: day(0)) == nil, "second snapshot same day")
check(read("PrivateLift.store") == "db-v1", "snapshot must copy, not move")

// Retention keeps the newest 7 daily snapshots.
for d in 1...9 { try StoreFiles.snapshotIfDue(in: dir, now: day(d)) }
let dailies = StoreFiles.dailySnapshots(in: dir)
check(dailies.count == StoreFiles.dailyKeep, "retention kept \(dailies.count)")
check(dailies.first!.lastPathComponent > dailies.last!.lastPathComponent, "newest first")
check(!fm.fileExists(atPath: snap!.path), "oldest snapshot pruned")

// Start fresh moves files aside, never deletes; reset folders survive pruning.
write("PrivateLift.store", "db-v2")
let aside = try StoreFiles.moveAside(in: dir, label: "reset", now: day(10))
check(!fm.fileExists(atPath: dir.appendingPathComponent("PrivateLift.store").path), "live store still present after move aside")
check(read("PrivateLift.store", in: aside) == "db-v2", "moved-aside content")
for d in 11...20 {
    write("PrivateLift.store", "fresh-\(d)")
    try StoreFiles.snapshotIfDue(in: dir, now: day(d))
}
check(fm.fileExists(atPath: aside.path), "reset folder pruned")

// Restore puts the snapshot back and moves the current files aside first.
write("PrivateLift.store", "db-current")
write("PrivateLift.store-wal", "wal-current")
// The newest snapshot (day 20) has no -wal: a stale live -wal must not survive the restore.
try StoreFiles.restore(snapshot: StoreFiles.dailySnapshots(in: dir).first!, in: dir, now: day(21))
check(read("PrivateLift.store") == "fresh-20", "restored store content")
check(read("PrivateLift.store-wal") == nil, "stale wal left after restore")
let before = try fm.contentsOfDirectory(atPath: StoreFiles.backupsURL(in: dir).path).filter { $0.hasPrefix("before-restore-") }
check(before.count == 1, "before-restore folder missing")
check(read("PrivateLift.store", in: StoreFiles.backupsURL(in: dir).appendingPathComponent(before[0])) == "db-current", "pre-restore files kept")

// Restoring from a folder with no store must fail without touching the live files.
let empty = StoreFiles.backupsURL(in: dir).appendingPathComponent("daily-empty")
try fm.createDirectory(at: empty, withIntermediateDirectories: true)
check((try? StoreFiles.restore(snapshot: empty, in: dir)) == nil, "restore from empty folder succeeded")
check(read("PrivateLift.store") == "fresh-20", "failed restore touched live store")

print("StoreFiles OK")
