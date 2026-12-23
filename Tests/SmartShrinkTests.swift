import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func writeShrinkablePNG(at url: URL, width: Int = 1000, height: Int = 800) {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 4
            let n = (x &* 31 ^ y &* 17) & 0x1F
            px[i] = UInt8(min(255, (x * 220 / width) + n))
            px[i + 1] = UInt8(min(255, (y * 220 / height) + n))
            px[i + 2] = UInt8(min(255, ((x + y) * 120 / (width + height)) + n))
        }
    }
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: &px,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest), "Failed creating test PNG")
}

func collectRegularFiles(under dir: URL, skipTopBuckets: Set<String> = []) -> [URL] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: dir.path),
          let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else {
        return []
    }
    var out: [URL] = []
    let basePath = dir.standardizedFileURL.path
    let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
    while let obj = en.nextObject() as? URL {
        let std = obj.standardizedFileURL
        if !skipTopBuckets.isEmpty && std.path.hasPrefix(prefix) {
            let rel = String(std.path.dropFirst(prefix.count))
            let first = rel.split(separator: "/", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
            if skipTopBuckets.contains(first) {
                if (try? std.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    en.skipDescendants()
                }
                continue
            }
        }
        if (try? std.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            out.append(std)
        }
    }
    return out
}

@MainActor
func waitUntilIdle(_ vm: ShrinkViewModel, timeoutSec: Double = 15.0) async {
    let deadline = Date().addingTimeInterval(timeoutSec)
    while (vm.isScanningFolders || vm.isProcessing || vm.isStopping) && Date() < deadline {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
}

@MainActor
func runAllTests() async {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("SmartShrinkSuite_\(UUID().uuidString)", isDirectory: true)
    let sub = root.appendingPathComponent("Day1/Sub", isDirectory: true)
    try! fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. Extension classification: photos, videos, RAW -> Untouched, unknown -> Untouched
    for ext in ["arw", "dng", "cr2", "cr3", "nef", "raf", "orf", "rw2", "pef", "srw"] {
        if case .untouchedDirect(let reason) = ShrinkViewModel.classifyExtension(ext) {
            precondition(reason.contains("RAW"), "FAIL 1: RAW ext \(ext) wrong reason: \(reason)")
        } else {
            preconditionFailure("FAIL 1: RAW ext \(ext) should route to Untouched")
        }
    }
    precondition(ShrinkViewModel.classifyExtension("jpg") == .photo && ShrinkViewModel.classifyExtension("mp4") == .video, "FAIL 1: standard formats missing")
    if case .untouchedDirect = ShrinkViewModel.classifyExtension("txt") {} else {
        preconditionFailure("FAIL 1: .txt should route to Untouched")
    }
    print("PASS 1: Extension classification (photo, video, RAW->Untouched, non-media->Untouched)")

    // 2. Concurrent same-name collision in FolderRouter (zero overwrites)
    var srcFiles: [URL] = []
    for i in 0..<8 {
        let srcDir = root.appendingPathComponent("Src_\(i)", isDirectory: true)
        try! fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let f = srcDir.appendingPathComponent("IMG_001.JPG")
        try! Data("payload_\(i)".utf8).write(to: f)
        srcFiles.append(f)
    }
    let movedPaths = await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
        for f in srcFiles {
            group.addTask {
                FolderRouter.moveIntoBucket(fileURL: f, bucket: "Untouched", rootFolderURL: nil)?.path
            }
        }
        var out = Set<String>()
        for await p in group { if let p { out.insert(p) } }
        return out
    }
    precondition(movedPaths.count == 8, "FAIL 2: Expected 8 distinct destination paths, got \(movedPaths.count)")
    print("PASS 2: Concurrent same-name moves produced 8 distinct paths (0 overwrites)")

    // 3. Reserved buckets excluded from scanning (Exported / Untouched / Error)
    for b in ["Exported", "Untouched", "Error", "untouched", "error", "livephoto", "REVIEWED"] {
        precondition(ShrinkViewModel.isInsideReservedBucket(root.appendingPathComponent("\(b)/Day1/a.jpg"), root: root), "FAIL 3: \(b) not excluded")
    }
    let expDir = FolderRouter.exportedDir(for: sub.appendingPathComponent("a.jpg"), rootFolderURL: root)
    precondition(expDir.standardizedFileURL.path == root.appendingPathComponent("Exported/Day1/Sub").standardizedFileURL.path, "FAIL 3: exportedDir mismatch")
    print("PASS 3: Reserved buckets excluded & Exported/<relpath> verified")

    // 4. Symlink skipped via lstat (no false positives under /tmp)
    let realFile = sub.appendingPathComponent("real.jpg")
    try! Data("real".utf8).write(to: realFile)
    let symFile = sub.appendingPathComponent("link.jpg")
    try! fm.createSymbolicLink(at: symFile, withDestinationURL: realFile)
    precondition(!isSymlinkOrUnderSymlink(realFile, root: root), "FAIL 4: normal file under /tmp falsely flagged as symlink")
    precondition(isSymlinkOrUnderSymlink(symFile, root: root), "FAIL 4: real symlink not detected")
    precondition(mediaDedupKey(for: realFile) == mediaDedupKey(for: symFile), "FAIL 4: dedup key mismatch")
    print("PASS 4: Symlinks detected via lstat (no /tmp false positive) & dedup keys match")

    // 5. Old _shrunk freshness: xattr match/mismatch + legacy mtime >= orig - 2s
    let origF = sub.appendingPathComponent("photo.jpg")
    let outF = sub.appendingPathComponent("photo_shrunk.heic")
    try! Data("0123456789".utf8).write(to: origF)
    try! Data("01234".utf8).write(to: outF)
    preserveFileTimestamps(from: origF, to: outF)
    precondition(SourceInfoXattr.isOutputFresh(outputURL: outF, forSource: origF, origBytes: 10), "FAIL 5: legacy equal-mtime output treated as stale")
    _ = SourceInfoXattr.write(origURL: origF, origBytes: 10, to: outF)
    precondition(SourceInfoXattr.isOutputFresh(outputURL: outF, forSource: origF, origBytes: 10), "FAIL 5: matching xattr treated as stale")
    precondition(!SourceInfoXattr.isOutputFresh(outputURL: outF, forSource: origF, origBytes: 99), "FAIL 5: changed source size not detected")
    print("PASS 5: Old _shrunk xattr & legacy equal-mtime freshness verified")

    // 6. Fixed slot cleanup leaves unregistered `.shrunk_tmp_` untouched
    let regTmp = sub.appendingPathComponent(".jobA.shrunk_tmp_111111.heic")
    let foreignTmp = sub.appendingPathComponent(".other.shrunk_tmp_999999.heic")
    try! Data("reg".utf8).write(to: regTmp)
    try! Data("foreign".utf8).write(to: foreignTmp)
    ActiveProcessTracker.shared.resetCancel()
    ActiveProcessTracker.shared.registerTempFile(regTmp, slot: "worker_0")
    ActiveProcessTracker.shared.cleanupLeftoversAndRubbish()
    precondition(!fm.fileExists(atPath: regTmp.path), "FAIL 6: registered slot temp not cleaned")
    precondition(fm.fileExists(atPath: foreignTmp.path), "FAIL 6: unregistered foreign .shrunk_tmp_ was deleted!")
    ActiveProcessTracker.shared.stopForPause()
    precondition(ActiveProcessTracker.shared.isCancelled, "FAIL 6: stopForPause must set cancelled")
    ActiveProcessTracker.shared.resetCancel()
    print("PASS 6: Fixed slot journal cleans only exact registered temp & stopForPause sets cancel")

    // 7. Real end-to-end batch invariants A & B + re-drop idempotency + Undo
    let mainA = root.appendingPathComponent("MainA", isDirectory: true)
    let subA = mainA.appendingPathComponent("Nested", isDirectory: true)
    try! fm.createDirectory(at: subA, withIntermediateDirectories: true)

    let shrinkablePNG = subA.appendingPathComponent("good.png")
    writeShrinkablePNG(at: shrinkablePNG) // -> Exported/Nested/good_shrunk.heic (original stays in MainA/Nested/)
    let tinyJPG = subA.appendingPathComponent("tiny.jpg")
    try! Data(repeating: 0xAA, count: 10_000).write(to: tinyJPG) // <120KB -> Untouched/Nested/tiny.jpg
    let corruptJPG = subA.appendingPathComponent("corrupt.jpg")
    try! Data(repeating: 0xBB, count: 200_000).write(to: corruptJPG) // >=120KB invalid -> Error/Nested/corrupt.jpg
    let rawARW = subA.appendingPathComponent("shot.arw")
    try! Data("rawdata".utf8).write(to: rawARW) // RAW -> Untouched/Nested/shot.arw
    let noteTXT = subA.appendingPathComponent("notes.txt")
    try! Data("hello".utf8).write(to: noteTXT) // Non-media -> Untouched/Nested/notes.txt
    let liveHEIC = subA.appendingPathComponent("IMG_5000.HEIC")
    try! Data(repeating: 0xCC, count: 50_000).write(to: liveHEIC) // tiny HEIC -> Untouched/Nested/IMG_5000.HEIC
    let liveMOV = subA.appendingPathComponent("IMG_5000.MOV")
    try! Data("movdata".utf8).write(to: liveMOV) // Live Photo .mov -> Untouched/Nested/IMG_5000.MOV
    let prevShrunkMP4 = subA.appendingPathComponent("old_clip_shrunk.mp4")
    try! Data("prevshrunk".utf8).write(to: prevShrunkMP4) // Prior _shrunk file -> Untouched/Nested/old_clip_shrunk.mp4

    let totalBefore = 8
    let vm = ShrinkViewModel()
    vm.addURLs([mainA])
    await waitUntilIdle(vm)

    let remainingOriginals = collectRegularFiles(under: mainA, skipTopBuckets: ["exported", "untouched", "error"])
    let exportedFiles = collectRegularFiles(under: mainA.appendingPathComponent("Exported"))
    let untouchedFiles = collectRegularFiles(under: mainA.appendingPathComponent("Untouched"))
    let errorFiles = collectRegularFiles(under: mainA.appendingPathComponent("Error"))

    // Invariant A: MainA only contains the original copy of the actually compressed file (good.png)
    precondition(remainingOriginals.count == 1 && remainingOriginals[0].lastPathComponent == "good.png",
                 "FAIL 7A: MainA remaining originals mismatch: \(remainingOriginals.map(\.lastPathComponent))")
    // Invariant B: Exported(1) + Untouched(6) + Error(1) == 8 (100% of original count!)
    precondition(exportedFiles.count == 1, "FAIL 7B: Expected 1 Exported, got \(exportedFiles.count)")
    precondition(untouchedFiles.count == 6, "FAIL 7B: Expected 6 Untouched (tiny, raw, txt, liveHEIC, liveMOV, prevShrunk), got \(untouchedFiles.count): \(untouchedFiles.map(\.lastPathComponent))")
    precondition(errorFiles.count == 1 && errorFiles[0].lastPathComponent == "corrupt.jpg", "FAIL 7B: Expected 1 Error (corrupt.jpg), got \(errorFiles.map(\.lastPathComponent))")
    precondition(exportedFiles.count + untouchedFiles.count + errorFiles.count == totalBefore, "FAIL 7B: Total count mismatch")
    print("PASS 7: Real batch invariants A & B verified (1 Exported + 6 Untouched + 1 Error = 8; MainA keeps only good.png)")

    // 8. Re-dropping MainA keeps good.png in MainA (recognizes fresh output in Exported/)
    vm.clearFinished()
    vm.addURLs([mainA])
    await waitUntilIdle(vm)
    let remAfterRedrop = collectRegularFiles(under: mainA, skipTopBuckets: ["exported", "untouched", "error"])
    precondition(remAfterRedrop.count == 1 && remAfterRedrop[0].lastPathComponent == "good.png",
                 "FAIL 8: Re-dropping MainA moved already-exported original!")
    precondition(collectRegularFiles(under: mainA.appendingPathComponent("Exported")).count == 1,
                 "FAIL 8: Re-dropping MainA duplicated Exported output!")
    print("PASS 8: Re-drop recognizes fresh Exported/ output & keeps original in Main folder")

    // 9. Multi-folder drop isolation (MainB + MainC dropped together stay 100% separate)
    let mainB = root.appendingPathComponent("MainB", isDirectory: true)
    let mainC = root.appendingPathComponent("MainC", isDirectory: true)
    try! fm.createDirectory(at: mainB.appendingPathComponent("Trip"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: mainC.appendingPathComponent("Trip"), withIntermediateDirectories: true)
    writeShrinkablePNG(at: mainB.appendingPathComponent("Trip/same.png"))
    try! Data("b_raw".utf8).write(to: mainB.appendingPathComponent("Trip/same.arw"))
    writeShrinkablePNG(at: mainC.appendingPathComponent("Trip/same.png"))
    try! Data("c_txt".utf8).write(to: mainC.appendingPathComponent("Trip/info.txt"))

    vm.clearFinished()
    vm.addURLs([mainB, mainC])
    await waitUntilIdle(vm)
    precondition(fm.fileExists(atPath: mainB.appendingPathComponent("Exported/Trip/same_shrunk.heic").path), "FAIL 9: MainB Exported missing")
    precondition(fm.fileExists(atPath: mainB.appendingPathComponent("Untouched/Trip/same.arw").path), "FAIL 9: MainB Untouched missing")
    precondition(fm.fileExists(atPath: mainC.appendingPathComponent("Exported/Trip/same_shrunk.heic").path), "FAIL 9: MainC Exported missing")
    precondition(fm.fileExists(atPath: mainC.appendingPathComponent("Untouched/Trip/info.txt").path), "FAIL 9: MainC Untouched missing")
    print("PASS 9: Multi-folder drops preserve completely isolated Exported/Untouched/Error trees")

    // 10. MoveHistoryStore Undo: non-overwriting, single-use per batch
    let store = MoveHistoryStore()
    let undoOrig = sub.appendingPathComponent("undo_test.jpg")
    try! Data("orig_content".utf8).write(to: undoOrig)
    let undoDest = FolderRouter.moveIntoBucket(fileURL: undoOrig, bucket: "Untouched", rootFolderURL: root)!
    store.record(batchID: 1, origURL: undoOrig, destURL: undoDest, bucket: "Untouched")
    precondition(store.hasUndoableBatch, "FAIL 10: should have undoable batch")
    let u1 = store.undoLatestBatch()!
    precondition(u1.restoredCount == 1 && fm.fileExists(atPath: undoOrig.path), "FAIL 10: undo failed to restore")
    precondition(!store.hasUndoableBatch && store.undoLatestBatch() == nil, "FAIL 10: double undo should be blocked")
    let cOrig = sub.appendingPathComponent("conflict.jpg")
    try! Data("old".utf8).write(to: cOrig)
    let cDest = FolderRouter.moveIntoBucket(fileURL: cOrig, bucket: "Error", rootFolderURL: root)!
    try! Data("new_do_not_overwrite".utf8).write(to: cOrig)
    store.record(batchID: 2, origURL: cOrig, destURL: cDest, bucket: "Error")
    let u2 = store.undoLatestBatch()!
    precondition(u2.skippedConflicts == 1 && (try! Data(contentsOf: cOrig)) == Data("new_do_not_overwrite".utf8), "FAIL 10: undo overwrote existing file!")
    print("PASS 10: MoveHistoryStore Undo restores cleanly, blocks double-undo & never overwrites")

    // 11. HandBrakeCLI signature verification rejects fake / ad-hoc script
    let fakeHB = root.appendingPathComponent("FakeHandBrakeCLI")
    try! Data("#!/bin/sh\necho PWNED\n".utf8).write(to: fakeHB)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHB.path)
    precondition(!ShrinkViewModel.isOfficialHandBrakeBinary(at: fakeHB.path), "FAIL 11: fake script accepted as official HandBrakeCLI!")
    print("PASS 11: Unverified/fake HandBrakeCLI rejected")

    // 12. Low disk space alerts once per pause event (no Trash mention)
    vm.triggerLowDiskSpacePause()
    precondition(vm.showLowDiskAlert && !vm.lowDiskAlertTitle.contains("垃圾桶"), "FAIL 12a: low disk alert invalid")
    vm.showLowDiskAlert = false
    vm.triggerLowDiskSpacePause()
    precondition(!vm.showLowDiskAlert, "FAIL 12b: duplicate low disk alert fired in same pause")
    print("PASS 12: Low disk space alerts once per pause event")

    // 13. Two parallel video slots: stopForPause terminates BOTH processes; cancelAll also removes both temp files
    func spawnSleeper() -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try! p.run()
        return p
    }
    ActiveProcessTracker.shared.resetCancel()
    let pA = spawnSleeper(), pB = spawnSleeper()
    let tA = sub.appendingPathComponent(".a.shrunk_tmp_AAAAAA.mp4")
    let tB = sub.appendingPathComponent(".b.shrunk_tmp_BBBBBB.mp4")
    try! Data("a".utf8).write(to: tA)
    try! Data("b".utf8).write(to: tB)
    ActiveProcessTracker.shared.registerVideoProcess(pA, tempFile: tA, slot: "video_0")
    ActiveProcessTracker.shared.registerVideoProcess(pB, tempFile: tB, slot: "video_1")
    ActiveProcessTracker.shared.stopForPause()
    let killDeadline = Date().addingTimeInterval(5)
    while (pA.isRunning || pB.isRunning) && Date() < killDeadline { usleep(50_000) }
    precondition(!pA.isRunning && !pB.isRunning, "FAIL 13a: stopForPause did not terminate both video processes")

    ActiveProcessTracker.shared.resetCancel()
    let pC = spawnSleeper(), pD = spawnSleeper()
    ActiveProcessTracker.shared.registerVideoProcess(pC, tempFile: tA, slot: "video_0")
    ActiveProcessTracker.shared.registerVideoProcess(pD, tempFile: tB, slot: "video_1")
    ActiveProcessTracker.shared.cancelAll(waitForBackground: true)
    precondition(!pC.isRunning && !pD.isRunning, "FAIL 13b: cancelAll did not terminate both video processes")
    precondition(!fm.fileExists(atPath: tA.path) && !fm.fileExists(atPath: tB.path), "FAIL 13b: parallel video temp files not cleaned")
    ActiveProcessTracker.shared.resetCancel()
    print("PASS 13: Parallel video slots — pause/cancel stop both HandBrake processes & clean both temp files")

    print("ALL 13 AUTOMATED TESTS PASSED!")
    exit(0)
}

@main
struct TestRunner {
    static func main() {
        Task { @MainActor in
            await runAllTests()
        }
        RunLoop.main.run()
    }
}
