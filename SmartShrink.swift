import SwiftUI
import AppKit
import ImageIO
import CoreGraphics
import CoreImage
import UniformTypeIdentifiers
import Darwin

// MARK: - Enums & Models

enum MediaKind: Sendable {
    case photo(isRAW: Bool)
    case video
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

/// Moves skipped or errored originals into `<base>/<bucket>/<relative-subdir>/<filename>` without ever overwriting.
enum FolderRouter {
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
        bucket: String, // "untouched", "error", or "REVIEWED"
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
        var dest = targetDir.appendingPathComponent(fileURL.lastPathComponent)
        var counter = 2
        while fm.fileExists(atPath: dest.path) {
            let newName = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            dest = targetDir.appendingPathComponent(newName)
            counter += 1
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

/// Tracks active HandBrakeCLI subprocess + temp files with a tiny crash-recovery journal
/// so aborted, closed, crashed, or rebooted runs never leave unfinished temp files behind.
final class ActiveProcessTracker: @unchecked Sendable {
    static let shared = ActiveProcessTracker()
    private let lock = NSLock()
    private var currentProcess: Process?
    private var activeTempFiles = Set<URL>()
    private var journaledDirs = Set<String>()
    private var cancelled = false
    private var supportDirCreated = false

    private static let supportDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SmartShrink", isDirectory: true)
    }()

    private static var journalURL: URL {
        supportDir.appendingPathComponent("active_temps.json")
    }

    private func writeJournalDirsLocked() {
        let fm = FileManager.default
        if journaledDirs.isEmpty {
            try? fm.removeItem(at: Self.journalURL)
            if let contents = try? fm.contentsOfDirectory(atPath: Self.supportDir.path), contents.isEmpty {
                try? fm.removeItem(at: Self.supportDir)
                supportDirCreated = false
            }
            return
        }
        if !supportDirCreated {
            try? fm.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
            supportDirCreated = true
        }
        let dirs = Array(journaledDirs)
        if let data = try? JSONEncoder().encode(dirs) {
            try? data.write(to: Self.journalURL, options: .atomic)
        }
    }

    /// Sweeps any unfinished `.shrunk_tmp_` files recorded before a crash/reboot and stale DMG download rubbish.
    func cleanupLeftoversAndRubbish() {
        let fm = FileManager.default
        // 1. Delete any unfinished `.shrunk_tmp_` files inside directories recorded in prior session's crash journal
        let recordedEntries: [String] = {
            lock.lock()
            defer { lock.unlock() }
            guard let data = try? Data(contentsOf: Self.journalURL),
                  let entries = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            try? fm.removeItem(at: Self.journalURL)
            if activeTempFiles.isEmpty {
                journaledDirs.removeAll()
            } else {
                writeJournalDirsLocked()
            }
            return entries
        }()

        for entry in recordedEntries {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: entry, isDirectory: &isDir) {
                if isDir.boolValue {
                    if let items = try? fm.contentsOfDirectory(atPath: entry) {
                        for name in items where name.hasPrefix(".") && name.contains(".shrunk_tmp_") {
                            let fullPath = (entry as NSString).appendingPathComponent(name)
                            try? fm.removeItem(atPath: fullPath)
                        }
                    }
                } else if (entry as NSString).lastPathComponent.contains(".shrunk_tmp_") {
                    // Backwards-compatible cleanup if an older journal recorded a direct temp file path
                    try? fm.removeItem(atPath: entry)
                }
            }
        }

        // 2. Clean stale engine download DMGs / mount dirs in per-user temporaryDirectory
        let tmpDir = fm.temporaryDirectory
        if let entries = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil, options: []) {
            for entry in entries {
                let name = entry.lastPathComponent
                if (name.hasPrefix("HandBrakeCLI-") && name.hasSuffix(".dmg")) || name.hasPrefix("hb_mount_") {
                    if name.hasPrefix("hb_mount_") {
                        let detach = Process()
                        detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                        detach.arguments = ["detach", entry.path, "-quiet", "-force"]
                        try? detach.run()
                        detach.waitUntilExit()
                    }
                    try? fm.removeItem(at: entry)
                }
            }
        }

        // 3. Remove empty SmartShrink support folder if nothing inside
        lock.lock()
        if let contents = try? fm.contentsOfDirectory(atPath: Self.supportDir.path), contents.isEmpty {
            try? fm.removeItem(at: Self.supportDir)
            supportDirCreated = false
        }
        lock.unlock()
    }

    func resetCancel() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    func registerTempFile(_ url: URL) {
        let dirPath = url.standardizedFileURL.deletingLastPathComponent().path
        lock.lock()
        activeTempFiles.insert(url)
        if journaledDirs.insert(dirPath).inserted {
            // Writes synchronously BEFORE the first temp file in this folder is created (100% crash-safe, O(folders) writes)
            writeJournalDirsLocked()
        }
        lock.unlock()
    }

    func unregisterTempFile(_ url: URL) {
        lock.lock()
        activeTempFiles.remove(url)
        if activeTempFiles.isEmpty && !journaledDirs.isEmpty {
            journaledDirs.removeAll()
            writeJournalDirsLocked()
        }
        lock.unlock()
    }

