import SwiftUI
import AppKit
import ImageIO
import CoreGraphics
import CoreImage
import UniformTypeIdentifiers
import AVFoundation
import CoreMedia
import CoreVideo
import AudioToolbox
import Darwin

// MARK: - Enums & Models

enum MediaKind: Sendable {
    case photo
    case video
    case livePhotoMotion
}

enum VideoEncodeMode: String, CaseIterable, Identifiable {
    case hardware = "Video: Hardware x265 (快・日常推薦)"
    case software = "Video: CPU x265 (慢・體積更小)"
    var id: String { rawValue }
}

enum PhotoOutputFormat: String, CaseIterable, Identifiable {
    case heic = "Photo: HEIC (Best)"
    case jpeg = "Photo: JPEG (Compact)"
    case heicToJpeg = "HEIC → JPG (Convert)"
    var id: String { rawValue }
    var fileExtension: String { self == .heic ? "heic" : "jpg" }
    var uti: CFString { (self == .heic ? "public.heic" : "public.jpeg") as CFString }
}

/// Global minimum shrink threshold: skip any file that cannot be reduced by at least 20%.
let kMinShrinkPercent: Double = 20.0

enum JobFilter: String, CaseIterable, Identifiable {
    case activeAndRecent = "Active & Recent"
    case shrunk = "Shrunk"
    case skipped = "Skipped"
    case errors = "Errors"
    var id: String { rawValue }
}

enum JobState: Sendable, Equatable {
    case queued
    case running
    case done
    case skipped
    case error
}

struct MediaJob: Identifiable, Sendable {
    let id: Int
    let inputURL: URL
    let rootFolderURL: URL? // Dropped root folder (nil if loose file)
    let kind: MediaKind
    let origBytes: Int64
    var outputURL: URL? = nil
    var movedToURL: URL? = nil
    var newBytes: Int64 = 0
    var detectedSummary: String = "Queued"
    var chosenPreset: String = ""
    var status: String = "Queued"
    var progress: Double = 0.0
    var state: JobState = .queued
    var isMovedToReviewed: Bool = false

    var isPhoto: Bool {
        if case .photo = kind { return true }
        return false
    }

    var isLivePhotoMotion: Bool {
        if case .livePhotoMotion = kind { return true }
        return false
    }

    var savedText: String {
        guard origBytes > 0 else { return "" }
        if state == .skipped && newBytes == 0 {
            return formatBytes(origBytes)
        }
        guard newBytes > 0 else { return "" }
        let diff = origBytes - newBytes
        let pct = Double(diff) / Double(origBytes) * 100.0
        if state == .skipped {
            return String(format: "%@ → %@ (kept original)", formatBytes(origBytes), formatBytes(newBytes))
        }
        if pct < 0 {
            return String(format: "%@ → %@ (+%.1f%% JPG)", formatBytes(origBytes), formatBytes(newBytes), -pct)
        }
        return String(format: "%@ → %@ (-%.1f%%)", formatBytes(origBytes), formatBytes(newBytes), pct)
    }
}

func formatBytes(_ bytes: Int64) -> String {
    let absB = abs(Double(bytes))
    let sign = bytes < 0 ? "-" : ""
    if absB >= 1_000_000_000 {
        return String(format: "%@%.2f GB", sign, absB / 1_000_000_000.0)
    }
    if absB >= 1_000_000 {
        return String(format: "%@%.1f MB", sign, absB / 1_000_000.0)
    }
    return String(format: "%@%.0f KB", sign, max(1, absB / 1_000.0))
}

func preserveFileTimestamps(from inputURL: URL, to outputURL: URL) {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: inputURL.path) else { return }
    var newAttrs: [FileAttributeKey: Any] = [:]
    if let cDate = attrs[.creationDate] { newAttrs[.creationDate] = cDate }
    if let mDate = attrs[.modificationDate] { newAttrs[.modificationDate] = mDate }
    try? FileManager.default.setAttributes(newAttrs, ofItemAtPath: outputURL.path)
}

// MARK: - Source Metadata xattr (Non-Fatal on ExFAT/FAT32/SMB) & Symlink Helpers

struct SourceInfoRecord: Codable, Sendable {
    let origBytes: Int64
    let origMtime: TimeInterval
}

enum SourceInfoXattr {
    static let name = "com.smartshrink.sourceinfo"

    /// Writes source file size and mtime into an extended attribute on the new output.
    /// Failures on ExFAT, FAT32, SMB, or read-only metadata filesystems are strictly non-fatal.
    @discardableResult
    static func write(origURL: URL, origBytes: Int64, to outputURL: URL) -> Bool {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: origURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let rec = SourceInfoRecord(origBytes: origBytes, origMtime: mtime)
        guard let data = try? JSONEncoder().encode(rec) else { return false }
        let res = data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return Int32(-1) }
            return setxattr(outputURL.path, name, ptr, data.count, 0, 0)
        }
        return res == 0
    }

    static func read(from outputURL: URL) -> SourceInfoRecord? {
        let size = getxattr(outputURL.path, name, nil, 0, 0, 0)
        guard size > 0 && size < 4096 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        let got = getxattr(outputURL.path, name, &buf, size, 0, 0)
        guard got == size else { return nil }
        return try? JSONDecoder().decode(SourceInfoRecord.self, from: Data(buf))
    }

    /// Determines whether an existing `_shrunk` output is still up-to-date for `sourceURL`.
    /// Uses recorded xattr (origBytes + origMtime) when present; otherwise falls back to
    /// `out.mtime >= orig.mtime - 2.0` (never `>`, since SmartShrink copies mtime to outputs).
    static func isOutputFresh(outputURL: URL, forSource sourceURL: URL, origBytes: Int64) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: outputURL.path),
              let srcAttrs = try? fm.attributesOfItem(atPath: sourceURL.path),
              let srcMtime = (srcAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 else {
            return false
        }
        if let rec = read(from: outputURL) {
            return rec.origBytes == origBytes && abs(rec.origMtime - srcMtime) <= 2.0
        }
        guard let outAttrs = try? fm.attributesOfItem(atPath: outputURL.path),
              let outMtime = (outAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 else {
            return false
        }
        return outMtime >= (srcMtime - 2.0)
    }
}

/// Checks via `lstat()` whether `url` itself or any path component BELOW `root` is a symlink.
/// Never compares `resolvingSymlinksInPath()` paths, so `/tmp` -> `/private/tmp` and `/var` -> `/private/var`
/// are never falsely flagged as symlinks.
func isSymlinkOrUnderSymlink(_ url: URL, root: URL?) -> Bool {
    func isPathSymlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    if isPathSymlink(url.path) { return true }
    guard let root else { return false }

    let rootStd = root.standardizedFileURL.path
    let fileStd = url.standardizedFileURL.path
    let prefix = rootStd.hasSuffix("/") ? rootStd : rootStd + "/"
    guard fileStd.hasPrefix(prefix) else { return false }

    let rel = String(fileStd.dropFirst(prefix.count))
    let comps = rel.split(separator: "/").map(String.init)
    var current = rootStd
    for comp in comps {
        current = (current as NSString).appendingPathComponent(comp)
        if isPathSymlink(current) {
            return true
        }
    }
    return false
}

/// Computes a stable deduplication key using resolved real path + file resource identifier when available.
func mediaDedupKey(for url: URL) -> String {
    let resolved = url.resolvingSymlinksInPath().standardizedFileURL
    if let resID = try? resolved.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? Data {
        return "rid:" + resID.map { String(format: "%02x", $0) }.joined()
    }
    return "path:" + resolved.path.lowercased()
}

// MARK: - Thread-Safe Helpers for 10,000+ Scale

/// Raises macOS per-process open-file descriptor limit so 10,000+ batch jobs never hit EMFILE.
func raiseFileDescriptorLimit() {
    var lim = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &lim) == 0 else { return }
    let target: rlim_t = 10240
    if lim.rlim_cur < target {
        lim.rlim_cur = min(lim.rlim_max, target)
        _ = setrlimit(RLIMIT_NOFILE, &lim)
    }
}

/// O(1) thread-safe unique output path allocator — avoids O(N^2) scans across 10,000+ jobs.
final class OutputPathAllocator: @unchecked Sendable {
    private let lock = NSLock()
    private var reservedLowerPaths = Set<String>()

    func reset() {
        lock.lock()
        reservedLowerPaths.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func reserve(for inputURL: URL, customOutputDir: URL?, outExt: String) -> URL {
        let fm = FileManager.default
        let outDir = (customOutputDir ?? inputURL.deletingLastPathComponent()).standardizedFileURL
        let baseName = inputURL.deletingPathExtension().lastPathComponent
        let srcExt = inputURL.pathExtension.lowercased()

        lock.lock()
        defer { lock.unlock() }

        func tryCandidate(_ url: URL) -> Bool {
            let key = url.standardizedFileURL.path.lowercased()
            if reservedLowerPaths.contains(key) { return false }
            if fm.fileExists(atPath: url.path) { return false }
            reservedLowerPaths.insert(key)
            return true
        }

        let firstSuffix = outExt == "converted_jpg" ? ".jpg" : "_shrunk.\(outExt)"
        let cleanExt = outExt == "converted_jpg" ? "jpg" : outExt
        let first = outDir.appendingPathComponent("\(baseName)\(firstSuffix)")
        if tryCandidate(first) { return first }

        if !srcExt.isEmpty && srcExt != cleanExt.lowercased() && outExt != "converted_jpg" {
            let withExt = outDir.appendingPathComponent("\(baseName)_\(srcExt)_shrunk.\(cleanExt)")
            if tryCandidate(withExt) { return withExt }
        }

        var counter = 2
        while true {
            let mid = outExt == "converted_jpg" ? "_\(counter)" : "_shrunk_\(counter)"
            let cand = outDir.appendingPathComponent("\(baseName)\(mid).\(cleanExt)")
            if tryCandidate(cand) { return cand }
            counter += 1
        }
    }

    func release(_ url: URL) {
        let key = url.standardizedFileURL.path.lowercased()
        lock.lock()
        reservedLowerPaths.remove(key)
        lock.unlock()
    }
}

struct MoveRecord: Sendable {
    let batchID: Int
    let origURL: URL
    let destURL: URL
    let bucket: String
    let timestamp: Date
}

struct MoveBatch: Sendable {
    let batchID: Int
    var records: [MoveRecord]
    var isUndone: Bool = false
}

/// Thread-safe move history supporting "復原上次搬移" (non-overwriting, single-use per batch).
final class MoveHistoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [MoveBatch] = []

    func record(batchID: Int, origURL: URL, destURL: URL, bucket: String) {
        let rec = MoveRecord(batchID: batchID, origURL: origURL, destURL: destURL, bucket: bucket, timestamp: Date())
        lock.lock()
        if let idx = batches.firstIndex(where: { $0.batchID == batchID && !$0.isUndone }) {
            batches[idx].records.append(rec)
        } else {
            batches.append(MoveBatch(batchID: batchID, records: [rec], isUndone: false))
        }
        lock.unlock()
    }

    var hasUndoableBatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return batches.contains { !$0.isUndone && !$0.records.isEmpty }
    }

    func undoLatestBatch() -> (restoredOrigURLs: [URL], restoredCount: Int, skippedConflicts: Int, failedCount: Int)? {
        lock.lock()
        guard let idx = batches.lastIndex(where: { !$0.isUndone && !$0.records.isEmpty }) else {
            lock.unlock()
            return nil
        }
        let records = batches[idx].records
        batches[idx].isUndone = true
        lock.unlock()

        let fm = FileManager.default
        var restoredURLs: [URL] = []
        var restored = 0
        var conflicts = 0
        var failed = 0

        for rec in records.reversed() {
            guard fm.fileExists(atPath: rec.destURL.path) else {
                failed += 1
                continue
            }
            if fm.fileExists(atPath: rec.origURL.path) {
                conflicts += 1
                continue
            }
            do {
                try fm.createDirectory(at: rec.origURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: rec.destURL, to: rec.origURL)
                restoredURLs.append(rec.origURL)
                restored += 1
            } catch {
                failed += 1
            }
        }
        return (restoredURLs, restored, conflicts, failed)
    }

    func reset() {
        lock.lock()
        batches.removeAll()
        lock.unlock()
    }
}

/// Moves skipped, errored, reviewed, or Live Photo originals into `<base>/<bucket>/<relative-subdir>/<filename>`
/// using lock-protected atomic destination reservation so concurrent workers never collide or overwrite.
enum FolderRouter {
    private static let reserveLock = NSLock()
    private static var reservedDestLowerPaths = Set<String>()

    static func relativeSubdir(for fileURL: URL, under rootFolderURL: URL?) -> String {
        guard let root = rootFolderURL?.standardizedFileURL else { return "" }
        let fileParent = fileURL.standardizedFileURL.deletingLastPathComponent().path
        let rootPath = root.path
        if fileParent == rootPath {
            return ""
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if fileParent.hasPrefix(prefix) {
            return String(fileParent.dropFirst(prefix.count))
        }
        // Fallback: keep immediate parent folder name
        return fileURL.deletingLastPathComponent().lastPathComponent
    }

    static func moveIntoBucket(
        fileURL: URL,
        bucket: String, // "untouched", "error", "livephoto", or "REVIEWED"
        rootFolderURL: URL?,
        customOutputDir: URL?,
        referenceURL: URL? = nil
    ) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return nil }

        let baseDir: URL = (customOutputDir ?? rootFolderURL ?? (referenceURL ?? fileURL).deletingLastPathComponent()).standardizedFileURL
        let relSubdir = relativeSubdir(for: referenceURL ?? fileURL, under: rootFolderURL)
        var targetDir = baseDir.appendingPathComponent(bucket, isDirectory: true)
        if !relSubdir.isEmpty {
            targetDir = targetDir.appendingPathComponent(relSubdir, isDirectory: true)
        }

        // Prevent moving a file that's already inside the target bucket
        if fileURL.standardizedFileURL.deletingLastPathComponent().path == targetDir.standardizedFileURL.path {
            return fileURL
        }

        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let ext = fileURL.pathExtension
        let stem = fileURL.deletingPathExtension().lastPathComponent

        reserveLock.lock()
        var dest = targetDir.appendingPathComponent(fileURL.lastPathComponent)
        var counter = 2
        while fm.fileExists(atPath: dest.path) || reservedDestLowerPaths.contains(dest.standardizedFileURL.path.lowercased()) {
            let newName = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            dest = targetDir.appendingPathComponent(newName)
            counter += 1
        }
        let reservedKey = dest.standardizedFileURL.path.lowercased()
        reservedDestLowerPaths.insert(reservedKey)
        reserveLock.unlock()

        defer {
            reserveLock.lock()
            reservedDestLowerPaths.remove(reservedKey)
            reserveLock.unlock()
        }

        do {
            try fm.moveItem(at: fileURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }
}

/// Atomic index cursor for bounded photo worker pool (4 workers, 0 task-explosion).
final class IndexCursor: @unchecked Sendable {
    private let lock = NSLock()
    private let indices: [Int]
    private var pos: Int = 0

    init(indices: [Int]) {
        self.indices = indices
    }

    func next() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard pos < indices.count else { return nil }
        let val = indices[pos]
        pos += 1
        return val
    }
}

/// OS-level single-instance lock using `flock()` (kernel automatically releases on crash/SIGKILL).
/// Acquired ONLY in AppDelegate.applicationDidFinishLaunching — never in ShrinkViewModel.init() —
/// so local unit tests never collide with a running SmartShrink.app.
@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

final class SingleInstanceGuard {
    static let shared = SingleInstanceGuard()
    private var lockFD: Int32 = -1

    private static var lockURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SmartShrink/instance.lock")
    }

    func acquireLock() -> Bool {
        if lockFD >= 0 { return true }
        let fm = FileManager.default
        let dir = Self.lockURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = Darwin.open(Self.lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return false }
        if posixFlock(fd, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    func activateExistingInstance() {
        guard let bid = Bundle.main.bundleIdentifier else { return }
        let myPID = ProcessInfo.processInfo.processIdentifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) where app.processIdentifier != myPID {
            app.activate(options: [.activateAllWindows])
            break
        }
    }

    func release() {
        if lockFD >= 0 {
            _ = posixFlock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
            lockFD = -1
        }
    }
}

/// Tracks active HandBrakeCLI subprocess + per-worker exact temp-file slot files
/// so aborted, closed, crashed, or rebooted runs clean ONLY explicitly registered temp files.
final class ActiveProcessTracker: @unchecked Sendable {
    static let shared = ActiveProcessTracker()
    private let lock = NSLock()
    private var currentProcess: Process?
    private var activeTempFiles = Set<URL>()
    private var ownedMountPoints = Set<URL>()
    private var ownedTempDMGs = Set<URL>()
    private var cancelled = false

    static let knownSlots = ["worker_0", "worker_1", "worker_2", "worker_3", "video"]

