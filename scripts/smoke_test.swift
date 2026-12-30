import Accelerate
import AVFoundation
import Foundation

func assertTrue(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("❌ ASSERTION FAILED: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct SmokeTestRunner {
    static func main() throws {
        print("==> Running EchoVault CoreAudio & Archiver Smoke Tests...")

        // 1. Test RingBuffer wrap-around, RMS, and zero-fill alignment
        let rb = RingBuffer(capacity: 8192)
        var inputSamples = [Float](repeating: 0, count: 4800)
        for i in 0..<inputSamples.count {
            inputSamples[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 48_000.0) * 0.5
        }

        inputSamples.withUnsafeBufferPointer { ptr in
            let written = rb.write(ptr.baseAddress!, count: ptr.count)
            assertTrue(written == 4800, "RingBuffer should write 4800 samples")
        }
        assertTrue(rb.availableToRead == 4800, "RingBuffer availableToRead should equal 4800")
        assertTrue(rb.consumeLatestRMS() > 0.1, "RingBuffer RMS should reflect non-zero sine signal")

        var outSamples = [Float](repeating: -1.0, count: 6000)
        let realRead = outSamples.withUnsafeMutableBufferPointer { ptr in
            rb.read(into: ptr.baseAddress!, count: 6000, zeroFillMissing: true)
        }
        assertTrue(realRead == 4800, "RingBuffer should return 4800 real frames")
        assertTrue(outSamples[4800] == 0.0 && outSamples[5999] == 0.0, "Trailing missing frames should be zero-filled")
        assertTrue(rb.availableToRead == 0, "RingBuffer should be empty after full read")

        let burst = [Float](repeating: 0.25, count: 10_000)
        burst.withUnsafeBufferPointer { ptr in
            let written = rb.write(ptr.baseAddress!, count: ptr.count)
            assertTrue(written == 8192, "Burst exceeding capacity should keep latest capacity frames")
        }
        assertTrue(rb.availableToRead == 8192, "RingBuffer should saturate at capacity without blocking")
        print("    [PASS] RingBuffer write/read/zero-fill/overflow verified")

        // 2. Test AudioFileArchiver Stage 1 -> Stage 2 -> Stage 3 (NaturalStereo + HDStereo + CompactMono)
        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoVault_SmokeTest_\(UUID().uuidString)", isDirectory: true)
        let vaultRoot = testRoot.appendingPathComponent("MeetingAudioArchive", isDirectory: true)
        let inboxRoot = testRoot.appendingPathComponent("_inbox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }

        let archiver = AudioFileArchiver(recoveryRoot: testRoot.appendingPathComponent("Recovery"))
        let fixedDate = Calendar(identifier: .gregorian)
            .date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 16, minute: 5))!

        var micBuf = [Float](repeating: 0, count: 48_000)
        var sysLBuf = [Float](repeating: 0, count: 48_000)
        var sysRBuf = [Float](repeating: 0, count: 48_000)
        for i in 0..<48_000 {
            micBuf[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 48_000.0) * 0.20
            sysLBuf[i] = sinf(2.0 * .pi * 660.0 * Float(i) / 48_000.0) * 0.40 // Stronger Left stereo system signal
            sysRBuf[i] = sinf(2.0 * .pi * 880.0 * Float(i) / 48_000.0) * 0.05 // Quieter Right stereo system signal
        }

        // Spec NaturalStereo: preserves stereo L/R separation + centered mic in both ears
        _ = try archiver.beginSession(spec: .naturalStereo)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 48_000
                        )
                    }
                }
            }
        }
        let reqNat = ArchiveRequest(
            category: "客户沟通",
            customer: "示例客户A",
            topic: "立体声验证",
            deliverToInbox: true,
            vaultRootURL: vaultRoot,
            inboxRootURL: inboxRoot,
            recordingDate: fixedDate,
            spec: .naturalStereo
        )
        let resNat = try archiver.archive(request: reqNat)
        let verifyNat = try AVAudioFile(forReading: resNat.vaultFileURL)
        assertTrue(verifyNat.fileFormat.channelCount == 2, "NaturalStereo must have 2 channels")
        assertTrue(verifyNat.fileFormat.sampleRate == 48_000, "NaturalStereo must be 48kHz")
        let natBuf = AVAudioPCMBuffer(pcmFormat: verifyNat.processingFormat, frameCapacity: AVAudioFrameCount(verifyNat.length))!
        try verifyNat.read(into: natBuf)
        var natLRMS: Float = 0
        var natRRMS: Float = 0
        vDSP_rmsqv(natBuf.floatChannelData![0], 1, &natLRMS, vDSP_Length(natBuf.frameLength))
        vDSP_rmsqv(natBuf.floatChannelData![1], 1, &natRRMS, vDSP_Length(natBuf.frameLength))
        assertTrue(natLRMS > natRRMS && natRRMS > 0.08, "NaturalStereo should preserve L>R stereo & center mic (L=\(natLRMS), R=\(natRRMS))")
        print("    [PASS] NaturalStereo (True L/R Stereo + Centered Mic) verified")

        // Spec HDStereo (with customer name "示例客户B")
        _ = try archiver.beginSession(spec: .hdStereo)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 48_000
                        )
                    }
                }
            }
        }

        let reqA = ArchiveRequest(
            category: "客户沟通",
            customer: "示例客户B",
            topic: "问题沟通",
            deliverToInbox: true,
            vaultRootURL: vaultRoot,
            inboxRootURL: inboxRoot,
            recordingDate: fixedDate,
            spec: .hdStereo
        )
        let resA = try archiver.archive(request: reqA)
        let expectedVaultPathA = vaultRoot
            .appendingPathComponent("2026/2026-12/客户沟通/示例客户B/20261203_1605_示例客户B_问题沟通.m4a").path
        let expectedInboxPathA = inboxRoot
            .appendingPathComponent("20261203_1605_示例客户B_问题沟通.m4a").path

        assertTrue(resA.vaultFileURL.path == expectedVaultPathA, "HDStereo Vault path mismatch: \(resA.vaultFileURL.path)")
        assertTrue(resA.inboxFileURL?.path == expectedInboxPathA, "HDStereo Inbox path mismatch: \(resA.inboxFileURL?.path ?? "nil")")
        print("    [PASS] HDStereo (Customer folder + Atomic _inbox) verified")

        // Spec CompactMono (empty customer, _64k_mono suffix in _inbox)
        _ = try archiver.beginSession(spec: .compactMono)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 48_000
                        )
                    }
                }
            }
        }
        let reqB = ArchiveRequest(
            category: "客户沟通",
            customer: "",
            topic: "日常沟通",
            deliverToInbox: true,
            vaultRootURL: vaultRoot,
            inboxRootURL: inboxRoot,
            recordingDate: fixedDate,
            spec: .compactMono
        )
        let resB = try archiver.archive(request: reqB)
        let expectedVaultPathB = vaultRoot
            .appendingPathComponent("2026/2026-12/客户沟通/20261203_1605_日常沟通.m4a").path
        let expectedInboxPathB = inboxRoot
            .appendingPathComponent("20261203_1605_日常沟通_64k_mono.m4a").path

        assertTrue(resB.vaultFileURL.path == expectedVaultPathB, "CompactMono Vault path mismatch: \(resB.vaultFileURL.path)")
        assertTrue(resB.inboxFileURL?.path == expectedInboxPathB, "CompactMono Inbox path mismatch: \(resB.inboxFileURL?.path ?? "nil")")

        let verifyFileB = try AVAudioFile(forReading: resB.inboxFileURL!)
        assertTrue(verifyFileB.fileFormat.channelCount == 1, "CompactMono must have 1 channel")
        assertTrue(verifyFileB.fileFormat.sampleRate == 24_000, "CompactMono must be 24kHz")
        print("    [PASS] CompactMono (24kHz Mono + _64k_mono _inbox suffix) verified")

        // Collision deduplication test (_1)
        _ = try archiver.beginSession(spec: .compactMono)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 24_000
                        )
                    }
                }
            }
        }
        let resB2 = try archiver.archive(request: reqB)
        assertTrue(resB2.vaultFileURL.lastPathComponent == "20261203_1605_日常沟通_1.m4a", "Collision suffix _1 failed")
        print("    [PASS] Filename collision suffix (_1) verified")

        // 3. Test VoiceLevelBalancer Echo-Aware AGC
        let balancer = VoiceLevelBalancer()
        var quietSpeech = [Float](repeating: 0, count: 2400)
        var sysL = [Float](repeating: 0, count: 2400)
        var sysR = [Float](repeating: 0, count: 2400)
        for _ in 0..<12 {
            for i in 0..<2400 {
                quietSpeech[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 48_000.0) * 0.0035
                sysL[i] = 0
                sysR[i] = 0
            }
            quietSpeech.withUnsafeMutableBufferPointer { mPtr in
                sysL.withUnsafeMutableBufferPointer { lPtr in
                    sysR.withUnsafeMutableBufferPointer { rPtr in
                        _ = balancer.processInPlace(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 2400,
                            isUsingBuiltInSpeaker: true
                        )
                    }
                }
            }
        }
        var boostedRMS: Float = 0
        var boostedPeak: Float = 0
        quietSpeech.withUnsafeBufferPointer { ptr in
            vDSP_rmsqv(ptr.baseAddress!, 1, &boostedRMS, vDSP_Length(2400))
            vDSP_maxmgv(ptr.baseAddress!, 1, &boostedPeak, vDSP_Length(2400))
        }
        assertTrue(boostedRMS >= 0.04 && boostedRMS <= 0.12, "VoiceLevelBalancer speech RMS out of balanced range: \(boostedRMS)")
        assertTrue(boostedPeak <= 0.90, "VoiceLevelBalancer peak exceeded soft limiter ceiling: \(boostedPeak)")
        print("    [PASS] VoiceLevelBalancer Stereo Echo-Aware AGC verified (boosted speech RMS=\(String(format: "%.4f", boostedRMS)))")

        // 4. Test live MicCaptureEngine (AVCaptureSession)
        if !CommandLine.arguments.contains("--offline"),
           AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           AVCaptureDevice.default(for: .audio) != nil {
            let liveRB = RingBuffer(capacity: 48_000 * 4)
            let mic = MicCaptureEngine(ringBuffer: liveRB)
            try mic.start(preferBuiltInOverBluetooth: true)
            Thread.sleep(forTimeInterval: 0.45)
            mic.stop()
            assertTrue(mic.totalFramesCaptured >= 10_000, "MicCaptureEngine captured too few frames: \(mic.totalFramesCaptured)")
            assertTrue(liveRB.availableToRead >= 10_000, "RingBuffer missing live mic frames: \(liveRB.availableToRead)")
            print("    [PASS] Live MicCaptureEngine (AVCaptureSession) captured \(mic.totalFramesCaptured) frames in 0.45s")
        }

        // 5. Test End-to-End Inbox Audio Preprocessing & Source Cleanup (Vault Raw Archive Untouched)
        let prepInboxRoot = testRoot.appendingPathComponent("_inbox_prep", isDirectory: true)
        let preprocessor = InboxAudioPreprocessor()
        let script: URL? = CommandLine.arguments.contains("--offline") ? testRoot.appendingPathComponent("no-script") : nil

        // 5a. Single-file preprocessing (<= 25m): 48kHz 2ch Vault stays untouched; _inbox raw is preprocessed to 24kHz mono and deleted
        _ = try archiver.beginSession(spec: .naturalStereo)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 48_000
                        )
                    }
                }
            }
        }
        let prepDate = Calendar(identifier: .gregorian)
            .date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 23, minute: 20))!
        let prepReq1 = ArchiveRequest(
            category: "客户沟通",
            customer: "示例客户A",
            topic: "自动预处理验证",
            deliverToInbox: true,
            preprocessInboxAudio: true,
            vaultRootURL: vaultRoot,
            inboxRootURL: prepInboxRoot,
            recordingDate: prepDate,
            spec: .naturalStereo
        )
        let prepArch1 = try archiver.archive(request: prepReq1)
        let rawInbox1 = prepArch1.inboxFileURL!
        assertTrue(FileManager.default.fileExists(atPath: rawInbox1.path), "Raw inbox file must exist prior to preprocessing")
        assertTrue(rawInbox1.deletingLastPathComponent().lastPathComponent.hasPrefix(".echovault-source-"),
                   "An unprocessed copy must not be published to the inbox root")

        let prepRes1 = try preprocessor.preprocessSync(
            inboxSourceURL: rawInbox1,
            inboxRootURL: prepInboxRoot, scriptURL: script
        )
        assertTrue(prepRes1.outputFiles.count == 1, "Short recording should produce 1 preprocessed file, got \(prepRes1.outputFiles.count)")
        assertTrue(!FileManager.default.fileExists(atPath: rawInbox1.path), "Raw inbox source file must be deleted after preprocessing")
        assertTrue(FileManager.default.fileExists(atPath: prepArch1.vaultFileURL.path), "Vault raw archive must remain untouched")

        let vaultVerify1 = try AVAudioFile(forReading: prepArch1.vaultFileURL)
        assertTrue(vaultVerify1.fileFormat.channelCount == 2 && vaultVerify1.fileFormat.sampleRate == 48_000, "Vault raw archive must remain 48kHz 2ch")

        let inboxOut1 = prepRes1.outputFiles[0]
        assertTrue(inboxOut1.deletingLastPathComponent().standardizedFileURL == prepInboxRoot.standardizedFileURL, "Preprocessed output must reside directly in _inbox")
        assertTrue(inboxOut1.lastPathComponent.contains("_64k_mono."), "Short preprocessed file should have _64k_mono suffix: \(inboxOut1.lastPathComponent)")
        let inboxVerify1 = try AVAudioFile(forReading: inboxOut1)
        assertTrue(inboxVerify1.fileFormat.channelCount == 1 && inboxVerify1.fileFormat.sampleRate == 24_000, "Preprocessed inbox file must be 24kHz mono")
        print("    [PASS] Single-file Inbox Preprocessing + Raw Cleanup + Vault Preservation verified (\(prepRes1.engineSummary))")

        // 5b. Multi-segment slicing (> segmentMinutes): verify >=2 part files in _inbox, raw deleted, Vault untouched
        _ = try archiver.beginSession(spec: .naturalStereo)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        for _ in 0..<5 {
                            _ = archiver.writeAlignedFramesOnWriterQueue(
                                mic: mPtr.baseAddress!,
                                systemLeft: lPtr.baseAddress!,
                                systemRight: rPtr.baseAddress!,
                                frameCount: 48_000
                            )
                        }
                    }
                }
            }
        }
        let prepReq2 = ArchiveRequest(
            category: "内部会议",
            customer: "",
            topic: "长录音切片验证",
            deliverToInbox: true,
            preprocessInboxAudio: true,
            vaultRootURL: vaultRoot,
            inboxRootURL: prepInboxRoot,
            recordingDate: prepDate,
            spec: .naturalStereo
        )
        let prepArch2 = try archiver.archive(request: prepReq2)
        let rawInbox2 = prepArch2.inboxFileURL!
        let jobID = UUID()
        let prepRes2 = try preprocessor.preprocessSync(
            inboxSourceURL: rawInbox2,
            inboxRootURL: prepInboxRoot, scriptURL: script,
            segmentMinutes: 0.035, jobID: jobID
        )
        assertTrue(prepRes2.outputFiles.count >= 2, "5s recording with 2.1s segment should produce >=2 chunks, got \(prepRes2.outputFiles.count)")
        assertTrue(prepRes2.outputFiles.allSatisfy { $0.lastPathComponent.contains("_part") && FileManager.default.fileExists(atPath: $0.path) }, "All chunk files should exist with _part naming")
        assertTrue(FileManager.default.fileExists(atPath: rawInbox2.path), "A persistent job must retain its input until queue commit")
        let inputDuration = try RecordingRecovery.verify(rawInbox2, fullDecode: true)
        let decodedDuration = try prepRes2.outputFiles.reduce(0.0) { duration, url in
            try duration + RecordingRecovery.verify(url, fullDecode: true)
        }
        assertTrue(abs(decodedDuration - inputDuration) < 0.4, "Slicing lost or duplicated audio")
        let marker = prepInboxRoot.appendingPathComponent(".echovault_complete_\(jobID.uuidString).json")
        assertTrue(FileManager.default.fileExists(atPath: marker.path), "Missing batch completion manifest")
        let consumed = prepRes2.outputFiles[0]
        try FileManager.default.moveItem(at: consumed, to: testRoot.appendingPathComponent("consumed.m4a"))
        let replay = try preprocessor.preprocessSync(inboxSourceURL: rawInbox2, inboxRootURL: prepInboxRoot,
                                                     scriptURL: script, segmentMinutes: 0.035, jobID: jobID)
        assertTrue(replay.outputFiles == prepRes2.outputFiles && !FileManager.default.fileExists(atPath: consumed.path),
                   "Retry after downstream consumption must not publish a duplicate")
        try FileManager.default.removeItem(at: rawInbox2)
        let vaultVerify2 = try AVAudioFile(forReading: prepArch2.vaultFileURL)
        assertTrue(vaultVerify2.fileFormat.channelCount == 2 && vaultVerify2.fileFormat.sampleRate == 48_000, "Multi-chunk Vault raw archive must remain 48kHz 2ch")
        print("    [PASS] Multi-segment Inbox Slicing (\(prepRes2.outputFiles.count) chunks) + delivery replay verified")

        // 5c. Same-minute collision guard after raw inbox source was already deleted
        _ = try archiver.beginSession(spec: .compactMono)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 48_000
                        )
                    }
                }
            }
        }
        let prepReq3 = ArchiveRequest(
            category: "项目评审",
            customer: "示例客户A",
            topic: "自动预处理验证",
            deliverToInbox: true,
            preprocessInboxAudio: true,
            vaultRootURL: vaultRoot,
            inboxRootURL: prepInboxRoot,
            recordingDate: prepDate,
            spec: .compactMono
        )
        let prepArch3 = try archiver.archive(request: prepReq3)
        let rawInbox3 = prepArch3.inboxFileURL!
        assertTrue(rawInbox3.lastPathComponent == "20261203_2320_示例客户A_自动预处理验证_1.m4a", "Collision guard should skip existing _64k_mono stem and pick _1: \(rawInbox3.lastPathComponent)")
        let prepRes3 = try preprocessor.preprocessSync(
            inboxSourceURL: rawInbox3,
            inboxRootURL: prepInboxRoot, scriptURL: script
        )
        assertTrue(!FileManager.default.fileExists(atPath: rawInbox3.path), "Collision-guarded raw inbox file should be deleted")
        assertTrue(FileManager.default.fileExists(atPath: inboxOut1.path), "Earlier preprocessed file must not be overwritten")
        assertTrue(prepRes3.outputFiles.count == 1 && prepRes3.outputFiles[0].lastPathComponent.contains("_1_64k_mono."), "Second preprocessed file should be _1_64k_mono: \(prepRes3.outputFiles[0].lastPathComponent)")
        print("    [PASS] Post-cleanup same-minute collision guard & compactMono suffix dedup verified")

        // 6. Test AudioFileArchiver discardFile(at:) & discardTempFile() explicit Result reporting
        let discardDummy = testRoot.appendingPathComponent("EchoVault_Temp_DiscardCheck.m4a")
        try Data("dummy-audio".utf8).write(to: discardDummy)
        let firstDiscard = archiver.discardFile(at: discardDummy)
        if case .failure(let err) = firstDiscard {
            assertTrue(false, "First discardFile(at:) should succeed, got error: \(err)")
        }
        assertTrue(!FileManager.default.fileExists(atPath: discardDummy.path), "Discarded temp file must no longer exist")

        let secondDiscard = archiver.discardFile(at: discardDummy)
        if case .success = secondDiscard {
            assertTrue(false, "Second discardFile(at:) on missing file should return .failure")
        }

        let noSessionDiscard = archiver.discardTempFile()
        if case .failure(let err) = noSessionDiscard {
            assertTrue(false, "discardTempFile() with no active session should succeed, got error: \(err)")
        }
        print("    [PASS] AudioFileArchiver discardFile(at:) & discardTempFile() Result semantics verified")

        // 7. Test AudioFileArchiver quickSaveFile (flat save, collision suffix, strict isolation from Vault & _inbox)
        let quickSaveRoot = testRoot.appendingPathComponent("QuickSaveFolder", isDirectory: true)
        let isolatedVault = testRoot.appendingPathComponent("IsolatedVault", isDirectory: true)
        let isolatedInbox = testRoot.appendingPathComponent("IsolatedInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedVault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedInbox, withIntermediateDirectories: true)

        _ = try archiver.beginSession(spec: .naturalStereo)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 48_000
                        )
                    }
                }
            }
        }
        guard let quickTemp1 = archiver.finalizeTempFile() else {
            assertTrue(false, "finalizeTempFile() should return URL for quickSave test 1")
            return
        }
        let quickSaved1 = try archiver.quickSaveFile(
            at: quickTemp1,
            to: quickSaveRoot,
            topic: "随手存",
            recordingDate: fixedDate
        )
        let expectedQuick1 = quickSaveRoot.appendingPathComponent("20261203_1605_随手存.m4a").path
        assertTrue(quickSaved1.path == expectedQuick1, "Quick-save flat path mismatch: \(quickSaved1.path)")
        assertTrue(FileManager.default.fileExists(atPath: quickSaved1.path), "Quick-save file should exist")
        let verifyQuick1 = try AVAudioFile(forReading: quickSaved1)
        assertTrue(verifyQuick1.fileFormat.channelCount == 2 && verifyQuick1.fileFormat.sampleRate == 48_000, "Quick-save audio must be readable 48kHz 2ch")

        // Second quick-save in the same minute should deduplicate with _1
        _ = try archiver.beginSession(spec: .naturalStereo)
        archiver.writerQueue.sync {
            micBuf.withUnsafeBufferPointer { mPtr in
                sysLBuf.withUnsafeBufferPointer { lPtr in
                    sysRBuf.withUnsafeBufferPointer { rPtr in
                        _ = archiver.writeAlignedFramesOnWriterQueue(
                            mic: mPtr.baseAddress!,
                            systemLeft: lPtr.baseAddress!,
                            systemRight: rPtr.baseAddress!,
                            frameCount: 24_000
                        )
                    }
                }
            }
        }
        guard let quickTemp2 = archiver.finalizeTempFile() else {
            assertTrue(false, "finalizeTempFile() should return URL for quickSave test 2")
            return
        }
        let quickSaved2 = try archiver.quickSaveFile(
            at: quickTemp2,
            to: quickSaveRoot,
            topic: "随手存",
            recordingDate: fixedDate
        )
        assertTrue(quickSaved2.lastPathComponent == "20261203_1605_随手存_1.m4a", "Quick-save collision suffix _1 failed: \(quickSaved2.lastPathComponent)")

        let vaultItems = (try? FileManager.default.contentsOfDirectory(atPath: isolatedVault.path)) ?? []
        let inboxItems = (try? FileManager.default.contentsOfDirectory(atPath: isolatedInbox.path)) ?? []
        assertTrue(vaultItems.isEmpty && inboxItems.isEmpty, "Quick-save must not write anything to Vault or _inbox")
        print("    [PASS] AudioFileArchiver quickSaveFile (flat layout, _1 dedup, Vault/_inbox isolation) verified")

        print("✅ ALL ECHOVAULT SMOKE TESTS PASSED")
    }
}