    func registerVideoProcess(_ process: Process, tempFile: URL) {
        let dirPath = tempFile.standardizedFileURL.deletingLastPathComponent().path
        lock.lock()
        currentProcess = process
        activeTempFiles.insert(tempFile)
        if journaledDirs.insert(dirPath).inserted {
            writeJournalDirsLocked()
        }
        lock.unlock()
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

    /// Terminates active subprocess & removes only half-written temp files while leaving caller's queue cache intact.
    func stopForPause() {
        lock.lock()
        cancelled = true
        let proc = currentProcess
        let temps = Array(activeTempFiles)
        currentProcess = nil
        activeTempFiles.removeAll()
        journaledDirs.removeAll()
        writeJournalDirsLocked()
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        for tmp in temps {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    func cancelAll() {
        stopForPause()
        cleanupLeftoversAndRubbish()
    }
}

enum LowSpaceRemovalResult: Sendable {
    case deletedPermanently
    case trashedOnly
    case failedToRemove
}

/// Safely removes a verified shrunk file's original in Low Space mode:
/// moves to macOS Trash and attempts immediate permanent removal of ONLY that item.
func removeOriginalForLowSpace(_ origURL: URL) -> LowSpaceRemovalResult {
    let fm = FileManager.default
    guard fm.fileExists(atPath: origURL.path) else { return .deletedPermanently }
    var trashedURL: NSURL?
    do {
        try fm.trashItem(at: origURL, resultingItemURL: &trashedURL)
    } catch {
        return .failedToRemove
    }
    guard let target = trashedURL as URL? else { return .trashedOnly }
    do {
        try fm.removeItem(at: target)
        return .deletedPermanently
    } catch {
        // macOS may block removing from ~/.Trash (TCC Full Disk Access)
        return .trashedOnly
    }
}

// MARK: - Crash-Proof Synchronous Photo Processor (Strict autoreleasepool)

struct PhotoProcessConfig: Sendable {
    let format: PhotoOutputFormat
    let shrinkRAW: Bool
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
    // Shared non-caching CoreImage context for RAW & 10-bit HEIC rendering (prevents GPU/RAM bloat over 10k images)
    static let sharedCIContext: CIContext = CIContext(options: [
        .cacheIntermediates: false,
        .name: "SmartShrinkPhotoEngine"
    ])
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func process(
        inputURL: URL,
        origBytes: Int64,
        isRAW: Bool,
        config: PhotoProcessConfig,
        allocator: OutputPathAllocator,
        customOutputDir: URL?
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
                if isRAW && !config.shrinkRAW {
                    return PhotoProcessOutcome(state: .skipped, status: "Skipped (RAW disabled)", detectedSummary: "\(ext.uppercased()) RAW", chosenPreset: "", outputURL: nil, newBytes: 0)
                }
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

            // 2. Skip animated WebP / APNG / GIF / HEICS sequences
            if imgCount > 1 {
                let isAnimatedGIF = props[kCGImagePropertyGIFDictionary] != nil
                let isAPNG = (props[kCGImagePropertyPNGDictionary] as? [CFString: Any])?[kCGImagePropertyAPNGDelayTime] != nil
                let isAnimWebP = (props[kCGImagePropertyWebPDictionary] as? [CFString: Any])?[kCGImagePropertyWebPDelayTime] != nil
                let isHEICS = props[kCGImagePropertyHEICSDictionary] != nil || ext == "gif" || ext == "heics"
                if isAnimatedGIF || isAPNG || isAnimWebP || isHEICS {
                    return PhotoProcessOutcome(state: .skipped, status: "Skipped (animated)", detectedSummary: "\(inW)×\(inH) • Animated", chosenPreset: "", outputURL: nil, newBytes: 0)
                }
            }

            // 3. Protect HDR Gain Map on large HEICs (>5 MB) in shrink mode so Apple HDR highlights are never flattened
            if !isConvertHEICMode && (ext == "heic" || ext == "heif") {
                if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
                    return PhotoProcessOutcome(state: .skipped, status: "Skipped (Apple HDR HEIC)", detectedSummary: "\(inW)×\(inH) • HDR Gain Map", chosenPreset: "", outputURL: nil, newBytes: 0)
                }
            }

            let depth = (props[kCGImagePropertyDepth] as? Int) ?? 8
            let hasAlphaProp = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false
            let tiffDict = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exifDict = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let cameraModel = (tiffDict?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let userComment = (exifDict?[kCGImagePropertyExifUserComment] as? String) ?? ""
            let isScreenshot = userComment.localizedCaseInsensitiveContains("Screenshot")
                || (ext == "png" && cameraModel.isEmpty && inputURL.lastPathComponent.localizedCaseInsensitiveContains("screen"))
                || (ext == "png" && cameraModel.isEmpty && exifDict?[kCGImagePropertyExifDateTimeOriginal] == nil)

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
            ActiveProcessTracker.shared.registerTempFile(tempURL)
            defer {
                ActiveProcessTracker.shared.unregisterTempFile(tempURL)
                try? FileManager.default.removeItem(at: tempURL)
            }

            let mp = Double(inW * inH) / 1_000_000.0
            let sourceTag: String
            if isRAW { sourceTag = "\(ext.uppercased()) RAW" }
            else if isScreenshot { sourceTag = "Screenshot \(ext.uppercased())" }
            else if !cameraModel.isEmpty { sourceTag = "\(ext.uppercased()) • \(cameraModel)" }
            else { sourceTag = ext.uppercased() }
            let summary = String(format: "%d×%d (%.1fMP) • %@ • %d-bit", inW, inH, mp, sourceTag, depth)

            // Quality tuning by source category
            let quality: Double
            if isConvertHEICMode {
                quality = 0.92 // High-fidelity archival JPEG when converting back from HEIC
            } else if isRAW {
                quality = (targetFormat == .heic) ? 0.88 : 0.90
            } else if isScreenshot {
                quality = (targetFormat == .heic) ? 0.82 : 0.84
            } else {
                quality = (targetFormat == .heic) ? 0.84 : 0.85
            }

            var encodeOK = false
            var presetLabel = ""
            var expectBakedOrientation = false

            if isRAW || (depth > 8 && targetFormat == .heic && !hasAlphaProp) {
                // RAW / 16-bit path: full sensor demosaic via CoreImage -> 10-bit Display P3 HEIC (or high-quality JPEG)
                expectBakedOrientation = true
                if let ciImage = CIImage(contentsOf: inputURL, options: [.applyOrientationProperty: true, .cacheImmediately: false]) {
                    if targetFormat == .heic {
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
                    }
                    if !encodeOK {
                        // Fallback via CGImage (handles RAW -> JPEG or unusual RAW formats)
                        let targetCS = (targetFormat == .heic) ? displayP3 : sRGB
                        if let cg = sharedCIContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: targetCS),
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

            // 4. Verify output readability & exact resolution preservation
            guard let vSrc = CGImageSourceCreateWithURL(tempURL as CFURL, srcOpts as CFDictionary),
                  let vProps = CGImageSourceCopyPropertiesAtIndex(vSrc, 0, srcOpts as CFDictionary) as? [CFString: Any],
                  let outW = vProps[kCGImagePropertyPixelWidth] as? Int,
                  let outH = vProps[kCGImagePropertyPixelHeight] as? Int else {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .error, status: "Failed verifying output", detectedSummary: summary, chosenPreset: presetLabel, outputURL: nil, newBytes: 0)
            }

            let dimsMatch: Bool
            if expectBakedOrientation {
                // RAW sensors sometimes carry crop/margin differences of a few pixels vs raw sensor tags, or 90-deg rotation
                let inPx = Double(inW * inH)
                let outPx = Double(outW * outH)
                dimsMatch = outW > 0 && outH > 0 && (abs(outPx - inPx) / max(1.0, inPx) < 0.08)
            } else {
                dimsMatch = (outW == inW && outH == inH)
            }

            guard dimsMatch else {
                allocator.release(outURL)
                return PhotoProcessOutcome(state: .error, status: "Resolution mismatch (\(outW)×\(outH))", detectedSummary: summary, chosenPreset: presetLabel, outputURL: nil, newBytes: 0)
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

@MainActor
class ShrinkViewModel: ObservableObject {
    // Non-@Published backing store so mutating 20,000 items at 80 files/sec NEVER triggers SwiftUI O(N) diffs!
    private var allJobs: [MediaJob] = []
    private var existingInputPaths = Set<String>()
    private var nextJobID: Int = 1
    private let pathAllocator = OutputPathAllocator()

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
    @Published var hasFullDiskAccess: Bool = false
    @Published var showFDAGuideSheet: Bool = false
    @Published var showEmptyTrashReminder: Bool = false
    @Published var emptyTrashReminderCount: Int = 0
    private var trashedPendingCount: Int = 0
    @Published var skipSloMoAndCinematic: Bool = true
    @Published var shrinkRAWPhotos: Bool = true
    @Published var isTargeted: Bool = false

    @Published var hbPath: String? = nil
    @Published var supportsVTH265: Bool = true
    @Published var supportsVTH265_10Bit: Bool = true
    @Published var isInstallingEngine: Bool = false
    @Published var installStatus: String = ""
    @Published var installError: String? = nil

    private var cancelBatchRequested = false
    private var sleepActivity: NSObjectProtocol?
    private var uiRefreshTask: Task<Void, Never>? = nil
    private var uiDirty = false

    private static let handBrakeTeamID = "5X9DE89KYV"

    private let appSupportBinDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SmartShrink/bin", isDirectory: true)
    }()

    private var managedHBPath: String {
        appSupportBinDir.appendingPathComponent("HandBrakeCLI").path
    }

    init() {
        raiseFileDescriptorLimit()
        ActiveProcessTracker.shared.cleanupLeftoversAndRubbish()
        refreshFullDiskAccessStatus()
        refreshEngineStatus()
    }

    /// Checks whether macOS Full Disk Access (FDA) is granted using a silent, non-prompting read probe.
    nonisolated static func checkFullDiskAccess() -> Bool {
        let userTCC = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        let sysTCC = "/Library/Application Support/com.apple.TCC/TCC.db"
        for path in [sysTCC, userTCC] {
            let fd = Darwin.open(path, O_RDONLY)
            if fd >= 0 {
                Darwin.close(fd)
                return true
            }
            if errno == EACCES || errno == EPERM {
                return false
            }
        }
        return false
    }

    func refreshFullDiskAccessStatus() {
        hasFullDiskAccess = Self.checkFullDiskAccess()
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func revealCurrentAppInFinder() {
        let appURL = Bundle.main.bundleURL
        NSWorkspace.shared.activateFileViewerSelecting([appURL])
    }

    private func recordLowSpaceDeletionResult(_ result: LowSpaceRemovalResult) {
        guard result == .trashedOnly else { return }
        trashedPendingCount += 1
        if trashedPendingCount == 3 || trashedPendingCount == 10 {
            emptyTrashReminderCount = trashedPendingCount
            showEmptyTrashReminder = true
        }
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

    func flushUISnapshot() {
        uiDirty = false
        totalJobsCount = allJobs.count

        var doneN = 0, queuedN = 0, shrunkN = 0, unmovedShrunkN = 0, skipN = 0, errN = 0
        var savedB: Int64 = 0

        var runningItems: [MediaJob] = []
        var finishedItems: [MediaJob] = []
        var queuedItems: [MediaJob] = []

        for j in allJobs {
            switch j.state {
            case .done:
                doneN += 1
                shrunkN += 1
                if !j.isMovedToReviewed && j.outputURL != nil { unmovedShrunkN += 1 }
                if j.newBytes > 0 && j.origBytes > j.newBytes {
                    savedB += (j.origBytes - j.newBytes)
                }
                if filter == .activeAndRecent || filter == .shrunk { finishedItems.append(j) }
            case .skipped:
                doneN += 1
                skipN += 1
                if filter == .activeAndRecent || filter == .skipped { finishedItems.append(j) }
            case .error:
                doneN += 1
                errN += 1
                if filter == .activeAndRecent || filter == .errors { finishedItems.append(j) }
            case .running:
                queuedN += 1
                if filter == .activeAndRecent { runningItems.append(j) }
            case .queued:
                queuedN += 1
                if filter == .activeAndRecent { queuedItems.append(j) }
            }
        }

        completedCount = doneN
        queuedCount = queuedN
        shrunkCount = shrunkN
        unmovedShrunkCount = unmovedShrunkN
        skippedCount = skipN
        errorCount = errN
        totalSavedBytes = savedB

        // Build capped window for SwiftUI List (never > displayLimit items)
        var slice: [MediaJob] = []
        slice.reserveCapacity(min(displayLimit, 256))
        var matchTotal = 0

        switch filter {
        case .activeAndRecent:
            matchTotal = runningItems.count + finishedItems.count + queuedItems.count
            for j in runningItems {
                if slice.count >= displayLimit { break }
                slice.append(j)
            }
            for j in finishedItems.reversed() {
                if slice.count >= displayLimit { break }
                slice.append(j)
            }
            for j in queuedItems {
                if slice.count >= displayLimit { break }
                slice.append(j)
            }
        case .shrunk, .skipped, .errors:
            matchTotal = finishedItems.count
            for j in finishedItems.reversed() {
                if slice.count >= displayLimit { break }
                slice.append(j)
            }
        }

        totalMatchingFilter = matchTotal
        visibleJobs = slice
    }

    // MARK: - HandBrake Engine Discovery & Signature-Verified Auto-Download

    func refreshEngineStatus() {
        let fm = FileManager.default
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

        hbPath = candidates.first { fm.isExecutableFile(atPath: $0) }
        if let path = hbPath {
            Task {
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

            defer {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mountPoint.path, "-quiet", "-force"]
                try? detach.run()
                detach.waitUntilExit()
                try? FileManager.default.removeItem(at: tmpDMG)
                try? FileManager.default.removeItem(at: mountPoint)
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

    nonisolated static let rawPhotoExtensions: Set<String> = [
        "arw", "dng", "cr2", "cr3", "nef", "raf", "orf", "rw2", "pef", "srw"
    ]

    nonisolated static func classifyExtension(_ ext: String) -> MediaKind? {
        if rasterPhotoExtensions.contains(ext) { return .photo(isRAW: false) }
        if rawPhotoExtensions.contains(ext) { return .photo(isRAW: true) }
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
        return firstComp == "untouched" || firstComp == "error" || firstComp == "reviewed"
    }

    func addURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let sameFolderMode = (customOutputDir == nil)
        let selectedPhotoFormat = photoFormat
        let isConvertHEICMode = (selectedPhotoFormat == .heicToJpeg)

        isScanningFolders = true
        scanProgressText = "Scanning dropped items…"

        Task {
            let candidates = await Task.detached(priority: .userInitiated) { [urls, sameFolderMode, isConvertHEICMode] () -> [DiscoveredCandidate] in
                let fm = FileManager.default
                var rawFiles: [(url: URL, rootFolder: URL?, kind: MediaKind, size: Int64)] = []
                rawFiles.reserveCapacity(4096)
                var seenPaths = Set<String>()

                // Per-directory caches built in O(N) total (NEVER O(N^2)!)
                var dirGeneratedStems: [String: Set<String>] = [:]
                var dirSourceStemCounts: [String: [String: Int]] = [:]
                var dirHeicStillStems: [String: Set<String>] = [:]

                func recordDirEntry(_ cleanURL: URL, rootFolder: URL?) {
                    let parent = cleanURL.deletingLastPathComponent().path
                    let ext = cleanURL.pathExtension.lowercased()
                    let stem = cleanURL.deletingPathExtension().lastPathComponent
                    let lowerStem = stem.lowercased()

                    // In HEIC -> JPG convert mode, allow converting `*_shrunk.heic` files back to `.jpg`!
                    if !isConvertHEICMode && Self.isGeneratedOutputStem(stem) {
                        if let origStem = Self.baseStemFromGenerated(lowerStem) {
                            dirGeneratedStems[parent, default: []].insert(origStem)
                        }
                        return
                    }
                    if isConvertHEICMode && (stem.contains(".shrunk_tmp_") || (ext != "heic" && ext != "heif")) {
                        return
                    }

                    guard let kind = Self.classifyExtension(ext) else { return }
                    guard seenPaths.insert(cleanURL.path).inserted else { return }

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
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: cleanRoot.path, isDirectory: &isDir) else { continue }
                    if isDir.boolValue {
                        if let enumerator = fm.enumerator(
                            at: cleanRoot,
                            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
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
                                        // Skip our own `untouched` / `error` output buckets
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
                        if dirGeneratedStems[parentPath] == nil {
                            dirGeneratedStems[parentPath] = []
                            if let siblings = try? fm.contentsOfDirectory(at: parentURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                                for sib in siblings {
                                    let sStem = sib.deletingPathExtension().lastPathComponent
                                    let sLower = sStem.lowercased()
                                    let sExt = sib.pathExtension.lowercased()
                                    if Self.isGeneratedOutputStem(sStem) {
                                        if let origStem = Self.baseStemFromGenerated(sLower) {
                                            dirGeneratedStems[parentPath, default: []].insert(origStem)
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

                    let hasShrunk = !isConvertHEICMode
                        && sameFolderMode
                        && sameStemCount == 1
                        && (dirGeneratedStems[parent]?.contains(stemLower) ?? false)

                    // Live Photo motion companion = `.mov` with a sibling `.heic`/`.heif` still of the exact same stem
                    let isLiveMotion: Bool = {
                        if isConvertHEICMode { return false }
                        guard extLower == "mov" else { return false }
                        return dirHeicStillStems[parent]?.contains(stemLower) ?? false
                    }()

                    results.append(DiscoveredCandidate(
                        url: item.url,
                        rootFolderURL: item.rootFolder,
                        kind: item.kind,
                        size: item.size,
                        alreadyHasShrunkSibling: hasShrunk,
                        isLivePhotoMotion: isLiveMotion
                    ))
                }
                return results
            }.value

            isScanningFolders = false
            scanProgressText = ""

            var addedRunnable = false
            let fm = FileManager.default
            for cand in candidates {
                guard existingInputPaths.insert(cand.url.path).inserted else { continue }
                let jid = nextJobID
                nextJobID += 1

                if cand.isLivePhotoMotion {
                    var job = MediaJob(id: jid, inputURL: cand.url, rootFolderURL: cand.rootFolderURL, kind: cand.kind, origBytes: cand.size)
                    // Move Live Photo motion `.mov` to macOS Trash (removes it from folder while keeping safe undo in Trash)
                    do {
                        try fm.trashItem(at: cand.url, resultingItemURL: nil)
                        job.state = .skipped
                        job.progress = 1.0
                        job.detectedSummary = "Live Photo motion clip (.mov)"
                        job.status = "Deleted Live Photo motion"
                    } catch {
                        job.state = .error
                        job.progress = 0
                        job.detectedSummary = "Live Photo motion clip (.mov)"
                        job.status = "Failed deleting motion"
                    }
                    allJobs.append(job)
                    continue
                }

                if cand.alreadyHasShrunkSibling {
                    var job = MediaJob(id: jid, inputURL: cand.url, rootFolderURL: cand.rootFolderURL, kind: cand.kind, origBytes: cand.size)
                    job.state = .skipped
                    job.progress = 1.0
                    job.detectedSummary = "Existing _shrunk output found"
                    job.status = "Skipped (already shrunk)"
                    allJobs.append(job)
                    continue
                }

                allJobs.append(MediaJob(id: jid, inputURL: cand.url, rootFolderURL: cand.rootFolderURL, kind: cand.kind, origBytes: cand.size))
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
        panel.allowedContentTypes = [.image, .rawImage, .movie, .video, .mpeg4Movie, .quickTimeMovie, .folder]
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
        startQueue()
    }

    func clearFinished() {
        guard !isProcessing && !isStopping else { return }
        allJobs.removeAll()
        existingInputPaths.removeAll()
        isPaused = false
        cancelBatchRequested = false
        pathAllocator.reset()
        displayLimit = 200
        flushUISnapshot()
    }

    func moveAllShrunkToReviewed() {
        guard !isProcessing else { return }
        let customDir = customOutputDir
        for i in allJobs.indices {
            guard allJobs[i].state == .done,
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
                if !allJobs.contains(where: { $0.state == .queued }) {
                    isPaused = false
                }
                flushUISnapshot()
            }

            // Loop until no queued items remain (supports dropping additional folders mid-run!)
            while !cancelBatchRequested {
                // Phase 1: Drain all queued PHOTOS with a bounded 4-worker pool (blazing fast, <400 MB flat RAM)
                var queuedPhotoIndices: [Int] = []
                for i in allJobs.indices where allJobs[i].state == .queued && allJobs[i].isPhoto {
                    queuedPhotoIndices.append(i)
                }

                if !queuedPhotoIndices.isEmpty {
                    await runPhotoPool(indices: queuedPhotoIndices)
                    if cancelBatchRequested { break }
                    continue // Re-check in case more photos were dropped
                }

                // Phase 2: Process next queued VIDEO sequentially via HandBrakeCLI
                guard let vidIdx = allJobs.firstIndex(where: { $0.state == .queued && !$0.isPhoto }) else {
                    break
                }

                if !handBrakeAvailable {
                    let ok = await installHandBrakeCLI()
                    if !ok {
                        for i in allJobs.indices where allJobs[i].state == .queued && !allJobs[i].isPhoto {
                            allJobs[i].state = .error
                            allJobs[i].status = "HandBrakeCLI download failed"
                        }
                        markUIDirty()
                        break
                    }
                }

                await processVideoJob(at: vidIdx)
            }

            flushUISnapshot()
        }
    }

    private func runPhotoPool(indices: [Int]) async {
        let cursor = IndexCursor(indices: indices)
        let config = PhotoProcessConfig(
            format: photoFormat,
            shrinkRAW: shrinkRAWPhotos
        )
        let customDir = customOutputDir
        let isLowSpace = lowSpaceMode
        let allocator = pathAllocator
        let workerCount = min(4, indices.count)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask { [weak self] in
                    while !ActiveProcessTracker.shared.isCancelled, let idx = cursor.next() {
                        guard let self else { break }
                        let jobSnap: (url: URL, root: URL?, bytes: Int64, isRAW: Bool)? = await MainActor.run {
                            guard idx < self.allJobs.count, self.allJobs[idx].state == .queued else { return nil }
                            let isRAW: Bool
                            if case .photo(let r) = self.allJobs[idx].kind { isRAW = r } else { isRAW = false }
                            self.allJobs[idx].state = .running
                            self.allJobs[idx].status = "Shrinking…"
                            self.allJobs[idx].progress = 0.3
                            self.markUIDirty()
                            return (self.allJobs[idx].inputURL, self.allJobs[idx].rootFolderURL, self.allJobs[idx].origBytes, isRAW)
                        }
                        guard let snap = jobSnap else { continue }

                        // Synchronous autoreleasepool execution on background thread
                        let outcome = PhotoEngine.process(
                            inputURL: snap.url,
                            origBytes: snap.bytes,
                            isRAW: snap.isRAW,
                            config: config,
                            allocator: allocator,
                            customOutputDir: customDir
                        )

                        let wasAbortedByCancel = (outcome.status == "Cancelled")
                            || (ActiveProcessTracker.shared.isCancelled && outcome.state != .done)

                        // Low Space Mode: delete original ONLY after shrunk output is verified on disk
                        var lowSpaceResult: LowSpaceRemovalResult? = nil
                        if !wasAbortedByCancel, isLowSpace, outcome.state == .done,
                           let outURL = outcome.outputURL,
                           FileManager.default.fileExists(atPath: outURL.path) {
                            lowSpaceResult = removeOriginalForLowSpace(snap.url)
                        }

                        // Move skipped files -> `untouched/`, corrupt/failed media -> `error/` (NEVER move if aborted mid-pause!)
                        let finalMovedDest: URL?
                        if wasAbortedByCancel {
                            finalMovedDest = nil
                        } else if outcome.state == .skipped {
                            finalMovedDest = FolderRouter.moveIntoBucket(
                                fileURL: snap.url,
                                bucket: "untouched",
                                rootFolderURL: snap.root,
                                customOutputDir: customDir
                            )
                        } else if outcome.state == .error && outcome.shouldMoveToErrorBucket {
                            finalMovedDest = FolderRouter.moveIntoBucket(
                                fileURL: snap.url,
                                bucket: "error",
                                rootFolderURL: snap.root,
                                customOutputDir: customDir
                            )
                        } else {
                            finalMovedDest = nil
                        }

                        let removalResult = lowSpaceResult
                        await MainActor.run {
                            guard idx < self.allJobs.count else { return }
                            if wasAbortedByCancel {
                                if let out = outcome.outputURL {
                                    allocator.release(out)
                                }
                                self.allJobs[idx].outputURL = nil
                                self.allJobs[idx].state = .queued
                                self.allJobs[idx].status = "已暫停（等待繼續）"
                                self.allJobs[idx].progress = 0
                            } else {
                                self.allJobs[idx].state = outcome.state
                                if let res = removalResult {
                                    switch res {
                                    case .deletedPermanently:
                                        self.allJobs[idx].status = "Done (orig deleted)"
                                    case .trashedOnly:
                                        self.allJobs[idx].status = "Done (orig trashed)"
                                    case .failedToRemove:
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

            let isHDR = text.contains("arib-std-b67") || text.contains("smpte2084") || text.contains("bt2020") || text.contains("Dolby Vision") || text.contains("DOVI")
            let is10BitOrHigher = text.contains("10le") || text.contains("10be") || text.contains("12le") || text.contains("12be") || text.contains("p010") || text.contains("p210") || text.contains("p410") || isHDR

            let hdrLabel: String
            if text.contains("Dolby Vision") || text.contains("DOVI") { hdrLabel = "10-bit DV/HDR" }
            else if text.contains("arib-std-b67") { hdrLabel = "10-bit HLG HDR" }
            else if text.contains("smpte2084") { hdrLabel = "10-bit HDR10" }
            else if isHDR { hdrLabel = "HDR" }
            else if is10BitOrHigher { hdrLabel = "10-bit SDR" }
            else { hdrLabel = "8-bit SDR" }

            let lower = text.lowercased()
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
                codec: codec, is10BitOrHigher: is10BitOrHigher, isHDR: isHDR, hdrLabel: hdrLabel,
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

    private func processVideoJob(at idx: Int) async {
        guard let hb = hbPath else {
            allJobs[idx].state = .error
            allJobs[idx].status = "HandBrakeCLI not found"
            markUIDirty()
            return
        }
        let inputURL = allJobs[idx].inputURL
        let rootFolderURL = allJobs[idx].rootFolderURL
        let origBytes = allJobs[idx].origBytes
        let selectedMode = videoMode
        let outURL = pathAllocator.reserve(for: inputURL, customOutputDir: customOutputDir, outExt: "mp4")
        let outDir = outURL.deletingLastPathComponent()
        let tempURL = outDir.appendingPathComponent(".\(outURL.deletingPathExtension().lastPathComponent).shrunk_tmp_\(UUID().uuidString.prefix(6)).mp4")

        allJobs[idx].state = .running
        allJobs[idx].outputURL = outURL

        let neededBytes = Int64(Double(origBytes) * 1.15) + 500_000_000
        guard hasEnoughDiskSpace(for: outDir, requiredBytes: neededBytes) else {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].state = .error
            allJobs[idx].status = "Failed (low disk space)"
            markUIDirty()
            return
        }

        allJobs[idx].status = "Scanning video…"
        allJobs[idx].progress = 0.05
        markUIDirty()

        let scan = await scanVideo(inputURL, origBytes: origBytes, hb: hb)
        if cancelBatchRequested || ActiveProcessTracker.shared.isCancelled {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].state = .queued
            allJobs[idx].status = "已暫停（等待繼續）"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }
        guard scan.width > 0 && scan.height > 0 else {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = FolderRouter.moveIntoBucket(fileURL: inputURL, bucket: "error", rootFolderURL: rootFolderURL, customOutputDir: customOutputDir)
            allJobs[idx].state = .error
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

        if skipSloMoAndCinematic && (scan.fps >= 100.0 || scan.isCinematic) {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = FolderRouter.moveIntoBucket(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: customOutputDir)
            allJobs[idx].state = .skipped
            allJobs[idx].progress = 1.0
            allJobs[idx].status = scan.isCinematic ? "Skipped (Cinematic mode)" : String(format: "Skipped (Slo-Mo %.0ffps)", scan.fps)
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
            allJobs[idx].movedToURL = FolderRouter.moveIntoBucket(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: customOutputDir)
            allJobs[idx].state = .skipped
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

        ActiveProcessTracker.shared.registerTempFile(tempURL)
        defer {
            ActiveProcessTracker.shared.unregisterTempFile(tempURL)
            try? FileManager.default.removeItem(at: tempURL)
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
            allJobs[idx].state = .queued
            allJobs[idx].status = "已暫停（等待繼續）"
            allJobs[idx].progress = 0
            markUIDirty()
            return
        }

        guard exitCode == 0, FileManager.default.fileExists(atPath: tempURL.path) else {
            pathAllocator.release(outURL)
            allJobs[idx].outputURL = nil
            allJobs[idx].movedToURL = FolderRouter.moveIntoBucket(fileURL: inputURL, bucket: "error", rootFolderURL: rootFolderURL, customOutputDir: customOutputDir)
            allJobs[idx].state = .error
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
            allJobs[idx].state = .queued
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
            allJobs[idx].movedToURL = FolderRouter.moveIntoBucket(fileURL: inputURL, bucket: "error", rootFolderURL: rootFolderURL, customOutputDir: customOutputDir)
            allJobs[idx].state = .error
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
            allJobs[idx].movedToURL = FolderRouter.moveIntoBucket(fileURL: inputURL, bucket: "untouched", rootFolderURL: rootFolderURL, customOutputDir: customOutputDir)
            allJobs[idx].state = .skipped
            allJobs[idx].status = String(format: "Skipped (only %.1f%% saved)", savedPct)
        } else {
            do {
                try FileManager.default.moveItem(at: tempURL, to: outURL)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                pathAllocator.release(outURL)
                allJobs[idx].outputURL = nil
                allJobs[idx].state = .error
                allJobs[idx].status = "Failed moving final file"
                markUIDirty()
                return
            }
            preserveFileTimestamps(from: inputURL, to: outURL)
            allJobs[idx].state = .done
            if lowSpaceMode && FileManager.default.fileExists(atPath: outURL.path) {
                let res = removeOriginalForLowSpace(inputURL)
                switch res {
                case .deletedPermanently:
                    allJobs[idx].status = "Done (orig deleted)"
                case .trashedOnly:
                    allJobs[idx].status = "Done (orig trashed)"
                case .failedToRemove:
                    allJobs[idx].status = "Done (orig kept)"
                }
                recordLowSpaceDeletionResult(res)
            } else {
                allJobs[idx].status = "Done"
            }
        }
        markUIDirty()
    }

    private func runHandBrake(hb: String, args: [String], tempFile: URL, onProgress: @escaping @Sendable (Double) -> Void) async -> Int32 {
        await Task.detached(priority: .userInitiated) {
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            vm.refreshFullDiskAccessStatus()
        }
        .sheet(isPresented: $showManual) {
            manualSheet
        }
        .sheet(isPresented: $vm.showFDAGuideSheet) {
            fdaGuideSheet
        }
        .alert("請手動清空垃圾桶", isPresented: $vm.showEmptyTrashReminder) {
            Button("我知道了", role: .cancel) {}
        } message: {
            Text("Low Space 模式已將 \(vm.emptyTrashReminderCount) 個壓縮完成的原檔移至垃圾桶，但因 macOS 權限限制無法自動永久刪除。請手動清空垃圾桶以釋放磁碟空間。")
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
                    Text("4.1")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Text("Apple Silicon 離線照片與影片智慧壓縮 • 保留原解析度、HDR 與 EXIF/GPS")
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
                    Text("尚未安裝影片引擎 (HandBrakeCLI) — 照片已可直接使用")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(vm.installError ?? "點擊自動下載並驗證官方 Apple 簽章的 HandBrakeCLI（無需 Homebrew）")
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
        let formatAndPathLocked = vm.isProcessing || (vm.isPaused && vm.queuedCount > 0)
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
            .disabled(formatAndPathLocked)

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
            .disabled(vm.isProcessing)

            Spacer()

            // Low Space Mode Toggle (main screen, ALWAYS defaults OFF on every launch; can be toggled while paused)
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
            .disabled(vm.isProcessing)
            .help("開啟後，每個檔案壓縮並驗證成功會立即將原檔移至垃圾桶並嘗試永久刪除（每次重新開啟 App 都會自動回到一般模式）")

            // Output Folder Selector
            if vm.customOutputDir != nil {
                Button("重設") {
                    vm.resetToSameFolder()
                }
                .buttonStyle(FluidGlassButtonStyle())
                .disabled(formatAndPathLocked)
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
            .disabled(formatAndPathLocked)

            // Advanced Options Popover (3 toggles)
            Button {
                showAdvancedOptions.toggle()
            } label: {
                Label("選項", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(FluidGlassButtonStyle(prominentTint: showAdvancedOptions ? .accentColor : nil))
            .disabled(vm.isProcessing)
            .popover(isPresented: $showAdvancedOptions, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("壓縮選項")
                        .font(.system(size: 13, weight: .semibold))

                    Toggle(isOn: $vm.shrinkRAWPhotos) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("壓縮相機 RAW 檔案")
                                .font(.system(size: 12.5, weight: .medium))
                            Text(".ARW / .DNG / .CR3 / .NEF → 10-bit P3 HEIC")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    Divider()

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

                    Divider()

                    Toggle(isOn: Binding(
                        get: { vm.hasFullDiskAccess },
                        set: { _ in
                            vm.refreshFullDiskAccessStatus()
                            showAdvancedOptions = false
                            vm.openFullDiskAccessSettings()
                            vm.showFDAGuideSheet = true
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text("完整磁碟取用權限")
                                    .font(.system(size: 12.5, weight: .medium))
                                Text(vm.hasFullDiskAccess ? "已授權" : "未授權")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(vm.hasFullDiskAccess ? Color(red: 0.12, green: 0.72, blue: 0.45) : .secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        (vm.hasFullDiskAccess ? Color(red: 0.12, green: 0.72, blue: 0.45) : Color.secondary)
                                            .opacity(0.14),
                                        in: Capsule()
                                    )
                            }
                            Text("減少資料夾權限彈窗，並讓 Low Space 直接永久刪除垃圾桶檔案")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(16)
                .frame(width: 320)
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
                        ForEach(["HEIC", "JPG", "PNG", "RAW", "MP4", "MOV", "MKV"], id: \.self) { fmt in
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

    // MARK: - Full Disk Access Guided Sheet

    private var fdaGuideSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: vm.hasFullDiskAccess ? "checkmark.shield.fill" : "lock.shield.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(vm.hasFullDiskAccess ? Color(red: 0.12, green: 0.72, blue: 0.45) : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.hasFullDiskAccess ? "已取得完整磁碟取用權限" : "手動開啟完整磁碟取用權限")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                    Text(vm.hasFullDiskAccess
                         ? "SmartShrink 已擁有權限，可減少資料夾彈窗並支援 Low Space 永久刪除。"
                         : "macOS 安全機制禁止 App 自動開啟此權限，已為你開啟「系統設定」。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !vm.hasFullDiskAccess {
                VStack(alignment: .leading, spacing: 8) {
                    Text("只需 3 個步驟：")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("1. 點擊下方「在 Finder 中顯示 SmartShrink.app」。")
                    Text("2. 在剛開啟的「系統設定 → 隱私權與安全性 → 完整磁碟取用權限」視窗中，將 SmartShrink.app 拖進去（或按「＋」加入）。")
                    Text("3. 開啟開關並輸入密碼；切回 SmartShrink 後狀態會自動更新為「已授權」。")
                }
                .font(.system(size: 12.5))
                .lineSpacing(3)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Text("提示：若之後重新編譯／更新 App（Ad-hoc 簽章版本），macOS 可能會重設此權限，需要再勾選一次。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    vm.revealCurrentAppInFinder()
                } label: {
                    Label("在 Finder 中顯示 App", systemImage: "folder")
                }
                .buttonStyle(FluidGlassButtonStyle())

                Button {
                    vm.openFullDiskAccessSettings()
                } label: {
                    Label("重新開啟系統設定", systemImage: "gearshape")
                }
                .buttonStyle(FluidGlassButtonStyle())

                Spacer()

                Button("完成") {
                    vm.refreshFullDiskAccessStatus()
                    vm.showFDAGuideSheet = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(FluidPrimaryButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 520)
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
        ActiveProcessTracker.shared.cleanupLeftoversAndRubbish()
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { _ in
            ActiveProcessTracker.shared.cancelAll()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        ActiveProcessTracker.shared.cancelAll()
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