    private static let supportDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SmartShrink", isDirectory: true)
    }()

    private static var slotsDir: URL {
        supportDir.appendingPathComponent("slots", isDirectory: true)
    }

    private func slotURL(for slot: String) -> URL {
        Self.slotsDir.appendingPathComponent("\(slot).slot")
    }

    private func writeSlot(_ slot: String, path: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.slotsDir, withIntermediateDirectories: true)
        let url = slotURL(for: slot)
        try? Data(path.utf8).write(to: url, options: [])
    }

    private func clearSlot(_ slot: String) {
        try? FileManager.default.removeItem(at: slotURL(for: slot))
    }

    func registerOwnedMount(mountPoint: URL, dmgURL: URL) {
        lock.lock()
        ownedMountPoints.insert(mountPoint)
        ownedTempDMGs.insert(dmgURL)
        lock.unlock()
    }

    func unregisterOwnedMount(mountPoint: URL, dmgURL: URL) {
        lock.lock()
        ownedMountPoints.remove(mountPoint)
        ownedTempDMGs.remove(dmgURL)
        lock.unlock()
    }

    /// Sweeps ONLY exact temp file paths recorded in this app's fixed worker slots
    /// and ONLY DMG/mount points explicitly created by THIS instance.
    /// Never deletes arbitrary `.shrunk_tmp_` files or foreign `hb_mount_*` directories.
    func cleanupLeftoversAndRubbish() {
        let fm = FileManager.default
        // 1. Delete exact temp files recorded in prior crashed session's worker slot files
        for slot in Self.knownSlots {
            let sURL = slotURL(for: slot)
            if let data = try? Data(contentsOf: sURL),
               let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                try? fm.removeItem(atPath: path)
            }
            try? fm.removeItem(at: sURL)
        }
        // Clean legacy active_temps.json file if present without scanning directories
        let legacyJournal = Self.supportDir.appendingPathComponent("active_temps.json")
        if let data = try? Data(contentsOf: legacyJournal),
           let paths = try? JSONDecoder().decode([String].self, from: data) {
            for p in paths {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue {
                    try? fm.removeItem(atPath: p)
                }
            }
            try? fm.removeItem(at: legacyJournal)
        }
        // Remove empty slots dir if clean
        if let contents = try? fm.contentsOfDirectory(atPath: Self.slotsDir.path), contents.isEmpty {
            try? fm.removeItem(at: Self.slotsDir)
        }

        // 2. Clean ONLY mounts and DMGs owned by THIS instance
        lock.lock()
        let mounts = Array(ownedMountPoints)
        let dmgs = Array(ownedTempDMGs)
        ownedMountPoints.removeAll()
        ownedTempDMGs.removeAll()
        lock.unlock()

        for mp in mounts {
            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detach.arguments = ["detach", mp.path, "-quiet", "-force"]
            try? detach.run()
            detach.waitUntilExit()
            try? fm.removeItem(at: mp)
        }
        for dmg in dmgs {
            try? fm.removeItem(at: dmg)
        }
    }

    func resetCancel() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    func registerTempFile(_ url: URL, slot: String) {
        lock.lock()
        activeTempFiles.insert(url)
        lock.unlock()
        writeSlot(slot, path: url.path)
    }

    func unregisterTempFile(_ url: URL, slot: String) {
        clearSlot(slot)
        lock.lock()
        activeTempFiles.remove(url)
        lock.unlock()
    }

    func registerVideoProcess(_ process: Process, tempFile: URL) {
        lock.lock()
        currentProcess = process
        activeTempFiles.insert(tempFile)
        lock.unlock()
        writeSlot("video", path: tempFile.path)
    }

    func clearVideoProcess() {
        lock.lock()
        currentProcess = nil
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Signals pause immediately without blocking the main thread or deleting temp files while workers may still write.
    /// Terminates active HandBrakeCLI on a background queue with SIGTERM -> timeout -> SIGKILL.
    /// Each active worker cleans its own temp file and slot once it exits its write phase.
    func stopForPause() {
        lock.lock()
        cancelled = true
        let proc = currentProcess
        currentProcess = nil
        lock.unlock()

        if let proc {
            DispatchQueue.global(qos: .userInitiated).async {
                guard proc.isRunning else { return }
                proc.terminate()
                let deadline = Date().addingTimeInterval(3.0)
                while proc.isRunning && Date() < deadline {
                    usleep(50_000) // 50ms poll on background queue only
                }
                if proc.isRunning {
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
    }

    func cancelAll(waitForBackground: Bool = false) {
        lock.lock()
        cancelled = true
        let proc = currentProcess
        let temps = Array(activeTempFiles)
        currentProcess = nil
        lock.unlock()

        let stopProc = {
            if let proc, proc.isRunning {
                proc.terminate()
                let deadline = Date().addingTimeInterval(3.0)
                while proc.isRunning && Date() < deadline {
                    usleep(50_000)
                }
                if proc.isRunning {
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
        }

        if waitForBackground {
            stopProc()
            for tmp in temps {
                try? FileManager.default.removeItem(at: tmp)
            }
            cleanupLeftoversAndRubbish()
        } else {
            DispatchQueue.global(qos: .userInitiated).async {
                stopProc()
            }
        }
    }
}

enum LowSpaceRemovalResult: Sendable {
    case trashed
    case failedToTrash
}

/// Safely moves a verified shrunk file's original to macOS Trash in Low Space mode.
/// Never permanently deletes files, and never accesses or empties Trash.
func removeOriginalForLowSpace(_ origURL: URL) -> LowSpaceRemovalResult {
    let fm = FileManager.default
    guard fm.fileExists(atPath: origURL.path) else { return .failedToTrash }
    do {
        try fm.trashItem(at: origURL, resultingItemURL: nil)
        return .trashed
    } catch {
        return .failedToTrash
    }
}

// MARK: - Crash-Proof Synchronous Photo Processor (Strict autoreleasepool)

struct PhotoProcessConfig: Sendable {
    let format: PhotoOutputFormat
}

struct PhotoProcessOutcome: Sendable {
    let state: JobState
    let status: String
    let detectedSummary: String
    let chosenPreset: String
    let outputURL: URL?
    let newBytes: Int64
    let shouldMoveToErrorBucket: Bool

    init(
        state: JobState,
        status: String,
        detectedSummary: String,
        chosenPreset: String,
        outputURL: URL?,
        newBytes: Int64,
        shouldMoveToErrorBucket: Bool = true
    ) {
        self.state = state
        self.status = status
        self.detectedSummary = detectedSummary
        self.chosenPreset = chosenPreset
        self.outputURL = outputURL
        self.newBytes = newBytes
        self.shouldMoveToErrorBucket = shouldMoveToErrorBucket
    }
}

enum PhotoEngine {
    // Shared non-caching CoreImage context for 10-bit HEIC rendering (prevents GPU/RAM bloat over 10k images)
    static let sharedCIContext: CIContext = CIContext(options: [
        .cacheIntermediates: false,
        .name: "SmartShrinkPhotoEngine"
    ])
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func process(
        inputURL: URL,
        origBytes: Int64,
        config: PhotoProcessConfig,
        allocator: OutputPathAllocator,
        customOutputDir: URL?,
        slot: String = "worker_0"
    ) -> PhotoProcessOutcome {
        // Every single CoreFoundation / CGImage / CIImage allocation happens inside this autoreleasepool
        // and is deterministically freed to 0 bytes before returning.
        return autoreleasepool {
            if ActiveProcessTracker.shared.isCancelled {
                return PhotoProcessOutcome(state: .skipped, status: "Cancelled", detectedSummary: "Cancelled", chosenPreset: "", outputURL: nil, newBytes: 0)
            }

            let ext = inputURL.pathExtension.lowercased()
            let isConvertHEICMode = (config.format == .heicToJpeg)

            if isConvertHEICMode {
                guard ext == "heic" || ext == "heif" else {
                    return PhotoProcessOutcome(state: .skipped, status: "Skipped (not HEIC)", detectedSummary: "\(ext.uppercased()) • Not HEIC", chosenPreset: "", outputURL: nil, newBytes: 0)
                }
            } else {
                // 1. Fast pre-decode skips for shrinking modes
                if origBytes < 120_000 {
                    return PhotoProcessOutcome(state: .skipped, status: "Skipped (<120 KB)", detectedSummary: "Tiny image", chosenPreset: "", outputURL: nil, newBytes: 0)
                }
                // Existing iPhone/Android HEIC under 5 MB is already hardware-HEVC compressed (and may hold HDR Gain Map)
                if (ext == "heic" || ext == "heif") && origBytes < 5_000_000 {
                    return PhotoProcessOutcome(state: .skipped, status: "Skipped (already HEIC)", detectedSummary: "HEIC • Already efficient", chosenPreset: "", outputURL: nil, newBytes: 0)
                }
            }

            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithURL(inputURL as CFURL, srcOpts as CFDictionary) else {
                return PhotoProcessOutcome(state: .error, status: "Unreadable image", detectedSummary: "Corrupt or unsupported", chosenPreset: "", outputURL: nil, newBytes: 0)
            }

            let imgCount = CGImageSourceGetCount(src)
            guard imgCount > 0 else {
                return PhotoProcessOutcome(state: .error, status: "Empty image", detectedSummary: "0 frames", chosenPreset: "", outputURL: nil, newBytes: 0)
            }

            let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, srcOpts as CFDictionary) as? [CFString: Any]) ?? [:]
            let inW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            let inH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
            guard inW > 0 && inH > 0 else {
                return PhotoProcessOutcome(state: .error, status: "Invalid dimensions", detectedSummary: "0×0", chosenPreset: "", outputURL: nil, newBytes: 0)
            }

            // 2. In shrink mode, skip ANY multi-frame image (TIFF, HEIF burst, GIF, APNG, WebP, HEICS)
            //    so extra frames are never silently dropped.
            if !isConvertHEICMode && imgCount > 1 {
                return PhotoProcessOutcome(state: .skipped, status: "Skipped (multi-frame / burst)", detectedSummary: "\(inW)×\(inH) • \(imgCount) frames", chosenPreset: "", outputURL: nil, newBytes: 0)
            }

            // 3. In shrink mode, skip images carrying auxiliary data (HDR Gain Map, Depth/Disparity, Portrait Mattes)
            if !isConvertHEICMode {
                let auxTypes: [CFString] = [
                    kCGImageAuxiliaryDataTypeHDRGainMap,
                    kCGImageAuxiliaryDataTypeDepth,
                    kCGImageAuxiliaryDataTypeDisparity,
                    kCGImageAuxiliaryDataTypePortraitEffectsMatte,
                    kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
                    kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
                    kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte,
                    kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
                    kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte
                ]
                for aux in auxTypes {
                    if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, aux) != nil {
                        let label = (aux == kCGImageAuxiliaryDataTypeHDRGainMap) ? "HDR Gain Map" : "Depth/Auxiliary data"
                        return PhotoProcessOutcome(state: .skipped, status: "Skipped (\(label))", detectedSummary: "\(inW)×\(inH) • \(label)", chosenPreset: "", outputURL: nil, newBytes: 0)
                    }
                }
            }

            let depth = (props[kCGImagePropertyDepth] as? Int) ?? 8
            let hasAlphaProp = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false
            let tiffDict = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exifDict = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let cameraModel = (tiffDict?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let userComment = (exifDict?[kCGImagePropertyExifUserComment] as? String) ?? ""
            // Only treat as screenshot when EXIF UserComment explicitly says "Screenshot"
            // (never downgrade normal PNGs just because they lack camera model/date).
            let isScreenshot = userComment.localizedCaseInsensitiveContains("Screenshot")

            // Determine effective output format (protect real alpha transparency if user picked JPEG shrink)
            var targetFormat = config.format
            if targetFormat == .jpeg && hasAlphaProp && (ext == "png" || ext == "webp" || ext == "tiff" || ext == "tif") {
                targetFormat = .heic // HEIC preserves alpha transparency cleanly without black backgrounds
            }

            let allocExt = isConvertHEICMode ? "converted_jpg" : targetFormat.fileExtension
            let outURL = allocator.reserve(for: inputURL, customOutputDir: customOutputDir, outExt: allocExt)
            let outDir = outURL.deletingLastPathComponent()

            // Disk space check (require 150 MB + 2x original photo size)
            if let vals = try? outDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let avail = vals.volumeAvailableCapacityForImportantUsage,
               avail < origBytes * 2 + 150_000_000 {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .error, status: "Failed (low disk space)", detectedSummary: "\(inW)×\(inH)", chosenPreset: "", outputURL: nil, newBytes: 0, shouldMoveToErrorBucket: false)
            }

            let tempURL = outDir.appendingPathComponent(".\(outURL.deletingPathExtension().lastPathComponent).shrunk_tmp_\(UUID().uuidString.prefix(6)).\(targetFormat.fileExtension)")
            ActiveProcessTracker.shared.registerTempFile(tempURL, slot: slot)
            defer {
                try? FileManager.default.removeItem(at: tempURL)
                ActiveProcessTracker.shared.unregisterTempFile(tempURL, slot: slot)
            }

            let mp = Double(inW * inH) / 1_000_000.0
            let sourceTag: String
            if isScreenshot { sourceTag = "Screenshot \(ext.uppercased())" }
            else if !cameraModel.isEmpty { sourceTag = "\(ext.uppercased()) • \(cameraModel)" }
            else { sourceTag = ext.uppercased() }
            let summary = String(format: "%d×%d (%.1fMP) • %@ • %d-bit", inW, inH, mp, sourceTag, depth)

            // Quality tuning by source category
            let quality: Double
            if isConvertHEICMode {
                quality = 0.92 // High-fidelity archival JPEG when converting back from HEIC
            } else if isScreenshot {
                quality = (targetFormat == .heic) ? 0.82 : 0.84
            } else {
                quality = (targetFormat == .heic) ? 0.84 : 0.85
            }

            var encodeOK = false
            var presetLabel = ""
            var expectBakedOrientation = false

            if depth > 8 && targetFormat == .heic && !hasAlphaProp {
                // 16-bit raster path: CoreImage -> 10-bit Display P3 HEIC
                expectBakedOrientation = true
                if let ciImage = CIImage(contentsOf: inputURL, options: [.applyOrientationProperty: true, .cacheImmediately: false]) {
                    do {
                        try sharedCIContext.writeHEIF10Representation(
                            of: ciImage,
                            to: tempURL,
                            colorSpace: displayP3,
                            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
                        )
                        encodeOK = true
                        presetLabel = String(format: "HEIC 10-bit P3 q=%.0f%%", quality * 100)
                    } catch {
                        encodeOK = false
                    }
                    if !encodeOK {
                        // Fallback via CGImage
                        if let cg = sharedCIContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: displayP3),
                           let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, targetFormat.uti, 1, nil) {
                            var cleanMeta = normalizedOrientationMetadata(from: props)
                            cleanMeta[kCGImageDestinationLossyCompressionQuality] = quality
                            CGImageDestinationAddImage(dest, cg, cleanMeta as CFDictionary)
                            encodeOK = CGImageDestinationFinalize(dest)
                            presetLabel = String(format: "%@ q=%.0f%%", targetFormat.fileExtension.uppercased(), quality * 100)
                        }
                    }
                }
            } else {
                // Fast hardware ImageIO path: zero pixel rotation, preserves 100% original EXIF/GPS/Orientation/ICC profile
                let decodeOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
                if let cg = CGImageSourceCreateImageAtIndex(src, 0, decodeOpts as CFDictionary),
                   let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, targetFormat.uti, 1, nil) {
                    var outMeta = props
                    outMeta[kCGImageDestinationLossyCompressionQuality] = quality
                    // Strip stale file-format specific dictionaries that shouldn't cross formats
                    outMeta.removeValue(forKey: kCGImagePropertyPNGDictionary)
                    outMeta.removeValue(forKey: kCGImagePropertyWebPDictionary)
                    CGImageDestinationAddImage(dest, cg, outMeta as CFDictionary)
                    encodeOK = CGImageDestinationFinalize(dest)
                    presetLabel = String(format: "%@ q=%.0f%%", targetFormat.fileExtension.uppercased(), quality * 100)

                    // Rare fallback (e.g. exotic CMYK / indexed palette that failed direct finalize)
                    if !encodeOK {
                        if let normCG = redrawInStandardRGB(cg, preserveAlpha: hasAlphaProp && targetFormat == .heic),
                           let dest2 = CGImageDestinationCreateWithURL(tempURL as CFURL, targetFormat.uti, 1, nil) {
                            CGImageDestinationAddImage(dest2, normCG, outMeta as CFDictionary)
                            encodeOK = CGImageDestinationFinalize(dest2)
                        }
                    }
                }
            }

            if ActiveProcessTracker.shared.isCancelled {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .skipped, status: "Cancelled", detectedSummary: summary, chosenPreset: presetLabel, outputURL: nil, newBytes: 0)
            }

            guard encodeOK, FileManager.default.fileExists(atPath: tempURL.path) else {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .error, status: "Failed encoding photo", detectedSummary: summary, chosenPreset: presetLabel, outputURL: nil, newBytes: 0)
            }

            // 4. Full pixel decode verification (never header-only) + dimensions + orientation + EXIF/GPS tolerances
            let verifyError = verifyPhotoOutputFullDecode(
                tempURL: tempURL,
                origProps: props,
                inW: inW,
                inH: inH,
                expectBakedOrientation: expectBakedOrientation
            )
            if let errMsg = verifyError {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .error, status: errMsg, detectedSummary: summary, chosenPreset: presetLabel, outputURL: nil, newBytes: 0)
            }

            let newBytes = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? 0
            let savedPct = origBytes > 0 ? Double(origBytes - newBytes) / Double(origBytes) * 100.0 : 0.0

            if !isConvertHEICMode && savedPct < kMinShrinkPercent {
                allocator.release(outURL)
                return PhotoProcessOutcome(
                    state: .skipped,
                    status: String(format: "Skipped (only %.1f%% saved)", savedPct),
                    detectedSummary: summary,
                    chosenPreset: presetLabel,
                    outputURL: nil,
                    newBytes: newBytes
                )
            }

            do {
                try FileManager.default.moveItem(at: tempURL, to: outURL)
            } catch {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .error, status: "Failed saving file", detectedSummary: summary, chosenPreset: presetLabel, outputURL: nil, newBytes: 0, shouldMoveToErrorBucket: false)
            }

            preserveFileTimestamps(from: inputURL, to: outURL)
            SourceInfoXattr.write(origURL: inputURL, origBytes: origBytes, to: outURL)

            return PhotoProcessOutcome(
                state: .done,
                status: "Done",
                detectedSummary: summary,
                chosenPreset: presetLabel,
                outputURL: outURL,
                newBytes: newBytes
            )
        }
    }

    /// Forces full pixel decoding (not header-only) inside an autoreleasepool and checks
    /// dimensions, EXIF Orientation (absent == 1), DateTimeOriginal, and GPS coords within 1e-5°.
    /// Returns `nil` when valid, or an error string if verification fails.
    static func verifyPhotoOutputFullDecode(
        tempURL: URL,
        origProps: [CFString: Any],
        inW: Int,
        inH: Int,
        expectBakedOrientation: Bool
    ) -> String? {
        return autoreleasepool {
            let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let vSrc = CGImageSourceCreateWithURL(tempURL as CFURL, opts as CFDictionary),
                  let vProps = CGImageSourceCopyPropertiesAtIndex(vSrc, 0, opts as CFDictionary) as? [CFString: Any],
                  let outW = vProps[kCGImagePropertyPixelWidth] as? Int,
                  let outH = vProps[kCGImagePropertyPixelHeight] as? Int else {
                return "Failed verifying output header"
            }

            let dimsMatch = expectBakedOrientation
                ? ((outW == inW && outH == inH) || (outW == inH && outH == inW))
                : (outW == inW && outH == inH)
            guard dimsMatch else {
                return "Resolution mismatch (\(outW)×\(outH))"
            }

            // Force FULL pixel decode (catches truncated/corrupt compressed payloads)
            let decodeOpts: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let decoded = CGImageSourceCreateImageAtIndex(vSrc, 0, decodeOpts as CFDictionary),
                  decoded.width == outW,
                  decoded.height == outH,
                  let pixelData = decoded.dataProvider?.data,
                  CFDataGetLength(pixelData) > 0 else {
                return "Failed full pixel decode"
            }

            // Orientation check (absent treated as 1)
            let origOrient = (origProps[kCGImagePropertyOrientation] as? Int) ?? 1
            let outOrient = (vProps[kCGImagePropertyOrientation] as? Int) ?? 1
            if expectBakedOrientation {
                if outOrient != 1 { return "Orientation not normalized (\(outOrient))" }
            } else if origOrient != outOrient {
                return "Orientation mismatch (\(origOrient)→\(outOrient))"
            }

            // EXIF DateTimeOriginal check (only if present in original)
            if let origExif = origProps[kCGImagePropertyExifDictionary] as? [CFString: Any],
               let origDate = origExif[kCGImagePropertyExifDateTimeOriginal] as? String, !origDate.isEmpty {
                let outExif = vProps[kCGImagePropertyExifDictionary] as? [CFString: Any]
                let outDate = outExif?[kCGImagePropertyExifDateTimeOriginal] as? String
                if outDate != origDate {
                    return "EXIF date lost"
                }
            }

            // GPS latitude/longitude tolerance check (only if present in original)
            if let origGPS = origProps[kCGImagePropertyGPSDictionary] as? [CFString: Any],
               let origLat = origGPS[kCGImagePropertyGPSLatitude] as? Double,
               let origLon = origGPS[kCGImagePropertyGPSLongitude] as? Double {
                guard let outGPS = vProps[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                      let outLat = outGPS[kCGImagePropertyGPSLatitude] as? Double,
                      let outLon = outGPS[kCGImagePropertyGPSLongitude] as? Double,
                      abs(origLat - outLat) <= 1e-5,
                      abs(origLon - outLon) <= 1e-5 else {
                    return "GPS metadata lost or drifted"
                }
            }

            return nil
        }
    }

    private static func normalizedOrientationMetadata(from props: [CFString: Any]) -> [CFString: Any] {
        var meta = props
        meta[kCGImagePropertyOrientation] = 1
        if var tiff = meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        return meta
    }

    private static func redrawInStandardRGB(_ cg: CGImage, preserveAlpha: Bool) -> CGImage? {
        let w = cg.width
        let h = cg.height
        let alphaInfo: CGImageAlphaInfo = preserveAlpha ? .premultipliedLast : .noneSkipLast
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: displayP3,
            bitmapInfo: alphaInfo.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

// MARK: - ViewModel (Virtualized UI + Throttled 8Hz Refresh for 10,000+ Items)

struct BatchSettingsSnapshot: Sendable {
    let photoFormat: PhotoOutputFormat
    let videoMode: VideoEncodeMode
    let lowSpaceMode: Bool
    let customOutputDir: URL?
    let skipSloMoAndCinematic: Bool
}

@MainActor
class ShrinkViewModel: ObservableObject {
    // Non-@Published backing store so mutating 20,000 items at 80 files/sec NEVER triggers SwiftUI O(N) diffs!
    private var allJobs: [MediaJob] = []
    private var existingInputPaths = Set<String>()
    private var existingDedupKeys = Set<String>()
    private var nextJobID: Int = 1
    private var currentBatchID: Int = 1
    private var scanGeneration: UInt64 = 0
    private var activeScanCount: Int = 0
    private let pathAllocator = OutputPathAllocator()
    let moveHistory = MoveHistoryStore()

    // Incremental UI index caches (eliminates O(N) full scan inside flushUISnapshot every 125ms)
    private var runningIndices: [Int] = []
    private var queuedIndices: [Int] = []
    private var finishedIndices: [Int] = []
    private var shrunkIndices: [Int] = []
    private var skippedIndices: [Int] = []
    private var errorIndices: [Int] = []
    private var queuedSet = Set<Int>()
    private var runningSet = Set<Int>()
    private var savedBytesTotal: Int64 = 0
    private var unmovedShrunkTotal: Int = 0
    private var activeBatchSettings: BatchSettingsSnapshot? = nil

    var isBatchSettingsLocked: Bool {
        isProcessing || isStopping || (isPaused && queuedCount > 0)
    }

    @Published var canUndoLastMove: Bool = false
    @Published var showUndoSummaryAlert: Bool = false
    @Published var undoSummaryMessage: String = ""

    // Lightweight @Published dashboard & windowed slice (updated at max ~8 Hz)
    @Published var visibleJobs: [MediaJob] = []
    @Published var filter: JobFilter = .activeAndRecent {
        didSet { displayLimit = 200; flushUISnapshot() }
    }
    @Published var displayLimit: Int = 200
    @Published var totalMatchingFilter: Int = 0

    @Published var totalJobsCount: Int = 0
    @Published var completedCount: Int = 0
    @Published var queuedCount: Int = 0
    @Published var shrunkCount: Int = 0
    @Published var unmovedShrunkCount: Int = 0
    @Published var skippedCount: Int = 0
    @Published var errorCount: Int = 0
    @Published var totalSavedBytes: Int64 = 0

    @Published var isScanningFolders: Bool = false
    @Published var scanProgressText: String = ""

    @Published var videoMode: VideoEncodeMode = .hardware
    @Published var photoFormat: PhotoOutputFormat = .heic
    @Published var isProcessing: Bool = false
    @Published var isStopping: Bool = false
    @Published var isPaused: Bool = false
    @Published var customOutputDir: URL? = nil
    @Published var lowSpaceMode: Bool = false // Session-only; ALWAYS resets to Normal Mode on every launch!
    @Published var showEmptyTrashReminder: Bool = false
    @Published var emptyTrashReminderCount: Int = 0
    @Published var showLowDiskAlert: Bool = false
    @Published var lowDiskAlertTitle: String = ""
    @Published var lowDiskAlertMessage: String = ""
    private var trashedCountInSession: Int = 0 // Cumulative count for the session (NEVER resets after #3 reminder!)
    private var lowDiskAlertShownInCurrentPause: Bool = false
    @Published var skipSloMoAndCinematic: Bool = true
    @Published var isTargeted: Bool = false

    @Published var hbPath: String? = nil
    @Published var unverifiedHBPathFound: String? = nil
    @Published var supportsVTH265: Bool = true
    @Published var supportsVTH265_10Bit: Bool = true
    @Published var isInstallingEngine: Bool = false
    @Published var installStatus: String = ""
    @Published var installError: String? = nil

    private var cancelBatchRequested = false
    private var sleepActivity: NSObjectProtocol?
    private var uiRefreshTask: Task<Void, Never>? = nil
    private var uiDirty = false

    private nonisolated static let handBrakeTeamID = "5X9DE89KYV"

    private let appSupportBinDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SmartShrink/bin", isDirectory: true)
    }()

    private var managedHBPath: String {
        appSupportBinDir.appendingPathComponent("HandBrakeCLI").path
    }

    init() {
        raiseFileDescriptorLimit()
        refreshEngineStatus()
    }

    /// Tracks cumulative session count of originals moved to Trash; fires reminder at #3 and #10 ONLY (never resets at #3).
    func recordLowSpaceDeletionResult(_ result: LowSpaceRemovalResult) {
        guard result == .trashed else { return }
        trashedCountInSession += 1
        if trashedCountInSession == 3 || trashedCountInSession == 10 {
            emptyTrashReminderCount = trashedCountInSession
            showEmptyTrashReminder = true
        }
    }

    /// Immediately auto-pauses the batch once per low-disk event and alerts the user appropriately.
    func triggerLowDiskSpacePause(isLowSpaceActive: Bool) {
        guard !lowDiskAlertShownInCurrentPause else { return }
        lowDiskAlertShownInCurrentPause = true
        if isLowSpaceActive && trashedCountInSession > 0 {
            lowDiskAlertTitle = "磁碟空間不足 — 請手動清空垃圾桶"
            lowDiskAlertMessage = "可用磁碟空間低於安全門檻，已自動暫停批次。Low Space 模式已將 \(trashedCountInSession) 個原檔移至垃圾桶，請手動清空垃圾桶以釋放空間後，再點擊「繼續批次」。"
        } else {
            lowDiskAlertTitle = "磁碟空間不足 — 已暫停批次"
            lowDiskAlertMessage = "可用磁碟空間低於安全門檻，已自動暫停批次以避免後續項目失敗。請釋放磁碟空間後，再點擊「繼續批次」。"
        }
        showLowDiskAlert = true
        cancelBatch()
    }

    var handBrakeAvailable: Bool { hbPath != nil }

    var overallProgress: Double {
        guard totalJobsCount > 0 else { return 0 }
        return min(1.0, Double(completedCount) / Double(totalJobsCount))
    }

    // MARK: - Throttled UI Snapshotter (~8 Hz)

    private func markUIDirty() {
        uiDirty = true
    }

    private func startUITimer() {
        guard uiRefreshTask == nil else { return }
        uiRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 125_000_000) // 125ms = 8 Hz max
                guard let self else { break }
                if self.uiDirty {
                    self.flushUISnapshot()
                }
            }
        }
    }

    private func stopUITimer() {
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        flushUISnapshot()
    }

    func showMoreRows() {
        displayLimit += 500
        flushUISnapshot()
    }

    private func appendNewJob(_ job: MediaJob) {
        let idx = allJobs.count
        allJobs.append(job)
        switch job.state {
        case .queued:
            queuedIndices.append(idx)
            queuedSet.insert(idx)
        case .running:
            runningIndices.append(idx)
            runningSet.insert(idx)
        case .done:
            finishedIndices.append(idx)
            shrunkIndices.append(idx)
            if !job.isMovedToReviewed && job.outputURL != nil { unmovedShrunkTotal += 1 }
            if job.newBytes > 0 && job.origBytes > job.newBytes { savedBytesTotal += (job.origBytes - job.newBytes) }
        case .skipped:
            finishedIndices.append(idx)
            skippedIndices.append(idx)
        case .error:
            finishedIndices.append(idx)
            errorIndices.append(idx)
        }
    }

    /// Rebuilds incremental index caches once (used only after compacting `allJobs`, never per 125ms tick).
    private func rebuildIncrementalCaches() {
        runningIndices.removeAll(keepingCapacity: true)
        queuedIndices.removeAll(keepingCapacity: true)
        finishedIndices.removeAll(keepingCapacity: true)
        shrunkIndices.removeAll(keepingCapacity: true)
        skippedIndices.removeAll(keepingCapacity: true)
        errorIndices.removeAll(keepingCapacity: true)
        queuedSet.removeAll(keepingCapacity: true)
        runningSet.removeAll(keepingCapacity: true)
        savedBytesTotal = 0
        unmovedShrunkTotal = 0

        for idx in allJobs.indices {
            let j = allJobs[idx]
            switch j.state {
            case .queued:
                queuedIndices.append(idx)
                queuedSet.insert(idx)
            case .running:
                runningIndices.append(idx)
                runningSet.insert(idx)
            case .done:
                finishedIndices.append(idx)
                shrunkIndices.append(idx)
                if !j.isMovedToReviewed && j.outputURL != nil { unmovedShrunkTotal += 1 }
                if j.newBytes > 0 && j.origBytes > j.newBytes { savedBytesTotal += (j.origBytes - j.newBytes) }
            case .skipped:
                finishedIndices.append(idx)
                skippedIndices.append(idx)
            case .error:
                finishedIndices.append(idx)
                errorIndices.append(idx)
            }
        }
    }

    /// Incrementally updates job state and index caches in amortized O(1) without scanning all jobs.
    private func setJobState(at idx: Int, to newState: JobState) {
        guard idx < allJobs.count else { return }
        let oldState = allJobs[idx].state
        if oldState == newState { return }

        // Remove from old active tracking if needed
        if oldState == .queued {
            queuedSet.remove(idx)
        } else if oldState == .running {
            runningSet.remove(idx)
        } else if oldState == .done {
            // Re-transition from done (rare, e.g. Low Space verify fail)
            if !allJobs[idx].isMovedToReviewed && allJobs[idx].outputURL != nil { unmovedShrunkTotal = max(0, unmovedShrunkTotal - 1) }
            if allJobs[idx].newBytes > 0 && allJobs[idx].origBytes > allJobs[idx].newBytes {
                savedBytesTotal = max(0, savedBytesTotal - (allJobs[idx].origBytes - allJobs[idx].newBytes))
            }
            shrunkIndices.removeAll { $0 == idx }
            finishedIndices.removeAll { $0 == idx }
        }

        allJobs[idx].state = newState
        switch newState {
        case .queued:
            if queuedSet.insert(idx).inserted {
                queuedIndices.append(idx)
            }
        case .running:
            if runningSet.insert(idx).inserted {
                runningIndices.append(idx)
            }
        case .done:
            finishedIndices.append(idx)
            shrunkIndices.append(idx)
            if !allJobs[idx].isMovedToReviewed && allJobs[idx].outputURL != nil { unmovedShrunkTotal += 1 }
            if allJobs[idx].newBytes > 0 && allJobs[idx].origBytes > allJobs[idx].newBytes {
                savedBytesTotal += (allJobs[idx].origBytes - allJobs[idx].newBytes)
            }
        case .skipped:
            finishedIndices.append(idx)
            skippedIndices.append(idx)
        case .error:
            finishedIndices.append(idx)
            errorIndices.append(idx)
        }
    }

    /// O(displayLimit) incremental UI snapshot — never scans all 10,000+ jobs every 125ms.
    func flushUISnapshot() {
        uiDirty = false
        totalJobsCount = allJobs.count

        let shrunkN = shrunkIndices.count
        let skipN = skippedIndices.count
        let errN = errorIndices.count
        let doneN = shrunkN + skipN + errN
        let queuedN = queuedSet.count + runningSet.count

        completedCount = doneN
        queuedCount = queuedN
        shrunkCount = shrunkN
        unmovedShrunkCount = unmovedShrunkTotal
        skippedCount = skipN
        errorCount = errN
        totalSavedBytes = savedBytesTotal

        // Build capped window for SwiftUI List (reads at most displayLimit items!)
        var slice: [MediaJob] = []
        slice.reserveCapacity(min(displayLimit, 256))

        switch filter {
        case .activeAndRecent:
            totalMatchingFilter = runningSet.count + finishedIndices.count + queuedSet.count
            for idx in runningIndices where runningSet.contains(idx) {
                if slice.count >= displayLimit { break }
                if idx < allJobs.count { slice.append(allJobs[idx]) }
            }
            for idx in finishedIndices.reversed() {
                if slice.count >= displayLimit { break }
                if idx < allJobs.count { slice.append(allJobs[idx]) }
            }
            for idx in queuedIndices where queuedSet.contains(idx) {
                if slice.count >= displayLimit { break }
                if idx < allJobs.count { slice.append(allJobs[idx]) }
            }
        case .shrunk:
            totalMatchingFilter = shrunkIndices.count
            for idx in shrunkIndices.reversed() {
                if slice.count >= displayLimit { break }
                if idx < allJobs.count { slice.append(allJobs[idx]) }
            }
        case .skipped:
            totalMatchingFilter = skippedIndices.count
            for idx in skippedIndices.reversed() {
                if slice.count >= displayLimit { break }
                if idx < allJobs.count { slice.append(allJobs[idx]) }
            }
        case .errors:
            totalMatchingFilter = errorIndices.count
            for idx in errorIndices.reversed() {
                if slice.count >= displayLimit { break }
                if idx < allJobs.count { slice.append(allJobs[idx]) }
            }
        }

        visibleJobs = slice
    }

    // MARK: - HandBrake Engine Discovery & Signature-Verified Auto-Download

    /// Synchronously verifies Developer ID signature & official HandBrake Team ID on a background thread.
    /// Rejects ad-hoc builds (including Homebrew's HandBrakeCLI) and tampered binaries.
    nonisolated static func isOfficialHandBrakeBinary(at binaryPath: String, teamID: String = "5X9DE89KYV") -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: binaryPath) else { return false }
        var st = stat()
        guard lstat(binaryPath, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return false }

        func runCodesign(_ args: [String]) -> (Int32, String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
            } catch {
                return (-1, "")
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            try? pipe.fileHandleForReading.close()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        }

        let (vStatus, _) = runCodesign(["--verify", "--strict", binaryPath])
        guard vStatus == 0 else { return false }
        let (iStatus, info) = runCodesign(["-dv", "--verbose=2", binaryPath])
        guard iStatus == 0 else { return false }
        return info.contains("TeamIdentifier=\(teamID)") && info.contains("Authority=Developer ID Application:")
    }

    func refreshEngineStatus() {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("bin/HandBrakeCLI").path)
        }
        candidates.append(contentsOf: [
            managedHBPath,
            "/opt/homebrew/bin/HandBrakeCLI",
            "/usr/local/bin/HandBrakeCLI",
            "/usr/bin/HandBrakeCLI",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/HandBrakeCLI"),
        ])

        // Verify codesign asynchronously so init() / main thread is never blocked.
        Task {
            let scanResult = await Task.detached(priority: .utility) { () -> (verified: String?, unverified: String?) in
                let fm = FileManager.default
                var firstUnverified: String? = nil
                for path in candidates where fm.isExecutableFile(atPath: path) {
                    if Self.isOfficialHandBrakeBinary(at: path, teamID: Self.handBrakeTeamID) {
                        return (path, firstUnverified)
                    }
                    if firstUnverified == nil {
                        firstUnverified = path
                    }
                }
                return (nil, firstUnverified)
            }.value

            self.hbPath = scanResult.verified
            self.unverifiedHBPathFound = scanResult.unverified

            if let path = scanResult.verified {
                let (vt8, vt10) = await probeEncoders(hbPath: path)
                self.supportsVTH265 = vt8
                self.supportsVTH265_10Bit = vt10
                if !vt8 { self.videoMode = .software }
            }
        }
    }

    private func probeEncoders(hbPath: String) async -> (Bool, Bool) {
        await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: hbPath)
            p.arguments = ["--help"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try? p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            try? pipe.fileHandleForReading.close()
            let text = String(data: data, encoding: .utf8) ?? ""
            return (text.contains("vt_h265"), text.contains("vt_h265_10bit"))
        }.value
    }

    func installHandBrakeCLI() async -> Bool {
        guard !isInstallingEngine else { return false }
        isInstallingEngine = true
        installError = nil
        installStatus = "Checking latest HandBrakeCLI release…"

        let targetDir = appSupportBinDir
        let targetBin = managedHBPath

        do {
            let dmgURL = try await resolveLatestDMGURL()
            installStatus = "Downloading official HandBrakeCLI…"
            let (tempFile, response) = try await URLSession.shared.download(from: dmgURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "SmartShrink", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))"])
            }

            let tmpDMG = FileManager.default.temporaryDirectory
                .appendingPathComponent("HandBrakeCLI-\(UUID().uuidString).dmg")
            try? FileManager.default.removeItem(at: tmpDMG)
            try FileManager.default.moveItem(at: tempFile, to: tmpDMG)

            installStatus = "Mounting & verifying Apple signature…"
            let mountPoint = FileManager.default.temporaryDirectory
                .appendingPathComponent("hb_mount_\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            ActiveProcessTracker.shared.registerOwnedMount(mountPoint: mountPoint, dmgURL: tmpDMG)

            defer {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mountPoint.path, "-quiet", "-force"]
                try? detach.run()
                detach.waitUntilExit()
                try? FileManager.default.removeItem(at: tmpDMG)
                try? FileManager.default.removeItem(at: mountPoint)
                ActiveProcessTracker.shared.unregisterOwnedMount(mountPoint: mountPoint, dmgURL: tmpDMG)
            }

            try await runSimple("/usr/bin/hdiutil", ["attach", tmpDMG.path, "-readonly", "-noautoopen", "-nobrowse", "-quiet", "-mountpoint", mountPoint.path])

            let srcCLI = mountPoint.appendingPathComponent("HandBrakeCLI")
            let vals = try? srcCLI.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard FileManager.default.fileExists(atPath: srcCLI.path),
                  vals?.isRegularFile == true,
                  vals?.isSymbolicLink != true else {
                throw NSError(domain: "SmartShrink", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Valid HandBrakeCLI regular binary not found inside DMG"])
            }

            try await verifyOfficialHandBrakeSignature(at: srcCLI.path)

            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: targetBin)
            try FileManager.default.copyItem(at: srcCLI, to: URL(fileURLWithPath: targetBin))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetBin)
            _ = try? await runSimple("/usr/bin/xattr", ["-d", "com.apple.quarantine", "--", targetBin])

            installStatus = "Installed verified HandBrakeCLI!"
            isInstallingEngine = false
            refreshEngineStatus()
            if let path = hbPath {
                let (vt8, vt10) = await probeEncoders(hbPath: path)
                self.supportsVTH265 = vt8
                self.supportsVTH265_10Bit = vt10
            }
            return hbPath != nil
        } catch {
            installError = error.localizedDescription
            installStatus = ""
            isInstallingEngine = false
            return false
        }
    }

    private func verifyOfficialHandBrakeSignature(at binaryPath: String) async throws {
        try await runSimple("/usr/bin/codesign", ["--verify", "--deep", "--strict", binaryPath])
        let expectedTeam = Self.handBrakeTeamID
        let info = try await runCapturingOutput("/usr/bin/codesign", ["-dv", "--verbose=2", binaryPath])
        guard info.contains("TeamIdentifier=\(expectedTeam)"),
              info.contains("Authority=Developer ID Application:") else {
            throw NSError(
                domain: "SmartShrink",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Signature mismatch: binary not Developer ID signed by HandBrake (\(expectedTeam))."]
            )
        }
    }

    nonisolated static func isTrustedHandBrakeDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host == "objects.githubusercontent.com" || host.hasSuffix(".githubusercontent.com")
    }

    private func resolveLatestDMGURL() async throws -> URL {
        let fallback = URL(string: "https://github.com/HandBrake/HandBrake/releases/download/1.11.2/HandBrakeCLI-1.11.2.dmg")!
        guard let apiURL = URL(string: "https://api.github.com/repos/HandBrake/HandBrake/releases/latest") else {
            return fallback
        }
        var req = URLRequest(url: apiURL)
        req.setValue("SmartShrink-macOS", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse, http.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let assets = json["assets"] as? [[String: Any]] {
            for asset in assets {
                if let name = asset["name"] as? String,
                   name.hasPrefix("HandBrakeCLI-"),
                   name.hasSuffix(".dmg"),
                   let dl = asset["browser_download_url"] as? String,
                   let url = URL(string: dl),
                   Self.isTrustedHandBrakeDownloadURL(url) {
                    return url
                }
            }
        }
        return fallback
    }

    private func runSimple(_ exe: String, _ args: [String]) async throws {
        _ = try await runCapturingOutput(exe, args)
    }

    private func runCapturingOutput(_ exe: String, _ args: [String]) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            try? pipe.fileHandleForReading.close()
            let msg = String(data: data, encoding: .utf8) ?? ""
            if p.terminationStatus != 0 {
                throw NSError(domain: "SmartShrink", code: Int(p.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: "\(exe) failed: \(msg.prefix(220))"])
            }
            return msg
        }.value
    }

    // MARK: - Supported Extensions & O(N) Background Directory Scanner

    nonisolated static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "mts", "m2ts", "ts",
        "webm", "mpg", "mpeg", "vob", "wmv", "flv", "f4v", "3gp",
        "3g2", "ogv", "dv", "mxf", "asf", "rmvb", "divx"
    ]

    nonisolated static let rasterPhotoExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "webp", "tiff", "tif", "bmp", "heic", "heif"
    ]

    nonisolated static func classifyExtension(_ ext: String) -> MediaKind? {
        if rasterPhotoExtensions.contains(ext) { return .photo }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }

    nonisolated static func isGeneratedOutputStem(_ stem: String) -> Bool {
        if stem.hasSuffix("_shrunk") { return true }
        if stem.range(of: #"_shrunk_\d+$"#, options: .regularExpression) != nil { return true }
        if stem.contains(".shrunk_tmp_") { return true }
        return false
    }

    private struct DiscoveredCandidate: Sendable {
        let url: URL
        let rootFolderURL: URL?
        let kind: MediaKind
        let size: Int64
        let alreadyHasShrunkSibling: Bool
        let isLivePhotoMotion: Bool
    }

    nonisolated static func baseStemFromGenerated(_ lowerStem: String) -> String? {
        if lowerStem.hasSuffix("_shrunk") {
            return String(lowerStem.dropLast("_shrunk".count))
        }
        if let range = lowerStem.range(of: #"_shrunk_\d+$"#, options: .regularExpression) {
            return String(lowerStem[..<range.lowerBound])
        }
        return nil
    }

    nonisolated static func isInsideReservedBucket(_ url: URL, root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let p = url.standardizedFileURL.path
        guard p.hasPrefix(prefix) else { return false }
        let rel = String(p.dropFirst(prefix.count))
        let firstComp = rel.split(separator: "/", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        return firstComp == "untouched" || firstComp == "error" || firstComp == "reviewed" || firstComp == "livephoto"
    }

    func addURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let locked = activeBatchSettings
        let sameFolderMode = ((locked?.customOutputDir ?? customOutputDir) == nil)
        let selectedPhotoFormat = locked?.photoFormat ?? photoFormat
        let isConvertHEICMode = (selectedPhotoFormat == .heicToJpeg)
        let myScanGen = scanGeneration

        activeScanCount += 1
        isScanningFolders = true
        scanProgressText = "Scanning dropped items…"

        Task {
            let candidates = await Task.detached(priority: .userInitiated) { [urls, sameFolderMode, isConvertHEICMode] () -> [DiscoveredCandidate] in
                let fm = FileManager.default
                var rawFiles: [(url: URL, rootFolder: URL?, kind: MediaKind, size: Int64)] = []
                rawFiles.reserveCapacity(4096)
                var seenDedupKeys = Set<String>()

                // Per-directory caches built in O(N) total (NEVER O(N^2)!)
                var dirGeneratedURLs: [String: [String: [URL]]] = [:]
                var dirSourceStemCounts: [String: [String: Int]] = [:]
                var dirHeicStillStems: [String: Set<String>] = [:]

                func recordDirEntry(_ cleanURL: URL, rootFolder: URL?) {
                    // Skip symlinks completely (using lstat / isSymbolicLinkKey, never resolvingSymlinksInPath comparison)
                    if isSymlinkOrUnderSymlink(cleanURL, root: rootFolder) {
                        return
                    }

                    let parent = cleanURL.deletingLastPathComponent().path
                    let ext = cleanURL.pathExtension.lowercased()
                    let stem = cleanURL.deletingPathExtension().lastPathComponent
                    let lowerStem = stem.lowercased()

                    // In HEIC -> JPG convert mode, allow converting `*_shrunk.heic` files back to `.jpg`!
                    if !isConvertHEICMode && Self.isGeneratedOutputStem(stem) {
                        if let origStem = Self.baseStemFromGenerated(lowerStem) {
                            dirGeneratedURLs[parent, default: [:]][origStem, default: []].append(cleanURL)
                        }
                        return
                    }
                    if isConvertHEICMode && (stem.contains(".shrunk_tmp_") || (ext != "heic" && ext != "heif")) {
                        return
                    }

                    guard let kind = Self.classifyExtension(ext) else { return }
                    let dedup = mediaDedupKey(for: cleanURL)
                    guard seenDedupKeys.insert(dedup).inserted else { return }

                    dirSourceStemCounts[parent, default: [:]][lowerStem, default: 0] += 1
                    if ext == "heic" || ext == "heif" {
                        dirHeicStillStems[parent, default: []].insert(lowerStem)
                    }

                    let sz = (try? cleanURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                        ?? ((try? fm.attributesOfItem(atPath: cleanURL.path)[.size] as? Int64) ?? 0)
                    rawFiles.append((cleanURL, rootFolder, kind, sz))
                }

                var counter = 0
                for raw in urls {
                    let cleanRoot = raw.standardizedFileURL
                    // Skip dropped symlink root itself
                    if isSymlinkOrUnderSymlink(cleanRoot, root: nil) { continue }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: cleanRoot.path, isDirectory: &isDir) else { continue }
                    if isDir.boolValue {
                        if let enumerator = fm.enumerator(
                            at: cleanRoot,
                            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                            options: [.skipsHiddenFiles, .skipsPackageDescendants]
                        ) {
                            while let nextObj = enumerator.nextObject() {
                                counter += 1
                                if counter % 500 == 0 {
                                    let countSnap = rawFiles.count
                                    Task { @MainActor in
                                        self.scanProgressText = "Scanning folders… found \(countSnap) media files"
                                    }
                                }
                                autoreleasepool {
                                    if let fileURL = nextObj as? URL {
                                        let cleanChild = fileURL.standardizedFileURL
                                        let isSym = isSymlinkOrUnderSymlink(cleanChild, root: cleanRoot)
                                        if isSym {
                                            let isSubDir = (try? cleanChild.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                                            if isSubDir { enumerator.skipDescendants() }
                                            return
                                        }
                                        // Skip our own `untouched` / `error` / `reviewed` / `livephoto` output buckets
                                        if Self.isInsideReservedBucket(cleanChild, root: cleanRoot) {
                                            let isSubDir = (try? cleanChild.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                                            if isSubDir {
                                                enumerator.skipDescendants()
                                            }
                                            return
                                        }
                                        let isReg = (try? cleanChild.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
                                        if isReg {
                                            recordDirEntry(cleanChild, rootFolder: cleanRoot)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        let parentURL = cleanRoot.deletingLastPathComponent()
                        let parentPath = parentURL.path
                        if dirGeneratedURLs[parentPath] == nil {
                            dirGeneratedURLs[parentPath] = [:]
                            if let siblings = try? fm.contentsOfDirectory(at: parentURL, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
                                for sib in siblings {
                                    if isSymlinkOrUnderSymlink(sib, root: nil) { continue }
                                    let sStem = sib.deletingPathExtension().lastPathComponent
                                    let sLower = sStem.lowercased()
                                    let sExt = sib.pathExtension.lowercased()
                                    if Self.isGeneratedOutputStem(sStem) {
                                        if let origStem = Self.baseStemFromGenerated(sLower) {
                                            dirGeneratedURLs[parentPath, default: [:]][origStem, default: []].append(sib)
                                        }
                                    } else if Self.classifyExtension(sExt) != nil {
                                        dirSourceStemCounts[parentPath, default: [:]][sLower, default: 0] += 1
                                        if sExt == "heic" || sExt == "heif" {
                                            dirHeicStillStems[parentPath, default: []].insert(sLower)
                                        }
                                    }
                                }
                            }
                        }
                        recordDirEntry(cleanRoot, rootFolder: nil)
                    }
                }

                rawFiles.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }

                var results: [DiscoveredCandidate] = []
                results.reserveCapacity(rawFiles.count)

                for item in rawFiles {
                    let parent = item.url.deletingLastPathComponent().path
                    let stemLower = item.url.deletingPathExtension().lastPathComponent.lowercased()
                    let extLower = item.url.pathExtension.lowercased()
                    let sameStemCount = dirSourceStemCounts[parent]?[stemLower] ?? 1

                    let hasFreshShrunk: Bool = {
                        guard !isConvertHEICMode, sameFolderMode, sameStemCount == 1,
                              let genURLs = dirGeneratedURLs[parent]?[stemLower], !genURLs.isEmpty else {
                            return false
                        }
                        return genURLs.contains { SourceInfoXattr.isOutputFresh(outputURL: $0, forSource: item.url, origBytes: item.size) }
                    }()

                    // Live Photo motion companion = `.mov` with a sibling `.heic`/`.heif` still of the exact same stem
                    let isLiveMotion: Bool = {
                        if isConvertHEICMode { return false }
                        guard extLower == "mov" else { return false }
                        return dirHeicStillStems[parent]?.contains(stemLower) ?? false
                    }()

                    results.append(DiscoveredCandidate(
                        url: item.url,
                        rootFolderURL: item.rootFolder,
                        kind: isLiveMotion ? .livePhotoMotion : item.kind,
                        size: item.size,
                        alreadyHasShrunkSibling: hasFreshShrunk,
                        isLivePhotoMotion: isLiveMotion
                    ))
                }
                return results
            }.value

            activeScanCount = max(0, activeScanCount - 1)
            isScanningFolders = (activeScanCount > 0)
            if !isScanningFolders { scanProgressText = "" }

            // Drop stale scan results if the list was cleared while scanning
            guard myScanGen == scanGeneration else { return }

            var addedRunnable = false
            for cand in candidates {
                let dKey = mediaDedupKey(for: cand.url)
                guard existingDedupKeys.insert(dKey).inserted else {
                    continue
                }
                existingInputPaths.insert(cand.url.path)
                let jid = nextJobID
                nextJobID += 1

                if cand.isLivePhotoMotion {
                    // Queue Live Photo `.mov` for execution-time move to `livephoto/` (NEVER move/trash during scan!)
                    var job = MediaJob(id: jid, inputURL: cand.url, rootFolderURL: cand.rootFolderURL, kind: .livePhotoMotion, origBytes: cand.size)
                    job.detectedSummary = "Live Photo 動態片段 (.mov)"
                    job.status = "Queued → livephoto/"
                    appendNewJob(job)
                    addedRunnable = true
                    continue
                }

                if cand.alreadyHasShrunkSibling {
                    var job = MediaJob(id: jid, inputURL: cand.url, rootFolderURL: cand.rootFolderURL, kind: cand.kind, origBytes: cand.size)
                    job.state = .skipped
                    job.progress = 1.0
                    job.detectedSummary = "Existing fresh _shrunk output found"
                    job.status = "Skipped (already shrunk)"
                    appendNewJob(job)
                    continue
                }

                appendNewJob(MediaJob(id: jid, inputURL: cand.url, rootFolderURL: cand.rootFolderURL, kind: cand.kind, origBytes: cand.size))
                addedRunnable = true
            }

            flushUISnapshot()
            if addedRunnable && !isProcessing && !isPaused {
                startQueue()
            }
        }
    }

    // MARK: - File Dialogs & Batch Controls

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .movie, .video, .mpeg4Movie, .quickTimeMovie, .folder]
        if panel.runModal() == .OK {
            addURLs(panel.urls)
        }
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Output Folder"
        if panel.runModal() == .OK {
            customOutputDir = panel.url
        }
    }

    func resetToSameFolder() {
        customOutputDir = nil
    }

    /// Stops active encoding safely while keeping the working queue & completed cache intact so Resume continues right where it left off.
    func cancelBatch() {
        guard isProcessing && !isStopping else { return }
        isStopping = true
        cancelBatchRequested = true
        isPaused = true
        ActiveProcessTracker.shared.stopForPause()
        flushUISnapshot()
    }

    /// Resumes processing the paused queue from the remaining unfinished items without re-scanning folders.
    func resumeBatch() {
        guard !isProcessing && !isStopping else { return }
        let hasRemaining = allJobs.contains { $0.state == .queued }
        guard hasRemaining else {
            isPaused = false
            flushUISnapshot()
            return
        }
        isPaused = false
        cancelBatchRequested = false
        lowDiskAlertShownInCurrentPause = false
        startQueue()
    }

    func undoLastMoves() {
        guard !isProcessing && !isStopping else { return }
        guard let result = moveHistory.undoLatestBatch() else { return }
        for url in result.restoredOrigURLs {
            existingInputPaths.remove(url.path)
            existingDedupKeys.remove(mediaDedupKey(for: url))
        }
        canUndoLastMove = moveHistory.hasUndoableBatch
        undoSummaryMessage = "已復原 \(result.restoredCount) 個檔案（衝突未覆寫：\(result.skippedConflicts)，失敗：\(result.failedCount)）。"
        showUndoSummaryAlert = true
        flushUISnapshot()
    }

    private func moveAndRecordIfNotCancelled(
        fileURL: URL,
        bucket: String,
        rootFolderURL: URL?,
        customOutputDir: URL?
    ) -> URL? {
        guard !cancelBatchRequested && !ActiveProcessTracker.shared.isCancelled else { return nil }
        let dest = FolderRouter.moveIntoBucket(
            fileURL: fileURL,
            bucket: bucket,
            rootFolderURL: rootFolderURL,
            customOutputDir: customOutputDir
        )
        if let dest {
            recordBucketMove(origURL: fileURL, destURL: dest, bucket: bucket)
        }
        return dest
    }

    private func recordBucketMove(origURL: URL, destURL: URL, bucket: String) {
        moveHistory.record(batchID: currentBatchID, origURL: origURL, destURL: destURL, bucket: bucket)
        Task { @MainActor in
            self.canUndoLastMove = self.moveHistory.hasUndoableBatch
        }
    }

    /// Clears ONLY completed items (done / skipped / error) — NEVER deletes paused queued items.
    func clearFinished() {
        guard !isProcessing && !isStopping else { return }
        scanGeneration &+= 1
        allJobs.removeAll { $0.state == .done || $0.state == .skipped || $0.state == .error }
        existingInputPaths = Set(allJobs.map { $0.inputURL.path })
        existingDedupKeys = Set(allJobs.map { mediaDedupKey(for: $0.inputURL) })
        if allJobs.isEmpty {
            isPaused = false
            cancelBatchRequested = false
            activeBatchSettings = nil
            pathAllocator.reset()
        }
        rebuildIncrementalCaches()
        displayLimit = 200
        flushUISnapshot()
    }

    /// Discards remaining queued items while paused and unlocks batch settings.
    func discardPausedQueue() {
        guard !isProcessing && !isStopping && isPaused else { return }
        scanGeneration &+= 1
        allJobs.removeAll { $0.state == .queued || $0.state == .running }
        existingInputPaths = Set(allJobs.map { $0.inputURL.path })
        existingDedupKeys = Set(allJobs.map { mediaDedupKey(for: $0.inputURL) })
        isPaused = false
        cancelBatchRequested = false
        activeBatchSettings = nil
        pathAllocator.reset()
        rebuildIncrementalCaches()
        displayLimit = 200
        flushUISnapshot()
    }

    func moveAllShrunkToReviewed() {
        guard !isProcessing else { return }
        let customDir = activeBatchSettings?.customOutputDir ?? customOutputDir
        for i in shrunkIndices {
            guard i < allJobs.count,
                  allJobs[i].state == .done,
                  !allJobs[i].isMovedToReviewed,
                  let outURL = allJobs[i].outputURL else { continue }
            if let moved = FolderRouter.moveIntoBucket(
                fileURL: outURL,
                bucket: "REVIEWED",
                rootFolderURL: allJobs[i].rootFolderURL,
                customOutputDir: customDir,
                referenceURL: allJobs[i].inputURL
            ) {
                allJobs[i].outputURL = moved
                allJobs[i].movedToURL = moved
                allJobs[i].isMovedToReviewed = true
                allJobs[i].status = "Moved → REVIEWED"
                unmovedShrunkTotal = max(0, unmovedShrunkTotal - 1)
            }
        }
        flushUISnapshot()
    }

    private func beginPreventingSleep() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "SmartShrink 10,000+ batch media compression"
        )
    }

    private func endPreventingSleep() {
        if let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    // MARK: - Bounded Worker Execution (4 Photo Workers + Sequential Video Worker)

    private func startQueue() {
        guard !isProcessing else { return }
        if activeBatchSettings == nil {
            activeBatchSettings = BatchSettingsSnapshot(
                photoFormat: photoFormat,
                videoMode: videoMode,
                lowSpaceMode: lowSpaceMode,
                customOutputDir: customOutputDir,
                skipSloMoAndCinematic: skipSloMoAndCinematic
            )
        }
        let batchSettings = activeBatchSettings!
        isProcessing = true
        cancelBatchRequested = false
        ActiveProcessTracker.shared.resetCancel()
        beginPreventingSleep()
        startUITimer()

        Task {
            defer {
                stopUITimer()
                endPreventingSleep()
                isStopping = false
                isProcessing = false
                if queuedSet.isEmpty && runningSet.isEmpty {
                    isPaused = false
                    activeBatchSettings = nil
                    currentBatchID += 1
                }
                canUndoLastMove = moveHistory.hasUndoableBatch
                flushUISnapshot()
            }

            // Loop until no queued items remain (supports dropping additional folders mid-run!)
            while !cancelBatchRequested {
                // Phase 0: Move queued Live Photo `.mov` companions safely to `livephoto/` (respects pause & Undo!)
                var livePhotoIndices: [Int] = []
                for i in queuedIndices where queuedSet.contains(i) && allJobs[i].isLivePhotoMotion {
                    livePhotoIndices.append(i)
                }
                if !livePhotoIndices.isEmpty {
                    for lpIdx in livePhotoIndices {
                        if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled { break }
                        let srcURL = allJobs[lpIdx].inputURL
                        let rootURL = allJobs[lpIdx].rootFolderURL
                        let customDir = batchSettings.customOutputDir
                        // Double-check pause/cancel right before moving
                        if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled { break }
                        if let moved = FolderRouter.moveIntoBucket(
                            fileURL: srcURL,
                            bucket: "livephoto",
                            rootFolderURL: rootURL,
                            customOutputDir: customDir
                        ) {
                            recordBucketMove(origURL: srcURL, destURL: moved, bucket: "livephoto")
                            allJobs[lpIdx].movedToURL = moved
                            setJobState(at: lpIdx, to: .skipped)
                            allJobs[lpIdx].progress = 1.0
                            allJobs[lpIdx].status = "已移至 livephoto/"
                        } else {
                            setJobState(at: lpIdx, to: .error)
                            allJobs[lpIdx].progress = 0
                            allJobs[lpIdx].status = "無法移至 livephoto/"
                        }
                        markUIDirty()
                    }
                    if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled { break }
                }

                // Phase 1: Drain all queued PHOTOS with a bounded 4-worker pool (blazing fast, <400 MB flat RAM)
                var queuedPhotoIndices: [Int] = []
                for i in queuedIndices where queuedSet.contains(i) && allJobs[i].isPhoto {
                    queuedPhotoIndices.append(i)
                }

                if !queuedPhotoIndices.isEmpty {
                    await runPhotoPool(indices: queuedPhotoIndices, settings: batchSettings)
                    if cancelBatchRequested { break }
                    continue // Re-check in case more photos were dropped
                }

                // Phase 2: Process next queued VIDEO sequentially via HandBrakeCLI
                guard let vidIdx = queuedIndices.first(where: { queuedSet.contains($0) && !allJobs[$0].isPhoto && !allJobs[$0].isLivePhotoMotion }) else {
                    break
                }

                if !handBrakeAvailable {
                    let ok = await installHandBrakeCLI()
                    if !ok {
                        let remainingVids = queuedIndices.filter { queuedSet.contains($0) && !allJobs[$0].isPhoto && !allJobs[$0].isLivePhotoMotion }
                        for i in remainingVids {
                            setJobState(at: i, to: .error)
                            allJobs[i].status = "HandBrakeCLI download failed"
                        }
                        markUIDirty()
                        break
                    }
                }

                await processVideoJob(at: vidIdx, settings: batchSettings)
            }

            flushUISnapshot()
        }
    }

    private func runPhotoPool(indices: [Int], settings: BatchSettingsSnapshot) async {
        let cursor = IndexCursor(indices: indices)
        let config = PhotoProcessConfig(
            format: settings.photoFormat
        )
        let customDir = settings.customOutputDir
        let isLowSpace = settings.lowSpaceMode
        let allocator = pathAllocator
        let workerCount = min(4, indices.count)

        await withTaskGroup(of: Void.self) { group in
            for workerIdx in 0..<workerCount {
                let slotName = "worker_\(workerIdx)"
                group.addTask { [weak self] in
                    while !ActiveProcessTracker.shared.isCancelled, let idx = cursor.next() {
                        guard let self else { break }
                        let jobSnap: (url: URL, root: URL?, bytes: Int64)? = await MainActor.run {
                            guard !self.cancelBatchRequested, !ActiveProcessTracker.shared.isCancelled,
                                  idx < self.allJobs.count, self.allJobs[idx].state == .queued else { return nil }
                            self.setJobState(at: idx, to: .running)
                            self.allJobs[idx].status = "Shrinking…"
                            self.allJobs[idx].progress = 0.3
                            self.markUIDirty()
                            return (self.allJobs[idx].inputURL, self.allJobs[idx].rootFolderURL, self.allJobs[idx].origBytes)
                        }
                        guard let snap = jobSnap else { continue }

                        // Synchronous autoreleasepool execution on background thread
                        let outcome = PhotoEngine.process(
                            inputURL: snap.url,
                            origBytes: snap.bytes,
                            config: config,
                            allocator: allocator,
                            customOutputDir: customDir,
                            slot: slotName
                        )

                        if outcome.status == "Failed (low disk space)" {
                            await MainActor.run {
                                if idx < self.allJobs.count {
                                    self.allJobs[idx].outputURL = nil
                                    self.setJobState(at: idx, to: .queued)
                                    self.allJobs[idx].status = "已暫停（等待空間）"
                                    self.allJobs[idx].progress = 0
                                    self.markUIDirty()
                                }
                                self.triggerLowDiskSpacePause(isLowSpaceActive: isLowSpace)
                            }
                            break
                        }

                        // Re-check pause/cancel state right before ANY original file mutation (trash or move)
                        let wasAbortedByCancel = (outcome.status == "Cancelled")
                            || ActiveProcessTracker.shared.isCancelled

                        // Low Space Mode: move original to Trash ONLY after verified output AND not paused/cancelled
                        var lowSpaceResult: LowSpaceRemovalResult? = nil
                        if !wasAbortedByCancel, !ActiveProcessTracker.shared.isCancelled,
                           isLowSpace, outcome.state == .done,
                           let outURL = outcome.outputURL,
                           FileManager.default.fileExists(atPath: outURL.path) {
                            lowSpaceResult = removeOriginalForLowSpace(snap.url)
                        }

                        // Move skipped files -> `untouched/`, corrupt/failed media -> `error/` (NEVER move if paused/cancelled!)
                        var movedBucketName: String? = nil
                        let finalMovedDest: URL?
                        if wasAbortedByCancel || ActiveProcessTracker.shared.isCancelled {
                            finalMovedDest = nil
                        } else if outcome.state == .skipped {
                            finalMovedDest = FolderRouter.moveIntoBucket(
                                fileURL: snap.url,
                                bucket: "untouched",
                                rootFolderURL: snap.root,
                                customOutputDir: customDir
                            )
                            if finalMovedDest != nil { movedBucketName = "untouched" }
                        } else if outcome.state == .error && outcome.shouldMoveToErrorBucket {
                            finalMovedDest = FolderRouter.moveIntoBucket(
                                fileURL: snap.url,
                                bucket: "error",
                                rootFolderURL: snap.root,
                                customOutputDir: customDir
                            )
                            if finalMovedDest != nil { movedBucketName = "error" }
                        } else {
                            finalMovedDest = nil
                        }
                        if let dest = finalMovedDest, let bkt = movedBucketName {
                            await MainActor.run {
                                self.recordBucketMove(origURL: snap.url, destURL: dest, bucket: bkt)
                            }
                        }

                        let removalResult = lowSpaceResult
                        await MainActor.run {
                            guard idx < self.allJobs.count else { return }
                            if (wasAbortedByCancel || self.cancelBatchRequested) && outcome.state != .done && finalMovedDest == nil {
                                if let out = outcome.outputURL {
                                    allocator.release(out)
                                }
                                self.allJobs[idx].outputURL = nil
                                self.setJobState(at: idx, to: .queued)
                                self.allJobs[idx].status = "已暫停（等待繼續）"
                                self.allJobs[idx].progress = 0
                            } else {
                                if let res = removalResult {
                                    switch res {
                                    case .trashed:
                                        self.allJobs[idx].status = "Done (orig trashed)"
                                    case .failedToTrash:
                                        self.allJobs[idx].status = "Done (orig kept)"
                                    }
                                    self.recordLowSpaceDeletionResult(res)
                                } else {
                                    self.allJobs[idx].status = outcome.status
                                }
                                self.allJobs[idx].detectedSummary = outcome.detectedSummary
                                self.allJobs[idx].chosenPreset = outcome.chosenPreset
                                self.allJobs[idx].outputURL = outcome.outputURL
                                self.allJobs[idx].movedToURL = finalMovedDest
                                self.allJobs[idx].newBytes = outcome.newBytes
                                self.allJobs[idx].progress = outcome.state == .error ? 0 : 1.0
                                self.setJobState(at: idx, to: outcome.state)
                            }
                            self.markUIDirty()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Universal Video Pipeline (HandBrakeCLI)

    private struct VideoScanResult {
        let width: Int
        let height: Int
        let durSec: Double
        let fps: Double
        let mbps: Double
        let codec: String
        let is10BitOrHigher: Bool
        let isHDR: Bool
        let isDolbyVision: Bool
        let isHDR10PlusBestEffort: Bool
        let hasAttachments: Bool
        let hdrLabel: String
        let isInterlaced: Bool
        let isCinematic: Bool
        let audioTrackCount: Int
        let audioSummary: String
        let textSubtitleTracks: [Int]
    }

    private nonisolated static func firstRegexGroups(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return []
        }
        var groups: [String] = []
        for i in 1..<match.numberOfRanges {
            let r = match.range(at: i)
            groups.append(r.location != NSNotFound ? ns.substring(with: r) : "")
        }
        return groups
    }

    private func scanVideo(_ url: URL, origBytes: Int64, hb: String) async -> VideoScanResult {
        await Task.detached(priority: .userInitiated) {
            // Re-verify Developer ID signature immediately before launching HandBrakeCLI (TOCTOU protection)
            guard Self.isOfficialHandBrakeBinary(at: hb, teamID: Self.handBrakeTeamID) else {
                return VideoScanResult(
                    width: 0, height: 0, durSec: 0, fps: 0, mbps: 0,
                    codec: "Video", is10BitOrHigher: false, isHDR: false,
                    isDolbyVision: false, isHDR10PlusBestEffort: false, hasAttachments: false,
                    hdrLabel: "8-bit SDR", isInterlaced: false, isCinematic: false,
                    audioTrackCount: 0, audioSummary: "Unverified", textSubtitleTracks: []
                )
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: hb)
            p.arguments = ["-i", url.path, "--scan", "-t", "1", "--previews", "1:0"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try? p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            try? pipe.fileHandleForReading.close()
            let text = String(data: data, encoding: .utf8) ?? ""

            var w = 0, h = 0
            var fps = 0.0
            let sizeGroups = Self.firstRegexGroups(#"\+\s*size:\s*(\d+)x(\d+)[^\n]*?,\s*([\d.]+)\s*fps"#, in: text)
            if sizeGroups.count == 3 {
                w = Int(sizeGroups[0]) ?? 0
                h = Int(sizeGroups[1]) ?? 0
                fps = Double(sizeGroups[2]) ?? 0.0
            }

            var durSec = 0.0
            let durGroups = Self.firstRegexGroups(#"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)"#, in: text)
            if durGroups.count == 3 {
                durSec = (Double(durGroups[0]) ?? 0) * 3600 + (Double(durGroups[1]) ?? 0) * 60 + (Double(durGroups[2]) ?? 0)
            } else {
                let dur2 = Self.firstRegexGroups(#"\+\s*duration:\s*(\d+):(\d+):(\d+)"#, in: text)
                if dur2.count == 3 {
                    durSec = (Double(dur2[0]) ?? 0) * 3600 + (Double(dur2[1]) ?? 0) * 60 + (Double(dur2[2]) ?? 0)
                }
            }

            var kbps = 0.0
            let brGroups = Self.firstRegexGroups(#"Duration:[^\n]*?bitrate:\s*(\d+)\s*kb/s"#, in: text)
            if let first = brGroups.first, let val = Double(first) {
                kbps = val
            } else if durSec > 0 && origBytes > 0 {
                kbps = (Double(origBytes) * 8.0 / 1000.0) / durSec
            }

            let lower = text.lowercased()
            let isDolbyVision = text.contains("Dolby Vision") || text.contains("DOVI") || lower.contains("dovi")
            // Best-effort HDR10+ detection only (HandBrake --scan does not expose all ST 2094-40 metadata reliably)
            let isHDR10PlusBestEffort = lower.contains("hdr10+") || lower.contains("hdr10plus") || lower.contains("2094-40")
            let hasAttachments = lower.contains("attachment:") || lower.contains("attachments:") || lower.contains("application/x-truetype-font") || lower.contains("font/ttf") || lower.contains("font/otf")
            let isHDR = text.contains("arib-std-b67") || text.contains("smpte2084") || text.contains("bt2020") || isDolbyVision || isHDR10PlusBestEffort
            let is10BitOrHigher = text.contains("10le") || text.contains("10be") || text.contains("12le") || text.contains("12be") || text.contains("p010") || text.contains("p210") || text.contains("p410") || isHDR

            let hdrLabel: String
            if isDolbyVision { hdrLabel = "10-bit DV/HDR" }
            else if isHDR10PlusBestEffort { hdrLabel = "HDR10+ (best-effort)" }
            else if text.contains("arib-std-b67") { hdrLabel = "10-bit HLG HDR" }
            else if text.contains("smpte2084") { hdrLabel = "10-bit HDR10" }
            else if isHDR { hdrLabel = "HDR" }
            else if is10BitOrHigher { hdrLabel = "10-bit SDR" }
            else { hdrLabel = "8-bit SDR" }

            let isInterlaced = lower.contains("top first") || lower.contains("bottom first") || lower.contains("top coded first") || lower.contains("interlaced")
            let isCinematic = lower.contains("cinematic") || lower.contains("com.apple.quicktime.cinematic")

            var codec = "Video"
            let codecGroups = Self.firstRegexGroups(#"Video:\s*([a-zA-Z0-9_]+)"#, in: text)
            if let raw = codecGroups.first?.lowercased() {
                switch raw {
                case "h264", "avc1": codec = "H.264"
                case "hevc", "h265": codec = "HEVC"
                case "av1": codec = "AV1"
                case "vp9": codec = "VP9"
                case "vp8": codec = "VP8"
                case "prores": codec = "ProRes"
                case "dnxhd", "dnxhr": codec = "DNxHR"
                case "mpeg2video": codec = "MPEG-2"
                case "mpeg4": codec = "MPEG-4"
                case "mjpeg": codec = "MJPEG"
                case "wmv3", "vc1": codec = "WMV/VC-1"
                default: codec = raw.uppercased()
                }
            }

            var audioCount = 0
            var textSubs: [Int] = []
            enum Section { case none, audio, subs }
            var sec: Section = .none
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("+ audio tracks:") { sec = .audio; continue }
                else if line.hasPrefix("+ subtitle tracks:") { sec = .subs; continue }
                else if line.hasPrefix("+ ") && Self.firstRegexGroups(#"^\+\s*(\d+),"#, in: line).isEmpty {
                    if sec != .none { sec = .none }
                }
                if sec == .audio {
                    if Self.firstRegexGroups(#"^\+\s*(\d+),"#, in: line).count == 1 { audioCount += 1 }
                } else if sec == .subs {
                    let g = Self.firstRegexGroups(#"^\+\s*(\d+),"#, in: line)
                    if let idxStr = g.first, let subIdx = Int(idxStr) {
                        let u = line.uppercased()
                        let isBitmap = u.contains("PGS") || u.contains("VOBSUB") || u.contains("DVB") || u.contains("DVD") || u.contains("XSUB")
                        if !isBitmap { textSubs.append(subIdx) }
                    }
                }
            }

            let audSummary: String
            if audioCount == 0 { audSummary = "Silent" }
            else if audioCount == 1 {
                audSummary = (lower.contains("audio: pcm") || lower.contains("audio: flac") || lower.contains("audio: dts") || lower.contains("audio: opus"))
                    ? "1 audio→AAC" : "1 audio copy"
            } else {
                audSummary = "\(audioCount) audio tracks"
            }

            return VideoScanResult(
                width: w, height: h, durSec: durSec, fps: fps, mbps: kbps / 1000.0,
                codec: codec, is10BitOrHigher: is10BitOrHigher, isHDR: isHDR,
                isDolbyVision: isDolbyVision, isHDR10PlusBestEffort: isHDR10PlusBestEffort,
                hasAttachments: hasAttachments, hdrLabel: hdrLabel,
                isInterlaced: isInterlaced, isCinematic: isCinematic,
                audioTrackCount: audioCount, audioSummary: audSummary,
                textSubtitleTracks: textSubs
            )
        }.value
    }

    private func hasEnoughDiskSpace(for directory: URL, requiredBytes: Int64) -> Bool {
        if let vals = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let avail = vals.volumeAvailableCapacityForImportantUsage {
            return avail > requiredBytes
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: directory.path),
           let free = attrs[.systemFreeSize] as? Int64 {
            return free > requiredBytes
        }
        return true
    }

    private func resolutionTierLabel(width: Int, height: Int) -> String {
        let longEdge = max(width, height)
        let pixels = width * height
        if longEdge >= 7000 || pixels >= 24_000_000 { return "8K (\(width)×\(height))" }
        if longEdge >= 4800 || pixels >= 11_000_000 { return "5K/6K (\(width)×\(height))" }
        if longEdge >= 3200 || pixels >= 6_000_000 { return "4K (\(width)×\(height))" }
        if longEdge >= 2300 || pixels >= 3_000_000 { return "1440p (\(width)×\(height))" }
        if longEdge >= 1700 || pixels >= 1_500_000 { return "1080p (\(width)×\(height))" }
        if longEdge >= 1150 || pixels >= 750_000 { return "720p (\(width)×\(height))" }
        return "SD (\(width)×\(height))"
    }

    private func processVideoJob(at idx: Int, settings: BatchSettingsSnapshot) async {
        guard let hb = hbPath else {
            setJobState(at: idx, to: .error)
            allJobs[idx].status = "HandBrakeCLI not found"
            markUIDirty()
            return
        }
        let inputURL = allJobs[idx].inputURL
        let rootFolderURL = allJobs[idx].rootFolderURL
        let origBytes = allJobs[idx].origBytes
        let selectedMode = settings.videoMode
        let outDirBase = settings.customOutputDir
        let activeLowSpace = settings.lowSpaceMode
        let activeSkipSloMo = settings.skipSloMoAndCinematic
        let outURL = pathAllocator.reserve(for: inputURL, customOutputDir: outDirBase, outExt: "mp4")
        let outDir = outURL.deletingLastPathComponent()
        let tempURL = outDir.appendingPathComponent(".\(outURL.deletingPathExtension().lastPathComponent).shrunk_tmp_\(UUID().uuidString.prefix(6)).mp4")

        setJobState(at: idx, to: .running)
        allJobs[idx].outputURL = outURL

        let neededBytes = Int64(Double(origBytes) * 1.15) + 500_000_000
        guard hasEnoughDiskSpace(for: outDir, requiredBytes: neededBytes) else {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            setJobState(at: idx, to: .queued)
            allJobs[idx].status = "已暫停（等待空間）"
            allJobs[idx].progress = 0
            markUIDirty()
            triggerLowDiskSpacePause(isLowSpaceActive: activeLowSpace)
            return
        }

        allJobs[idx].status = "Scanning video…"
        allJobs[idx].progress = 0.05
        markUIDirty()

        let scan = await scanVideo(inputURL, origBytes: origBytes, hb: hb)
        if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            setJobState(at: idx, to: .queued)
            allJobs[idx].status = "已暫停（等待繼續）"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }
        guard scan.width > 0 && scan.height > 0 else {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "error", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .error)
            allJobs[idx].status = "Unsupported or unreadable video"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }

        let resLabel = resolutionTierLabel(width: scan.width, height: scan.height)
        let fpsText = scan.fps > 0 ? String(format: scan.fps.truncatingRemainder(dividingBy: 1) == 0 ? "%.0ffps" : "%.2ffps", scan.fps) : ""
        let mbpsText = scan.mbps > 0 ? String(format: "%.1f Mbps", scan.mbps) : ""
        let interlaceTag = scan.isInterlaced ? "Interlaced→Decomb" : ""
        allJobs[idx].detectedSummary = [resLabel, fpsText, scan.codec, scan.hdrLabel, mbpsText, interlaceTag, scan.audioSummary]
            .filter { !$0.isEmpty }.joined(separator: " · ")

        if activeSkipSloMo && (scan.fps >= 100.0 || scan.isCinematic) {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .skipped)
            allJobs[idx].progress = 1.0
            allJobs[idx].status = scan.isCinematic ? "Skipped (Cinematic mode)" : String(format: "Skipped (Slo-Mo %.0ffps)", scan.fps)
            markUIDirty()
            return
        }

        // Default skip formats whose metadata/attachments cannot be reliably preserved (no mid-batch prompt)
        if scan.isDolbyVision || scan.isHDR10PlusBestEffort || scan.hasAttachments {
            let reason: String
            if scan.isDolbyVision { reason = "Skipped (Dolby Vision)" }
            else if scan.isHDR10PlusBestEffort { reason = "Skipped (HDR10+ best-effort)" }
            else { reason = "Skipped (attachments/fonts)" }
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .skipped)
            allJobs[idx].progress = 1.0
            allJobs[idx].status = reason
            markUIDirty()
            return
        }

        let pixels = Double(max(1, scan.width * scan.height))
        let effFps = scan.fps > 0 ? scan.fps : 30.0
        let bpp = (scan.mbps * 1_000_000.0) / (pixels * effFps)

        let isModernCodec = (scan.codec == "HEVC" || scan.codec == "AV1" || scan.codec == "VP9")
        if isModernCodec && scan.mbps > 0 && bpp < 0.045 {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .skipped)
            allJobs[idx].progress = 1.0
            allJobs[idx].status = "Skipped (already tightly compressed)"
            markUIDirty()
            return
        }

        let isHighBitrateSource = bpp >= 0.18 && !scan.isHDR
        let want10Bit = scan.isHDR || scan.is10BitOrHigher
        let useHardware = selectedMode == .hardware && (want10Bit ? supportsVTH265_10Bit : supportsVTH265)

        let enc: String
        let presetArgs: [String]
        let qVal: Int
        if useHardware {
            enc = want10Bit ? "vt_h265_10bit" : "vt_h265"
            presetArgs = ["--encoder-preset", "quality", "--encoder-profile", "auto"]
            let baseQ: Int
            if pixels >= 6_000_000 { baseQ = 58 }
            else if pixels >= 3_000_000 { baseQ = 57 }
            else if pixels >= 1_500_000 { baseQ = 56 }
            else if pixels >= 750_000 { baseQ = 55 }
            else { baseQ = 54 }
            qVal = isHighBitrateSource ? min(62, baseQ + 2) : baseQ
            allJobs[idx].chosenPreset = "\(enc) q=\(qVal)"
        } else {
            enc = want10Bit ? "x265_10bit" : "x265"
            presetArgs = ["--encoder-preset", "medium", "--encoder-profile", "auto"]
            let baseRF: Int
            if pixels >= 6_000_000 { baseRF = 21 }
            else if pixels >= 3_000_000 { baseRF = 21 }
            else if pixels >= 1_500_000 { baseRF = 22 }
            else if pixels >= 750_000 { baseRF = 22 }
            else { baseRF = 21 }
            qVal = isHighBitrateSource ? max(19, baseRF - 1) : baseRF
            allJobs[idx].chosenPreset = "\(enc) RF=\(qVal)"
        }

        let audioArgs: [String] = scan.audioTrackCount > 0
            ? ["--all-audio", "-E", "copy", "--audio-copy-mask", "aac,ac3,eac3,mp3", "--audio-fallback", "ca_aac", "--keep-aname"]
            : ["--audio", "none"]

        var extraArgs: [String] = ["--markers"]
        if !scan.textSubtitleTracks.isEmpty {
            extraArgs += ["--subtitle", scan.textSubtitleTracks.map(String.init).joined(separator: ",")]
        }
        if scan.isInterlaced {
            extraArgs += ["--comb-detect", "--decomb"]
        }

        allJobs[idx].status = "Encoding…"
        allJobs[idx].progress = 0.08
        markUIDirty()

        ActiveProcessTracker.shared.registerTempFile(tempURL, slot: "video")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            ActiveProcessTracker.shared.unregisterTempFile(tempURL, slot: "video")
        }

        let args = [
            "-i", inputURL.path,
            "-o", tempURL.path,
            "-f", "av_mp4", "--optimize",
            "-e", enc,
        ] + presetArgs + [
            "-q", String(qVal),
            "--crop-mode", "none",
            "--auto-anamorphic",
            "--vfr",
        ] + audioArgs + extraArgs

        let exitCode = await runHandBrake(hb: hb, args: args, tempFile: tempURL) { [weak self] pct in
            Task { @MainActor in
                guard let self, idx < self.allJobs.count, !self.cancelBatchRequested else { return }
                self.allJobs[idx].progress = max(0.08, min(0.97, pct / 100.0))
                self.allJobs[idx].status = String(format: "Encoding… %.0f%%", pct)
                self.markUIDirty()
            }
        }

        if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            setJobState(at: idx, to: .queued)
            allJobs[idx].status = "已暫停（等待繼續）"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }

        guard exitCode == 0, FileManager.default.fileExists(atPath: tempURL.path) else {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "error", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .error)
            allJobs[idx].status = "Failed (exit \(exitCode))"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }

        allJobs[idx].status = "Verifying…"
        allJobs[idx].progress = 0.98
        markUIDirty()

        let newBytes = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? 0
        let verify = await scanVideo(tempURL, origBytes: newBytes, hb: hb)
        if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            setJobState(at: idx, to: .queued)
            allJobs[idx].status = "已暫停（等待繼續）"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }
        let resOK = (verify.width == scan.width && verify.height == scan.height)
        let durOK = (scan.durSec == 0) || (abs(verify.durSec - scan.durSec) <= 2.5)
        guard resOK && durOK else {
            try? FileManager.default.removeItem(at: tempURL)
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "error", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .error)
            allJobs[idx].status = resOK ? "Failed (truncated output)" : "Failed (resolution mismatch)"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }

        allJobs[idx].newBytes = newBytes
        allJobs[idx].progress = 1.0

        let savedPct = origBytes > 0 ? Double(origBytes - newBytes) / Double(origBytes) * 100.0 : 0.0
        if savedPct < kMinShrinkPercent {
            try? FileManager.default.removeItem(at: tempURL)
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = moveAndRecordIfNotCancelled(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: outDirBase)
            setJobState(at: idx, to: .skipped)
            allJobs[idx].status = String(format: "Skipped (only %.1f%% saved)", savedPct)
        } else {
            do {
                try FileManager.default.moveItem(at: tempURL, to: outURL)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                pathAllocator.release(outURL)
                allJobs[idx].outputURL = nil
                setJobState(at: idx, to: .error)
                allJobs[idx].status = "Failed moving final file"
                markUIDirty()
                return
            }
            preserveFileTimestamps(from: inputURL, to: outURL)
            SourceInfoXattr.write(origURL: inputURL, origBytes: origBytes, to: outURL)
            if activeLowSpace {
                // Full AVFoundation decode verification (video + ALL audio tracks) BEFORE trashing original
                allJobs[idx].status = "Full decode verifying…"
                allJobs[idx].progress = 0.99
                markUIDirty()
                let decodeErr = await Self.verifyVideoFullDecodeAVFoundation(
                    url: outURL,
                    expectAudioTrackCount: scan.audioTrackCount,
                    expectedDuration: scan.durSec,
                    isCancelled: { ActiveProcessTracker.shared.isCancelled }
                )
                if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled {
                    setJobState(at: idx, to: .done)
                    allJobs[idx].status = "Done (orig kept — paused)"
                    markUIDirty()
                    return
                }
                if let err = decodeErr {
                    // Keep original untouched on verification failure!
                    setJobState(at: idx, to: .error)
                    allJobs[idx].status = "Verify failed (orig kept): \(err)"
                    allJobs[idx].progress = 0
                    markUIDirty()
                    return
                }
                setJobState(at: idx, to: .done)
                if FileManager.default.fileExists(atPath: outURL.path) {
                    let res = removeOriginalForLowSpace(inputURL)
                    switch res {
                    case .trashed:
                        allJobs[idx].status = "Done (orig trashed)"
                    case .failedToTrash:
                        allJobs[idx].status = "Done (orig kept)"
                    }
                    recordLowSpaceDeletionResult(res)
                } else {
                    allJobs[idx].status = "Done"
                }
            } else {
                setJobState(at: idx, to: .done)
                allJobs[idx].status = "Done"
            }
        }
        markUIDirty()
    }

    /// Full-speed AVFoundation decode verifier (NO display, NO playback, NO ffmpeg).
    /// Must pass decoded outputSettings (`kCVPixelBufferPixelFormatTypeKey` / `kAudioFormatLinearPCM`), never `nil`.
    /// Checks every audio track when `expectAudioTrackCount > 0`, runs inside `autoreleasepool`, and checks `isCancelled` every ~30 frames.
    /// Returns `nil` if valid, or a short failure reason.
    nonisolated static func verifyVideoFullDecodeAVFoundation(
        url: URL,
        expectAudioTrackCount: Int,
        expectedDuration: Double,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            do {
                let asset = AVURLAsset(url: url)
                let durCM = try await asset.load(.duration)
                let actualDur = CMTimeGetSeconds(durCM)
                guard actualDur.isFinite && actualDur > 0 else {
                    return "Invalid duration"
                }
                if expectedDuration > 0 {
                    let tol = max(2.5, expectedDuration * 0.05)
                    if abs(actualDur - expectedDuration) > tol {
                        return "Duration mismatch"
                    }
                }

                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                guard !videoTracks.isEmpty else {
                    return "No video track"
                }
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                if expectAudioTrackCount > 0 && audioTracks.count < expectAudioTrackCount {
                    return "Missing audio track (\(audioTracks.count)/\(expectAudioTrackCount))"
                }

                let reader = try AVAssetReader(asset: asset)

                // Decoded video output (NOT nil!)
                let videoSettings: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                var videoOutputs: [AVAssetReaderTrackOutput] = []
                for vt in videoTracks {
                    let vo = AVAssetReaderTrackOutput(track: vt, outputSettings: videoSettings)
                    vo.alwaysCopiesSampleData = false
                    guard reader.canAdd(vo) else { return "Cannot add video reader output" }
                    reader.add(vo)
                    videoOutputs.append(vo)
                }

                // Decoded audio outputs for ALL audio tracks (NOT nil!)
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM
                ]
                var audioOutputs: [AVAssetReaderTrackOutput] = []
                for at in audioTracks {
                    let ao = AVAssetReaderTrackOutput(track: at, outputSettings: audioSettings)
                    ao.alwaysCopiesSampleData = false
                    guard reader.canAdd(ao) else { return "Cannot add audio reader output" }
                    reader.add(ao)
                    audioOutputs.append(ao)
                }

                guard reader.startReading() else {
                    return "Reader failed to start"
                }

                // Decode every video track to EOF with autoreleasepool & pause check every ~30 frames
                var videoFramesRead = 0
                for vo in videoOutputs {
                    var trackFrames = 0
                    while true {
                        if trackFrames % 30 == 0 && isCancelled() {
                            reader.cancelReading()
                            return "Cancelled"
                        }
                        var gotSample = false
                        autoreleasepool {
                            if vo.copyNextSampleBuffer() != nil {
                                gotSample = true
                            }
                        }
                        if !gotSample { break }
                        trackFrames += 1
                        videoFramesRead += 1
                    }
                    if trackFrames == 0 {
                        reader.cancelReading()
                        return "0 decoded video frames"
                    }
                }

                // Decode every audio track to EOF
                for (i, ao) in audioOutputs.enumerated() {
                    var trackBuffers = 0
                    while true {
                        if trackBuffers % 30 == 0 && isCancelled() {
                            reader.cancelReading()
                            return "Cancelled"
                        }
                        var gotSample = false
                        autoreleasepool {
                            if ao.copyNextSampleBuffer() != nil {
                                gotSample = true
                            }
                        }
                        if !gotSample { break }
                        trackBuffers += 1
                    }
                    if expectAudioTrackCount > 0 && trackBuffers == 0 {
                        reader.cancelReading()
                        return "Audio track \(i + 1) undecodable"
                    }
                }

                if reader.status != .completed {
                    return reader.error?.localizedDescription ?? "Incomplete decode (\(reader.status.rawValue))"
                }
                if videoFramesRead == 0 {
                    return "No decoded video frames"
                }
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
    }

    private func runHandBrake(hb: String, args: [String], tempFile: URL, onProgress: @escaping @Sendable (Double) -> Void) async -> Int32 {
        await Task.detached(priority: .userInitiated) {
            // Re-verify Developer ID signature immediately before launching HandBrakeCLI (TOCTOU protection)
            guard Self.isOfficialHandBrakeBinary(at: hb, teamID: Self.handBrakeTeamID) else {
                return -2
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: hb)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            let handle = pipe.fileHandleForReading
            handle.readabilityHandler = { fh in
                let data = fh.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                if let r = chunk.range(of: #"(\d+\.\d+)\s*%"#, options: .regularExpression) {
                    let numStr = String(chunk[r]).replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
                    if let pct = Double(numStr) {
                        onProgress(pct)
                    }
                }
            }
            ActiveProcessTracker.shared.registerVideoProcess(p, tempFile: tempFile)
            defer {
                handle.readabilityHandler = nil
                try? handle.close()
                ActiveProcessTracker.shared.clearVideoProcess()
            }
            do {
                try p.run()
                p.waitUntilExit()
            } catch {
                return -1
            }
            return p.terminationStatus
        }.value
    }
}

// MARK: - Apple Fluid Design Components & Styles

struct FluidPrimaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 19)
            .padding(.vertical, 10)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.72, blue: 0.65),
                        Color(red: 0.10, green: 0.54, blue: 0.90)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .brightness(isHovering ? 0.05 : 0)
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
            )
            .shadow(color: Color(red: 0.08, green: 0.60, blue: 0.78).opacity(isHovering ? 0.35 : 0.22), radius: isHovering ? 10 : 6, y: 3)
            .opacity(isEnabled ? 1.0 : 0.45)
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? 0.96 : 1.0))
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.10), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.15), value: isHovering)
            .onHover { isHovering = $0 }
    }
}

