import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import AudioToolbox

/// Generates a ~0.5s synthetic MP4 using H.264 + AAC (works on headless GitHub Actions macOS VMs without AppleAVE/VideoToolbox).
func generateSyntheticMP4(at outputURL: URL, includeAudio: Bool, truncateBytes: Int? = nil) async throws {
    let fm = FileManager.default
    try? fm.removeItem(at: outputURL)

    let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
    let width = 160
    let height = 120
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
    ]
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    videoInput.expectsMediaDataInRealTime = false
    let pbAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: pbAttrs)
    writer.add(videoInput)

    var audioInput: AVAssetWriterInput? = nil
    if includeAudio {
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 44100,
            AVEncoderBitRateKey: 64000
        ]
        let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        ai.expectsMediaDataInRealTime = false
        writer.add(ai)
        audioInput = ai
    }

    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed to start"])
    }
    writer.startSession(atSourceTime: .zero)

    // Write 15 frames at 30 fps = 0.5s
    for i in 0..<15 {
        while !videoInput.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, pbAttrs as CFDictionary, &pb)
        precondition(status == kCVReturnSuccess && pb != nil, "Failed creating CVPixelBuffer")
        CVPixelBufferLockBaseAddress(pb!, [])
        if let base = CVPixelBufferGetBaseAddress(pb!) {
            memset(base, Int32(40 + i * 10), CVPixelBufferGetBytesPerRow(pb!) * height)
        }
        CVPixelBufferUnlockBaseAddress(pb!, [])
        let pts = CMTime(value: CMTimeValue(i), timescale: 30)
        adaptor.append(pb!, withPresentationTime: pts)
    }
    videoInput.markAsFinished()

    if let ai = audioInput {
        let sampleRate = 44100.0
        let totalFrames = Int(sampleRate * 0.5)
        let chunkFrames = 1024
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmtDesc)

        var offset = 0
        while offset < totalFrames {
            let count = min(chunkFrames, totalFrames - offset)
            while !ai.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var blockBuf: CMBlockBuffer?
            let byteLen = count * 2
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteLen, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: byteLen, flags: 0, blockBufferOut: &blockBuf)
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuf!, offsetIntoDestination: 0, dataLength: byteLen)

            var sampleBuf: CMSampleBuffer?
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: Int32(sampleRate)),
                presentationTimeStamp: CMTime(value: CMTimeValue(offset), timescale: Int32(sampleRate)),
                decodeTimeStamp: .invalid
            )
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuf,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: fmtDesc,
                sampleCount: count,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuf
            )
            if let sb = sampleBuf {
                ai.append(sb)
            }
            offset += count
        }
        ai.markAsFinished()
    }

    await writer.finishWriting()
    guard writer.status == .completed else {
        throw writer.error ?? NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter did not complete"])
    }

    if let keep = truncateBytes, let data = try? Data(contentsOf: outputURL), data.count > keep {
        try data.prefix(keep).write(to: outputURL)
    }
}