struct FluidGlassButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var prominentTint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        let baseFill: Color = {
            if let tint = prominentTint {
                return tint.opacity(isHovering ? 0.22 : 0.14)
            }
            if reduceTransparency {
                return Color(nsColor: .controlBackgroundColor)
            }
            return colorScheme == .dark
                ? Color.white.opacity(isHovering ? 0.14 : 0.08)
                : Color.black.opacity(isHovering ? 0.08 : 0.045)
        }()

        let borderColor: Color = {
            if let tint = prominentTint {
                return tint.opacity(0.35)
            }
            return colorScheme == .dark
                ? Color.white.opacity(isHovering ? 0.22 : 0.12)
                : Color.black.opacity(isHovering ? 0.14 : 0.08)
        }()

        return configuration.label
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(prominentTint ?? .primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7.5)
            .background(baseFill, in: Capsule())
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: 0.75))
            .opacity(isEnabled ? 1.0 : 0.45)
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? 0.96 : 1.0))
            .animation(reduceMotion ? .easeOut(duration: 0.10) : .easeOut(duration: 0.09), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: isHovering)
            .onHover { isHovering = $0 }
    }
}

struct FluidProgressBar: View {
    let value: Double
    var tintColors: [Color] = [
        Color(red: 0.10, green: 0.76, blue: 0.66),
        Color(red: 0.14, green: 0.56, blue: 0.94)
    ]
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: tintColors, startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, geo.size.width * CGFloat(min(1.0, max(0.0, value)))))
                    .animation(.spring(response: 0.35, dampingFraction: 1.0), value: value)
            }
        }
        .frame(height: height)
    }
}