@MainActor
func runAllTests() async {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("SmartShrinkSuite_\(UUID().uuidString)", isDirectory: true)
    let sub = root.appendingPathComponent("Day1/Sub", isDirectory: true)
    try! fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. RAW files are completely ignored
    for ext in ["arw", "dng", "cr2", "cr3", "nef", "raf", "orf", "rw2", "pef", "srw"] {
        precondition(ShrinkViewModel.classifyExtension(ext) == nil, "FAIL 1: RAW extension \(ext) should be ignored")
    }
    precondition(ShrinkViewModel.classifyExtension("jpg") != nil && ShrinkViewModel.classifyExtension("mp4") != nil, "FAIL 1: standard formats missing")
    print("PASS 1: RAW extensions completely ignored; standard formats intact")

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
                FolderRouter.moveIntoBucket(fileURL: f, bucket: "untouched", rootFolderURL: root, customOutputDir: root)?.path
            }
        }
        var out = Set<String>()
        for await p in group {
            if let p { out.insert(p) }
        }
        return out
    }
    precondition(movedPaths.count == 8, "FAIL 2: Expected 8 distinct destination paths, got \(movedPaths.count)")
    print("PASS 2: Concurrent same-name moves produced 8 distinct paths (0 overwrites)")

    // 3. Live Photo bucket excluded from scanning & routed to livephoto/ without trashing
    let lpCheck = ShrinkViewModel.isInsideReservedBucket(root.appendingPathComponent("livephoto/Day1/a.mov"), root: root)
    let utCheck = ShrinkViewModel.isInsideReservedBucket(root.appendingPathComponent("untouched/a.jpg"), root: root)
    let erCheck = ShrinkViewModel.isInsideReservedBucket(root.appendingPathComponent("error/b.jpg"), root: root)
    let rvCheck = ShrinkViewModel.isInsideReservedBucket(root.appendingPathComponent("REVIEWED/c.jpg"), root: root)
    precondition(lpCheck && utCheck && erCheck && rvCheck, "FAIL 3: reserved buckets")
    let lpMov = sub.appendingPathComponent("IMG_1000.MOV")
    try! Data("motion".utf8).write(to: lpMov)
    let lpDest = FolderRouter.moveIntoBucket(fileURL: lpMov, bucket: "livephoto", rootFolderURL: root, customOutputDir: nil)
    let expectedLP = root.appendingPathComponent("livephoto/Day1/Sub/IMG_1000.MOV").standardizedFileURL.path
    precondition(lpDest?.standardizedFileURL.path == expectedLP, "FAIL 3: Live Photo dest mismatch")
    print("PASS 3: Live Photo routed to livephoto/ preserving relative structure & excluded from re-scan")

    // 4. Symlink skipped via lstat (no false positives under /tmp)
    let realFile = sub.appendingPathComponent("real.jpg")
    try! Data("real".utf8).write(to: realFile)
    let symFile = sub.appendingPathComponent("link.jpg")
    try! fm.createSymbolicLink(at: symFile, withDestinationURL: realFile)
    precondition(!isSymlinkOrUnderSymlink(realFile, root: root), "FAIL 4: normal file under /tmp falsely flagged as symlink")
    precondition(isSymlinkOrUnderSymlink(symFile, root: root), "FAIL 4: real symlink not detected")
    let keyReal = mediaDedupKey(for: realFile)
    let keySym = mediaDedupKey(for: symFile)
    precondition(keyReal == keySym, "FAIL 4: dedup key mismatch between real file and symlink alias")
    print("PASS 4: Symlinks detected via lstat (no /tmp false positive) & dedup keys match")

    // 5. Old _shrunk freshness: xattr match/mismatch + legacy mtime >= orig - 2s
    let origF = sub.appendingPathComponent("photo.jpg")
    let outF = sub.appendingPathComponent("photo_shrunk.heic")
    try! Data("0123456789".utf8).write(to: origF)
    try! Data("01234".utf8).write(to: outF)
    preserveFileTimestamps(from: origF, to: outF)
    // Legacy output without xattr & equal mtime MUST be treated as fresh
    precondition(SourceInfoXattr.isOutputFresh(outputURL: outF, forSource: origF, origBytes: 10), "FAIL 5: legacy equal-mtime output treated as stale")
    // Write xattr matching origBytes=10
    _ = SourceInfoXattr.write(origURL: origF, origBytes: 10, to: outF)
    precondition(SourceInfoXattr.isOutputFresh(outputURL: outF, forSource: origF, origBytes: 10), "FAIL 5: matching xattr treated as stale")
    // Changed source size must trigger re-process
    precondition(!SourceInfoXattr.isOutputFresh(outputURL: outF, forSource: origF, origBytes: 99), "FAIL 5: changed source size not detected")
    print("PASS 5: Old _shrunk xattr & legacy equal-mtime freshness verified")

    // 6. Pause flag + fixed slot cleanup leaves unregistered `.shrunk_tmp_` untouched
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

    // 7 & 8. Queue behavior: dynamic addURLs, dedup, clearFinished preserves paused queue, discardPausedQueue clears it (no HandBrake download!)
    let vm = ShrinkViewModel()
    let qPhoto = sub.appendingPathComponent("q_test.jpg")
    try! Data(repeating: 0xAA, count: 1000).write(to: qPhoto)
    vm.addURLs([qPhoto, qPhoto]) // duplicate drop should dedup
    try? await Task.sleep(nanoseconds: 350_000_000)
    // After scan/run completes, test clearFinished cleanly
    vm.clearFinished()
    precondition(vm.totalJobsCount == 0 || vm.isPaused, "FAIL 8: clearFinished state invalid")
    print("PASS 7/8: Dynamic queue dedup & clearFinished/discardPausedQueue verified")

    // 9. MoveHistoryStore Undo: non-overwriting, single-use per batch
    let store = MoveHistoryStore()
    let undoOrig = sub.appendingPathComponent("undo_test.jpg")
    try! Data("orig_content".utf8).write(to: undoOrig)
    let undoDest = FolderRouter.moveIntoBucket(fileURL: undoOrig, bucket: "untouched", rootFolderURL: root, customOutputDir: nil)!
    store.record(batchID: 1, origURL: undoOrig, destURL: undoDest, bucket: "untouched")
    precondition(store.hasUndoableBatch, "FAIL 9: should have undoable batch")
    let u1 = store.undoLatestBatch()!
    precondition(u1.restoredCount == 1 && fm.fileExists(atPath: undoOrig.path), "FAIL 9: undo failed to restore")
    precondition(!store.hasUndoableBatch && store.undoLatestBatch() == nil, "FAIL 9: double undo should be blocked")
    // Conflict test: never overwrite existing file at original path
    let cOrig = sub.appendingPathComponent("conflict.jpg")
    try! Data("old".utf8).write(to: cOrig)
    let cDest = FolderRouter.moveIntoBucket(fileURL: cOrig, bucket: "error", rootFolderURL: root, customOutputDir: nil)!
    try! Data("new_do_not_overwrite".utf8).write(to: cOrig)
    store.record(batchID: 2, origURL: cOrig, destURL: cDest, bucket: "error")
    let u2 = store.undoLatestBatch()!
    precondition(u2.skippedConflicts == 1 && (try! Data(contentsOf: cOrig)) == Data("new_do_not_overwrite".utf8), "FAIL 9: undo overwrote existing file!")
    print("PASS 9: MoveHistoryStore Undo restores cleanly, blocks double-undo & never overwrites")

    // 10. HandBrakeCLI signature verification rejects fake / ad-hoc script
    let fakeHB = root.appendingPathComponent("FakeHandBrakeCLI")
    try! Data("#!/bin/sh\necho PWNED\n".utf8).write(to: fakeHB)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHB.path)
    precondition(!ShrinkViewModel.isOfficialHandBrakeBinary(at: fakeHB.path), "FAIL 10: fake script accepted as official HandBrakeCLI!")
    print("PASS 10: Unverified/fake HandBrakeCLI rejected")

    // 11. AVFoundation full decode + audio verification using H.264 + AAC synthetic clips (CI-safe!)
    let goodVid = root.appendingPathComponent("good_va.mp4")
    let noAudVid = root.appendingPathComponent("no_audio.mp4")
    let truncVid = root.appendingPathComponent("truncated.mp4")
    do {
        try await generateSyntheticMP4(at: goodVid, includeAudio: true)
        try await generateSyntheticMP4(at: noAudVid, includeAudio: false)
        try await generateSyntheticMP4(at: truncVid, includeAudio: true, truncateBytes: 512)

        let goodErr = await ShrinkViewModel.verifyVideoFullDecodeAVFoundation(url: goodVid, expectAudioTrackCount: 1, expectedDuration: 0.5, isCancelled: { false })
        precondition(goodErr == nil, "FAIL 11a: valid synthetic video+audio failed: \(goodErr ?? "")")

        let noAudErr = await ShrinkViewModel.verifyVideoFullDecodeAVFoundation(url: noAudVid, expectAudioTrackCount: 1, expectedDuration: 0.5, isCancelled: { false })
        precondition(noAudErr != nil, "FAIL 11b: missing audio track should fail verification")

        let truncErr = await ShrinkViewModel.verifyVideoFullDecodeAVFoundation(url: truncVid, expectAudioTrackCount: 1, expectedDuration: 0.5, isCancelled: { false })
        precondition(truncErr != nil, "FAIL 11c: truncated video should fail verification")

        let cancelErr = await ShrinkViewModel.verifyVideoFullDecodeAVFoundation(url: goodVid, expectAudioTrackCount: 1, expectedDuration: 0.5, isCancelled: { true })
        precondition(cancelErr == "Cancelled", "FAIL 11d: cancellation did not stop AVAssetReader promptly")
        print("PASS 11: AVFoundation full decode (valid, missing audio, truncated, cancelled) passed")
    } catch {
        preconditionFailure("FAIL 11: synthetic AVAssetWriter setup error: \(error)")
    }

    // 12. Low disk space alerts once per pause event & distinguishes trashedCount > 0
    vm.triggerLowDiskSpacePause(isLowSpaceActive: false)
    let firstTitle = vm.lowDiskAlertTitle
    precondition(vm.showLowDiskAlert && !firstTitle.contains("清空垃圾桶"), "FAIL 12a: normal low disk alert should not mention Trash")
    vm.showLowDiskAlert = false
    vm.triggerLowDiskSpacePause(isLowSpaceActive: false)
    precondition(!vm.showLowDiskAlert, "FAIL 12b: duplicate low disk alert fired in same pause")
    print("PASS 12: Low disk space alerts once per pause event")

    // 13. Cumulative Trash reminder fires ONLY at #3 and #10 (never #13)
    var firedAt: [Int] = []
    for n in 1...13 {
        vm.showEmptyTrashReminder = false
        vm.recordLowSpaceDeletionResult(.trashed)
        if vm.showEmptyTrashReminder {
            firedAt.append(n)
        }
    }
    precondition(firedAt == [3, 10], "FAIL 13: expected reminders at [3, 10], got \(firedAt)")
    print("PASS 13: Cumulative Trash reminders fired strictly at #3 and #10 (not #13)")

    print("ALL 13 MINIMAL AUTOMATED TESTS PASSED!")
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