struct JobRowCard: View {
    let job: MediaJob
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isHovering = false

    private var statusColor: Color {
        switch job.state {
        case .done: return Color(red: 0.12, green: 0.72, blue: 0.45)
        case .skipped: return Color(red: 0.90, green: 0.56, blue: 0.12)
        case .error: return Color(red: 0.90, green: 0.28, blue: 0.26)
        case .running: return Color(red: 0.14, green: 0.56, blue: 0.94)
        case .queued: return .secondary
        }
    }

    private var mediaBadgeColor: Color {
        job.isPhoto
            ? Color(red: 0.14, green: 0.58, blue: 0.92)
            : Color(red: 0.52, green: 0.38, blue: 0.92)
    }

    private var revealURL: URL? {
        if let out = job.outputURL, job.state == .done { return out }
        return job.movedToURL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                // Media Type Icon Badge
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(mediaBadgeColor.opacity(colorScheme == .dark ? 0.20 : 0.12))
                        .frame(width: 32, height: 32)
                    Image(systemName: job.isPhoto ? "photo.fill" : "film.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(mediaBadgeColor)
                }

                // Filename & Folder Breadcrumb
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.inputURL.lastPathComponent)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 5) {
                        Text(job.outputURL != nil && job.state == .done
                             ? "\(job.inputURL.deletingLastPathComponent().lastPathComponent) → \(job.outputURL!.lastPathComponent)"
                             : job.inputURL.deletingLastPathComponent().lastPathComponent)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if !job.chosenPreset.isEmpty {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                            Text(job.chosenPreset)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 8)

                // Right-side Metrics, Reveal & Status Capsule
                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 6) {
                        if let target = revealURL {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([target])
                            } label: {
                                Image(systemName: "magnifyingglass.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("在 Finder 中顯示")
                            .opacity(isHovering ? 1.0 : 0.65)
                        }

                        Text(job.status)
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(statusColor.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
                    }

                    if !job.savedText.isEmpty {
                        Text(job.savedText)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(job.state == .skipped ? Color(red: 0.88, green: 0.55, blue: 0.12) : Color(red: 0.12, green: 0.70, blue: 0.44))
                    } else if job.detectedSummary != "Queued" {
                        Text(job.detectedSummary)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            if job.detectedSummary != "Queued" && !job.savedText.isEmpty {
                Text(job.detectedSummary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 42)
            }

            if job.state == .running && !job.isPhoto && job.progress > 0 && job.progress < 1 {
                FluidProgressBar(value: job.progress, height: 4)
                    .padding(.leading, 42)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    reduceTransparency
                        ? Color(nsColor: .controlBackgroundColor)
                        : (colorScheme == .dark
                           ? Color.white.opacity(isHovering ? 0.08 : 0.045)
                           : Color.white.opacity(isHovering ? 0.92 : 0.72))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark
                        ? Color.white.opacity(isHovering ? 0.16 : 0.07)
                        : Color.black.opacity(isHovering ? 0.10 : 0.05),
                    lineWidth: 0.75
                )
        )
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Main Interface (Apple Fluid Redesign)

struct ContentView: View {
    @StateObject private var vm = ShrinkViewModel()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var showManual = false
    @State private var showAdvancedOptions = false
    @Namespace private var filterPillNS
    private let dropLock = NSLock()

    private var manualURL: URL? {
        Bundle.main.url(forResource: "readme", withExtension: "txt")
    }

    private var manualText: String {
        if let url = manualURL, let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return "找不到內建說明檔案 readme.txt。"
    }

    private var fluidSpring: Animation {
        reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.36, dampingFraction: 1.0)
    }

    private var momentumSpring: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.30, dampingFraction: 0.82)
    }

    private func filterTitle(_ f: JobFilter) -> String {
        switch f {
        case .activeAndRecent: return "進行中與最近"
        case .shrunk: return "已壓縮"
        case .skipped: return "已跳過"
        case .errors: return "錯誤"
        }
    }

    private func filterCount(_ f: JobFilter) -> Int? {
        switch f {
        case .activeAndRecent: return nil
        case .shrunk: return vm.shrunkCount > 0 ? vm.shrunkCount : nil
        case .skipped: return vm.skippedCount > 0 ? vm.skippedCount : nil
        case .errors: return vm.errorCount > 0 ? vm.errorCount : nil
        }
    }

    private var surfaceMaterialBackground: some View {
        Group {
            if reduceTransparency {
                Color(nsColor: .controlBackgroundColor)
            } else {
                Rectangle().fill(.regularMaterial)
            }
        }
    }

    var body: some View {
        ZStack {
            // Ambient Apple-crafted backdrop (subtle mint-teal / sky-blue glow matching app icon)
            ambientBackdrop

            VStack(spacing: 0) {
                // 1. Top Unified Header (floats cleanly with macOS traffic lights)
                topHeaderBar
                    .padding(.top, 10)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)

                // 2. HandBrakeCLI Auto-Setup Banner (only shown if missing)
                if !vm.handBrakeAvailable || vm.isInstallingEngine {
                    engineBanner
                        .padding(.horizontal, 20)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // 3. Sleek Translucent Settings Ribbon
                settingsRibbon
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)

                // 4. Main Workspace: Morphs smoothly between Hero Drop Canvas and Active Queue
                if vm.totalJobsCount == 0 {
                    heroDropCanvas
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1.0 : 0.98)))
                } else {
                    VStack(spacing: 12) {
                        compactDropStrip
                        metricsDashboardCard
                        filterBar
                        queueScrollView
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // 5. Floating Translucent Bottom Dock
                bottomActionDock
            }
            .animation(fluidSpring, value: vm.totalJobsCount == 0)
            .animation(fluidSpring, value: vm.handBrakeAvailable)
        }
        .frame(minWidth: 960, minHeight: 620)
        .onChange(of: vm.isTargeted) { _, targeted in
            if targeted {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
        .onChange(of: vm.isProcessing) { oldVal, newVal in
            if oldVal && !newVal && vm.shrunkCount > 0 {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
        }
        .sheet(isPresented: $showManual) {
            manualSheet
        }
        .alert("請手動清空垃圾桶", isPresented: $vm.showEmptyTrashReminder) {
            Button("我知道了", role: .cancel) {}
        } message: {
            Text("Low Space 模式本工作階段已將 \(vm.emptyTrashReminderCount) 個壓縮完成的原檔移至垃圾桶。請手動清空垃圾桶以釋放磁碟空間（SmartShrink 不會永久刪除檔案，亦不會存取或清空垃圾桶）。")
        }
        .alert(vm.lowDiskAlertTitle, isPresented: $vm.showLowDiskAlert) {
            Button("我知道了", role: .cancel) {}
        } message: {
            Text(vm.lowDiskAlertMessage)
        }
        .alert("復原結果", isPresented: $vm.showUndoSummaryAlert) {
            Button("確定", role: .cancel) {}
        } message: {
            Text(vm.undoSummaryMessage)
        }
    }

    // MARK: - Ambient Backdrop

    private var ambientBackdrop: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency {
                RadialGradient(
                    colors: [
                        Color(red: 0.10, green: 0.78, blue: 0.68).opacity(colorScheme == .dark ? 0.14 : 0.12),
                        Color.clear
                    ],
                    center: .topLeading,
                    startRadius: 20,
                    endRadius: 420
                )
                RadialGradient(
                    colors: [
                        Color(red: 0.14, green: 0.56, blue: 0.94).opacity(colorScheme == .dark ? 0.12 : 0.10),
                        Color.clear
                    ],
                    center: .bottomTrailing,
                    startRadius: 20,
                    endRadius: 440
                )
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 12) {
            // App Identity Medallion
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.12, green: 0.78, blue: 0.68),
                                Color(red: 0.14, green: 0.54, blue: 0.92)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 34, height: 34)
                    .shadow(color: Color(red: 0.10, green: 0.60, blue: 0.78).opacity(0.28), radius: 6, y: 2)
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 7) {
                    Text("SmartShrink")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .tracking(-0.4)
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Text("Apple Silicon 離線照片與影片智慧壓縮 • HEIC→JPG 不保留 Depth/HDR Gain Map")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if vm.totalSavedBytes > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                    Text("已省下 \(formatBytes(vm.totalSavedBytes))")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(Color(red: 0.10, green: 0.68, blue: 0.44))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Color(red: 0.10, green: 0.72, blue: 0.46).opacity(colorScheme == .dark ? 0.20 : 0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(Color(red: 0.10, green: 0.72, blue: 0.46).opacity(0.28), lineWidth: 0.75))
                .transition(.scale(scale: reduceMotion ? 1.0 : 0.92).combined(with: .opacity))
            }

            Button {
                showManual = true
            } label: {
                Label("使用說明", systemImage: "book.closed")
            }
            .buttonStyle(FluidGlassButtonStyle())
        }
        .padding(.top, 16) // Clears hidden title bar traffic lights comfortably
    }

    // MARK: - Engine Setup Banner

    private var engineBanner: some View {
        HStack(spacing: 12) {
            if vm.isInstallingEngine {
                ProgressView().controlSize(.small)
                Text(vm.installStatus.isEmpty ? "正在下載官方 HandBrakeCLI…" : vm.installStatus)
                    .font(.system(size: 12.5, weight: .medium))
            } else {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.unverifiedHBPathFound != nil
                         ? "偵測到未經官方簽章的 HandBrakeCLI（已忽略），請下載官方簽章版"
                         : "尚未安裝官方簽章影片引擎 (HandBrakeCLI) — 照片已可直接使用")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(vm.installError ?? (vm.unverifiedHBPathFound != nil
                         ? "已忽略：\(vm.unverifiedHBPathFound!)（如 Homebrew ad-hoc 版）。點擊下載並驗證官方 Developer ID 版本。"
                         : "點擊自動下載並驗證官方 Developer ID 簽章的 HandBrakeCLI（Team 5X9DE89KYV）"))
                        .font(.system(size: 11))
                        .foregroundStyle(vm.installError != nil ? .red : .secondary)
                }
                Spacer()
                Button("Download Video Engine") {
                    Task { _ = await vm.installHandBrakeCLI() }
                }
                .buttonStyle(FluidPrimaryButtonStyle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75))
    }

    // MARK: - Translucent Settings Ribbon

    private var settingsRibbon: some View {
        let settingsLocked = vm.isBatchSettingsLocked
        return HStack(spacing: 12) {
            // Photo Format Picker
            HStack(spacing: 5) {
                Image(systemName: "photo")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.14, green: 0.58, blue: 0.92))
                Picker("Photo Format", selection: $vm.photoFormat) {
                    ForEach(PhotoOutputFormat.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.large)
                .frame(width: 185)
            }
            .disabled(settingsLocked)

            Divider().frame(height: 18)

            // Video Encoder Picker
            HStack(spacing: 5) {
                Image(systemName: "film")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.52, green: 0.38, blue: 0.92))
                Picker("Video Encoder", selection: $vm.videoMode) {
                    ForEach(VideoEncodeMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.large)
                .frame(width: 255)
            }
            .disabled(settingsLocked)

            Spacer()

            // Low Space Mode Toggle (main screen, ALWAYS defaults OFF on every launch; locked while queue non-empty)
            Button {
                withAnimation(fluidSpring) {
                    vm.lowSpaceMode.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: vm.lowSpaceMode ? "trash.fill" : "internaldrive")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Low Space")
                        .font(.system(size: 13.5, weight: .semibold))
                }
            }
            .buttonStyle(FluidGlassButtonStyle(prominentTint: vm.lowSpaceMode ? .red : nil))
            .disabled(settingsLocked)
            .help("開啟後，每個檔案壓縮並驗證成功會將原檔移至 macOS 垃圾桶，不會永久刪除（每次重新開啟 App 都會自動回到一般模式）")

            // Output Folder Selector
            if vm.customOutputDir != nil {
                Button("重設") {
                    vm.resetToSameFolder()
                }
                .buttonStyle(FluidGlassButtonStyle())
                .disabled(settingsLocked)
            }

            Button {
                vm.chooseOutputFolder()
            } label: {
                Label(
                    vm.customOutputDir == nil ? "輸出：原位旁" : "輸出：\(vm.customOutputDir!.lastPathComponent)",
                    systemImage: "folder"
                )
            }
            .buttonStyle(FluidGlassButtonStyle())
            .disabled(settingsLocked)

            // Advanced Options Popover
            Button {
                showAdvancedOptions.toggle()
            } label: {
                Label("選項", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(FluidGlassButtonStyle(prominentTint: showAdvancedOptions ? .accentColor : nil))
            .disabled(settingsLocked)
            .popover(isPresented: $showAdvancedOptions, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("壓縮選項")
                        .font(.system(size: 13, weight: .semibold))

                    Toggle(isOn: $vm.skipSloMoAndCinematic) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("跳過慢動作與電影級影片")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("保留 >100fps 慢動作與 iPhone 電影級景深")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(16)
                .frame(width: 300)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(surfaceMaterialBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.75),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.05), radius: 10, y: 3)
    }

    // MARK: - Hero Drop Canvas (Empty State)

    private var heroDropCanvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(
                    reduceTransparency
                        ? Color(nsColor: .controlBackgroundColor)
                        : (vm.isTargeted
                           ? Color(red: 0.10, green: 0.72, blue: 0.68).opacity(colorScheme == .dark ? 0.16 : 0.11)
                           : (colorScheme == .dark ? Color.white.opacity(0.035) : Color.white.opacity(0.58)))
                )

            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    vm.isTargeted
                        ? Color(red: 0.10, green: 0.74, blue: 0.66)
                        : (colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)),
                    style: StrokeStyle(lineWidth: vm.isTargeted ? 2.2 : 1.2, dash: vm.isTargeted ? [] : [8, 6])
                )

            VStack(spacing: 16) {
                if vm.isScanningFolders {
                    ProgressView()
                        .controlSize(.large)
                    Text(vm.scanProgressText.isEmpty ? "正在掃描資料夾…" : vm.scanProgressText)
                        .font(.system(size: 16, weight: .semibold))
                        .monospacedDigit()
                } else {
                    // Floating Icon Medallion (lifts toward cursor on drag-over — Principle 8)
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.12, green: 0.78, blue: 0.68).opacity(vm.isTargeted ? 0.30 : 0.16),
                                        Color(red: 0.14, green: 0.54, blue: 0.92).opacity(vm.isTargeted ? 0.30 : 0.16)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 78, height: 78)

                        Image(systemName: vm.isTargeted ? "arrow.down.circle.fill" : "photo.stack.fill")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.08, green: 0.72, blue: 0.65),
                                        Color(red: 0.12, green: 0.54, blue: 0.92)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .offset(y: (vm.isTargeted && !reduceMotion) ? -4 : 0)
                    }
                    .scaleEffect((vm.isTargeted && !reduceMotion) ? 1.08 : 1.0)
                    .animation(momentumSpring, value: vm.isTargeted)

                    VStack(spacing: 6) {
                        Text(vm.isTargeted ? "放開以開始智慧壓縮" : "拖曳照片、影片或資料夾至此")
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .tracking(-0.3)

                        Text("支援超過 10,000 個混合檔案 • 跳過歸入 untouched/ • 錯誤歸入 error/ • 自動移除 Live Photo .mov")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Button {
                        vm.chooseFiles()
                    } label: {
                        Label("選擇檔案或資料夾…", systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(FluidPrimaryButtonStyle())

                    // Clean Format Chips
                    HStack(spacing: 6) {
                        ForEach(["HEIC", "JPG", "PNG", "TIFF", "MP4", "MOV", "MKV"], id: \.self) { fmt in
                            Text(fmt)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .tracking(0.4)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.055), in: Capsule())
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scaleEffect((vm.isTargeted && !reduceMotion) ? 1.008 : 1.0)
        .animation(momentumSpring, value: vm.isTargeted)
        .onDrop(of: [.fileURL], isTargeted: $vm.isTargeted, perform: handleDrop)
    }

    // MARK: - Compact Drop Strip (Active State)

    private var compactDropStrip: some View {
        HStack(spacing: 10) {
            if vm.isScanningFolders {
                ProgressView().controlSize(.small)
                Text(vm.scanProgressText.isEmpty ? "正在掃描資料夾…" : vm.scanProgressText)
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
            } else {
                Image(systemName: vm.isTargeted ? "arrow.down.circle.fill" : "plus.rectangle.on.folder")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(vm.isTargeted ? Color(red: 0.10, green: 0.72, blue: 0.65) : .secondary)
                Text(vm.isTargeted ? "放開以加入目前佇列" : "可繼續拖曳更多照片、影片或資料夾至此")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(vm.isTargeted ? .primary : .secondary)
            }
            Spacer()
            Button {
                vm.chooseFiles()
            } label: {
                Label("加入檔案…", systemImage: "plus")
            }
            .buttonStyle(FluidGlassButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    vm.isTargeted
                        ? Color(red: 0.10, green: 0.72, blue: 0.66).opacity(0.14)
                        : (colorScheme == .dark ? Color.white.opacity(0.04) : Color.white.opacity(0.55))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    vm.isTargeted ? Color(red: 0.10, green: 0.72, blue: 0.66) : Color.primary.opacity(0.10),
                    style: StrokeStyle(lineWidth: vm.isTargeted ? 1.6 : 1, dash: vm.isTargeted ? [] : [6, 5])
                )
        )
        .animation(momentumSpring, value: vm.isTargeted)
        .onDrop(of: [.fileURL], isTargeted: $vm.isTargeted, perform: handleDrop)
    }

    // MARK: - Live Metrics Hero Card

    private var metricsDashboardCard: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("已節省空間")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(vm.totalSavedBytes > 0 ? formatBytes(vm.totalSavedBytes) : "0 KB")
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .tracking(-0.5)
                        .monospacedDigit()
                        .foregroundStyle(
                            vm.totalSavedBytes > 0
                                ? AnyShapeStyle(LinearGradient(
                                    colors: [Color(red: 0.08, green: 0.72, blue: 0.46), Color(red: 0.10, green: 0.64, blue: 0.74)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                  ))
                                : AnyShapeStyle(Color.secondary)
                        )
                }

                Divider().frame(height: 32)

                VStack(alignment: .leading, spacing: 3) {
                    Text("整體進度")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text("\(vm.completedCount) / \(vm.totalJobsCount)")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text(String(format: "(%.0f%%)", vm.overallProgress * 100))
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                // Compact Status Metric Pills
                HStack(spacing: 8) {
                    statPill(title: "已壓縮", count: vm.shrunkCount, color: Color(red: 0.12, green: 0.72, blue: 0.45))
                    statPill(title: "已跳過", count: vm.skippedCount, color: Color(red: 0.90, green: 0.56, blue: 0.12))
                    if vm.errorCount > 0 {
                        statPill(title: "錯誤", count: vm.errorCount, color: Color(red: 0.90, green: 0.28, blue: 0.26))
                    }
                }
            }

            if vm.isProcessing || vm.completedCount < vm.totalJobsCount {
                FluidProgressBar(value: vm.overallProgress, height: 6)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(surfaceMaterialBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.75),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.18 : 0.04), radius: 8, y: 2)
    }

    private func statPill(title: String, count: Int, color: Color) -> some View {
        VStack(spacing: 1) {
            Text("\(count)")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(color.opacity(colorScheme == .dark ? 0.14 : 0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Sliding Filter Bar (matchedGeometryEffect)

    private var filterBar: some View {
        HStack(spacing: 4) {
            ForEach(JobFilter.allCases) { tab in
                let isSelected = (vm.filter == tab)
                Button {
                    withAnimation(fluidSpring) {
                        vm.filter = tab
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(filterTitle(tab))
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                        if let c = filterCount(tab) {
                            Text("\(c)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    (isSelected ? Color.primary.opacity(0.10) : Color.primary.opacity(0.06)),
                                    in: Capsule()
                                )
                        }
                    }
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7.5)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.white)
                                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.07), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "activeFilterPill", in: filterPillNS)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(3)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.045), in: Capsule())
    }

    // MARK: - Virtualized Card Queue

    private var queueScrollView: some View {
        ScrollView {
            LazyVStack(spacing: 7) {
                ForEach(vm.visibleJobs) { job in
                    JobRowCard(job: job)
                }

                if vm.totalMatchingFilter > vm.visibleJobs.count {
                    Button {
                        vm.showMoreRows()
                    } label: {
                        Text("目前顯示 \(vm.visibleJobs.count) / \(vm.totalMatchingFilter) 筆 — 載入更多 500 筆")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                    }
                    .buttonStyle(FluidGlassButtonStyle())
                    .padding(.vertical, 8)
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - Translucent Bottom Action Dock

    private var bottomActionDock: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(
                        vm.isProcessing
                            ? Color(red: 0.14, green: 0.56, blue: 0.94)
                            : (vm.isPaused && vm.queuedCount > 0
                                ? Color(red: 0.90, green: 0.56, blue: 0.12)
                                : Color(red: 0.12, green: 0.72, blue: 0.45))
                    )
                    .frame(width: 7, height: 7)
                Text(
                    vm.isPaused && vm.queuedCount > 0
                        ? "已暫停 — 已保留佇列與進度（尚餘 \(vm.queuedCount) 筆，可點擊「繼續批次」恢復）"
                        : (vm.hbPath != nil
                            ? "Apple Silicon 硬體加速就緒（ImageIO + HandBrakeCLI）"
                            : "Apple Silicon 照片引擎就緒（影片引擎將於首次使用時自動下載）")
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }

            Spacer()

            if vm.isProcessing || vm.queuedCount > 0 || vm.isPaused {
                Button {
                    vm.cancelBatch()
                } label: {
                    Label(vm.isStopping ? "正在暫停…" : "停止批次", systemImage: "stop.circle.fill")
                }
                .buttonStyle(FluidGlassButtonStyle(prominentTint: .red))
                .disabled(!vm.isProcessing || vm.isStopping)

                Button {
                    vm.resumeBatch()
                } label: {
                    Label("繼續批次", systemImage: "play.circle.fill")
                }
                .buttonStyle(FluidPrimaryButtonStyle())
                .disabled(vm.isProcessing || vm.isStopping || vm.queuedCount == 0)

                if !vm.isProcessing && !vm.isStopping && vm.isPaused && vm.queuedCount > 0 {
                    Button {
                        vm.discardPausedQueue()
                    } label: {
                        Label("取消剩餘佇列", systemImage: "xmark.circle")
                    }
                    .buttonStyle(FluidGlassButtonStyle(prominentTint: .red))
                }
            }

            if !vm.isProcessing && !vm.isStopping && vm.canUndoLastMove {
                Button {
                    vm.undoLastMoves()
                } label: {
                    Label("復原上次搬移", systemImage: "arrow.uturn.backward.circle")
                }
                .buttonStyle(FluidGlassButtonStyle(prominentTint: .orange))
            }

            if !vm.isProcessing && !vm.isStopping && vm.totalJobsCount > 0 {
                if vm.unmovedShrunkCount > 0 {
                    Button {
                        vm.moveAllShrunkToReviewed()
                    } label: {
                        Label("Move Shrunk → REVIEWED", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(FluidGlassButtonStyle(prominentTint: Color(red: 0.10, green: 0.68, blue: 0.46)))
                }
                Button {
                    vm.clearFinished()
                } label: {
                    Label("清空列表", systemImage: "trash")
                }
                .buttonStyle(FluidGlassButtonStyle())
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .background(surfaceMaterialBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                .frame(height: 0.5)
        }
    }

    // MARK: - Manual Sheet

    private var manualSheet: some View {
        VStack(spacing: 14) {
            HStack {
                Label("SmartShrink 使用說明", systemImage: "book.closed.fill")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                Spacer()
                if let url = manualURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label("用文字編輯開啟", systemImage: "arrow.up.forward.square")
                    }
                    .buttonStyle(FluidGlassButtonStyle())
                }
                Button("關閉") {
                    showManual = false
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FluidPrimaryButtonStyle())
            }
            ScrollView {
                Text(manualText)
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 520)
    }

    // MARK: - Drop Handler

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var urls: [URL] = []
        let lock = dropLock
        let group = DispatchGroup()
        for prov in providers {
            group.enter()
            _ = prov.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            vm.addURLs(urls)
        }
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var powerOffObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard SingleInstanceGuard.shared.acquireLock() else {
            SingleInstanceGuard.shared.activateExistingInstance()
            NSApp.terminate(nil)
            return
        }
        ActiveProcessTracker.shared.cleanupLeftoversAndRubbish()
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { _ in
            ActiveProcessTracker.shared.cancelAll(waitForBackground: true)
            SingleInstanceGuard.shared.release()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        ActiveProcessTracker.shared.cancelAll(waitForBackground: true)
        SingleInstanceGuard.shared.release()
    }
}

@main
struct SmartShrinkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}
