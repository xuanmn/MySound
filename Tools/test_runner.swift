import Foundation
import CoreAudio

// Test harness for MySound core engine, DSP layouts, off-main Swift 6 concurrency safety,
// thread safety, device icons, and updater validation.

func testVolumeStoreLocking() {
    print("[TEST] testVolumeStoreLocking...")
    let store = VolumeStore(userDefaults: UserDefaults(suiteName: "com.xuanmn.mysound.test.lock.\(UUID().uuidString)")!)
    assert(!store.hasNonUnityEntries, "Empty store should report no non-unity entries")
    assert(store.getExplicit(1234) == nil, "Explicit volume should be nil before setting")
    store.set(1234, 0.75)
    assert(store.hasNonUnityEntries, "Store with 0.75 volume should report non-unity entries")
    assert(abs((store.getExplicit(1234) ?? 0) - 0.75) < 0.001, "Explicit volume should match 0.75")
    assert(abs(store.get(1234) - 0.75) < 0.001, "Volume should match 0.75")

    assert(store.getPreMuteVolume(1234) == nil, "Pre-mute volume should be nil initially")
    store.setPreMuteVolume(1234, 0.8)
    store.setPreMuteVolume(1234, 0.0) // Muting should not overwrite pre-mute volume
    assert(abs((store.getPreMuteVolume(1234) ?? 0) - 0.8) < 0.001, "Pre-mute volume should remain 0.8")

    store.remove(1234)
    assert(!store.hasNonUnityEntries, "Store should report no non-unity entries after removal")
    assert(store.getExplicit(1234) == nil, "Explicit volume should be nil after removal")
    assert(store.getPreMuteVolume(1234) == nil, "Pre-mute volume should be nil after removal")
    assert(abs(store.get(1234) - 1.0) < 0.001, "Default volume should be 1.0 after removal")
    print("  ✅ Passed testVolumeStoreLocking")
}

func testAudioActivityTrackerLocking() {
    print("[TEST] testAudioActivityTrackerLocking...")
    let tracker = AudioActivityTracker()
    assert(!tracker.isAudioActive(for: 5678), "Should not be active before recording")
    tracker.recordActivity(for: 5678)
    assert(tracker.isAudioActive(for: 5678), "Should be active after recording")
    assert(!tracker.isAudioActive(for: 5678, window: -1.0), "Negative window should safely return false")
    tracker.remove(pid: 5678)
    assert(!tracker.isAudioActive(for: 5678), "Should not be active after removal")
    print("  ✅ Passed testAudioActivityTrackerLocking")
}

func testAudioActivityTrackerPrune() {
    print("[TEST] testAudioActivityTrackerPrune...")
    let tracker = AudioActivityTracker()
    tracker.recordActivity(for: 111)
    usleep(20_000)
    tracker.recordActivity(for: 222)
    tracker.prune(olderThan: 0.01)
    assert(!tracker.isAudioActive(for: 111, window: 1000), "Stale entry should be pruned")
    assert(tracker.isAudioActive(for: 222, window: 1000), "Fresh entry should survive pruning")
    print("  ✅ Passed testAudioActivityTrackerPrune")
}

func testVolumeStorePersistence() {
    print("[TEST] testVolumeStorePersistence...")
    let testSuite = "com.xuanmn.mysound.test.\(UUID().uuidString)"
    let testDefaults = UserDefaults(suiteName: testSuite)!
    let store1 = VolumeStore(userDefaults: testDefaults)

    assert(store1.getPersistentVolume(for: "com.spotify.client") == nil, "Initial persistent volume should be nil")

    store1.setPersistentVolume(for: "com.spotify.client", volume: 0.65)
    assert(abs((store1.getPersistentVolume(for: "com.spotify.client") ?? 0) - 0.65) < 0.001, "Stored persistent volume should be 0.65")

    // Persist muted state (0.0) alongside companion pre-mute volume across instances
    store1.setPersistentPreMuteVolume(for: "com.spotify.client", volume: 0.65)
    store1.setPersistentPreMuteVolume(for: "com.spotify.client", volume: 0.0) // 0 must not overwrite pre-mute level
    store1.setPersistentVolume(for: "com.spotify.client", volume: 0.0)
    assert(abs((store1.getPersistentVolume(for: "com.spotify.client") ?? 1.0) - 0.0) < 0.001, "Muted 0.0 must persist")
    assert(abs((store1.getPersistentPreMuteVolume(for: "com.spotify.client") ?? 0) - 0.65) < 0.001, "Pre-mute volume must remain 0.65")

    // Create a new store instance with same defaults to verify cross-instance persistence (relaunch survival)
    let store2 = VolumeStore(userDefaults: testDefaults)
    assert(abs((store2.getPersistentVolume(for: "com.spotify.client") ?? 1.0) - 0.0) < 0.001, "Separate store instance should read persisted muted 0.0")
    assert(abs((store2.getPersistentPreMuteVolume(for: "com.spotify.client") ?? 0) - 0.65) < 0.001, "Separate store instance should read persisted pre-mute 0.65")
    testDefaults.removePersistentDomain(forName: testSuite)
    print("  ✅ Passed testVolumeStorePersistence")
}

func testTapControlAndConcurrency() {
    print("[TEST] testTapControlAndConcurrency...")
    let control = TapControl(gain: 0.42)
    assert(abs(control.gain - 0.42) < 0.001, "Initial gain should match 0.42")
    control.gain = 0.85
    assert(abs(control.gain - 0.85) < 0.001, "Updated gain should match 0.85")

    assert(!control.isAudioActive(window: 1.0), "Should not be active before recording")
    control.recordActivity()
    assert(control.isAudioActive(window: 1.0), "Should be active immediately after recording")
    assert(!control.isAudioActive(window: -5.0), "Negative window must not trap and should return false")

    // Concurrent multi-thread stress test on TapControl, VolumeStore, and AudioActivityTracker
    let store = VolumeStore()
    let tracker = AudioActivityTracker()
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "com.xuanmn.mysound.test.concurrent", attributes: .concurrent)

    for worker in 0..<4 {
        group.enter()
        queue.async {
            for i in 0..<2_000 {
                let g = Float(i % 100) / 100.0
                if worker % 2 == 0 {
                    control.gain = g
                    store.set(pid_t(worker + 1), g)
                    tracker.recordActivity(for: pid_t(worker + 1))
                } else {
                    _ = control.gain
                    control.recordActivity()
                    _ = control.isAudioActive(window: 1.0)
                    _ = store.get(pid_t(worker))
                    _ = tracker.isAudioActive(for: pid_t(worker))
                }
            }
            group.leave()
        }
    }
    group.wait()
    print("  ✅ Passed testTapControlAndConcurrency")
}

/// Helper to build a temporary AudioBufferList and pass a zero-overhead `UnsafeBufferPointer<AudioBuffer>`
/// view (matching the exact `AudioDSP.audioBuffers(from:)` path used inside `mySoundAudioDeviceIOProc`).
func withAudioBufferList(
    buffers: [AudioBuffer],
    _ body: (UnsafePointer<AudioBufferList>, UnsafeMutablePointer<AudioBufferList>, UnsafeBufferPointer<AudioBuffer>) -> Void
) {
    let abl = AudioBufferList.allocate(maximumBuffers: max(1, buffers.count))
    defer { free(abl.unsafeMutablePointer) }
    abl.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(buffers.count)
    for (idx, buf) in buffers.enumerated() {
        abl[idx] = buf
    }
    let view = AudioDSP.audioBuffers(from: abl.unsafePointer)
    body(abl.unsafePointer, abl.unsafeMutablePointer, view)
}

func withAudioBufferList(
    buffers: [AudioBuffer],
    _ body: (UnsafeBufferPointer<AudioBuffer>) -> Void
) {
    withAudioBufferList(buffers: buffers) { _, _, view in
        body(view)
    }
}

func testAudioDSPAllLayouts() {
    print("[TEST] testAudioDSPAllLayouts...")

    // 1. Strict Float32 Linear PCM ASBD validation
    let validNI = AudioStreamBasicDescription(
        mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
    )
    assert(AudioStreamLayout.isFloat32LinearPCM(validNI), "Valid non-interleaved Float32 PCM must pass")

    let validInterleaved = AudioStreamBasicDescription(
        mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
    )
    assert(AudioStreamLayout.isFloat32LinearPCM(validInterleaved), "Valid interleaved Float32 PCM must pass")

    var badInt16 = validInterleaved
    badInt16.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
    badInt16.mBitsPerChannel = 16
    assert(!AudioStreamLayout.isFloat32LinearPCM(badInt16), "Int16 PCM must be rejected")

    var badBigEndian = validNI
    badBigEndian.mFormatFlags |= kAudioFormatFlagIsBigEndian
    assert(!AudioStreamLayout.isFloat32LinearPCM(badBigEndian), "Big-endian Float32 must be rejected")

    var badPadded = validInterleaved
    badPadded.mBytesPerFrame = 12
    assert(!AudioStreamLayout.isFloat32LinearPCM(badPadded), "Unpacked/padded Float32 must be rejected")

    var badZeroCh = validNI
    badZeroCh.mChannelsPerFrame = 0
    assert(!AudioStreamLayout.isFloat32LinearPCM(badZeroCh), "Zero-channel ASBD must be rejected")

    // 2. Case 1: Non-interleaved stereo -> Non-interleaved stereo + trailing channel zeroing + mono dup
    var inL: [Float] = [1.0, 0.5, -0.5, 0.25]
    var inR: [Float] = [0.4, -0.8, 0.2, 0.0]
    var niOut0: [Float] = [9, 9, 9, 9]
    var niOut1: [Float] = [9, 9, 9, 9]
    var niOut2: [Float] = [9, 9, 9, 9]
    inL.withUnsafeMutableBufferPointer { lPtr in
        inR.withUnsafeMutableBufferPointer { rPtr in
            niOut0.withUnsafeMutableBufferPointer { o0 in
                niOut1.withUnsafeMutableBufferPointer { o1 in
                    niOut2.withUnsafeMutableBufferPointer { o2 in
                        let inBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: rPtr.baseAddress)
                        ]
                        let outBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: o0.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: o1.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: o2.baseAddress)
                        ]
                        withAudioBufferList(buffers: inBufs) { inputs in
                            withAudioBufferList(buffers: outBufs) { outputs in
                                let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: .defaultNonInterleavedStereo, gain: 0.5)
                                assert(active, "NI->NI active check failed")
                            }
                        }
                    }
                }
            }
        }
    }
    assert(abs(niOut0[0] - 0.5) < 0.0001 && abs(niOut1[1] - (-0.4)) < 0.0001, "NI->NI sample mismatch")
    assert(niOut2 == [0, 0, 0, 0], "NI->NI trailing channel must be zeroed")

    // Mono non-interleaved -> Stereo non-interleaved duplication
    niOut0 = [9, 9, 9, 9]
    niOut1 = [9, 9, 9, 9]
    inL.withUnsafeMutableBufferPointer { lPtr in
        niOut0.withUnsafeMutableBufferPointer { o0 in
            niOut1.withUnsafeMutableBufferPointer { o1 in
                let inBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress)]
                let outBufs = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: o0.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: o1.baseAddress)
                ]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        _ = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: .defaultNonInterleavedStereo, gain: 0.5)
                    }
                }
            }
        }
    }
    assert(niOut0 == niOut1 && abs(niOut1[0] - 0.5) < 0.0001, "Mono NI must duplicate cleanly to L and R")

    // 3. Case 2: Interleaved stereo -> Interleaved stereo AND Interleaved stereo -> Interleaved 4-ch
    var interleavedIn: [Float] = [0.8, -0.4, 0.2, 0.6]
    var interleavedOut2: [Float] = [9, 9, 9, 9]
    var interleavedOut4: [Float] = [9, 9, 9, 9, 9, 9, 9, 9]
    let iToIFormat = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2)
    )
    interleavedIn.withUnsafeMutableBufferPointer { inPtr in
        interleavedOut2.withUnsafeMutableBufferPointer { o2 in
            interleavedOut4.withUnsafeMutableBufferPointer { o4 in
                let inBufs = [AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: inPtr.baseAddress)]
                let out2Bufs = [AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: o2.baseAddress)]
                let out4Bufs = [AudioBuffer(mNumberChannels: 4, mDataByteSize: 32, mData: o4.baseAddress)]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: out2Bufs) { outputs in
                        // Also test asymmetric runtime override: format says NI, runtime buffer says interleaved 2-ch
                        let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: .defaultNonInterleavedStereo, gain: 0.5)
                        assert(active, "I->I override active check failed")
                    }
                    withAudioBufferList(buffers: out4Bufs) { outputs in
                        _ = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: iToIFormat, gain: 0.5)
                    }
                }
            }
        }
    }
    assert(abs(interleavedOut2[0] - 0.4) < 0.0001 && abs(interleavedOut2[1] - (-0.2)) < 0.0001 && abs(interleavedOut2[3] - 0.3) < 0.0001, "I->I 2-ch mismatch")
    assert(abs(interleavedOut4[0] - 0.4) < 0.0001 && abs(interleavedOut4[1] - (-0.2)) < 0.0001 && interleavedOut4[2] == 0 && interleavedOut4[3] == 0 && interleavedOut4[6] == 0 && interleavedOut4[7] == 0, "I->I 4-ch trailing channels must be zeroed")

    // 4. Case 3: Non-interleaved stereo -> Interleaved stereo
    var outInterleaved: [Float] = [9, 9, 9, 9, 9, 9, 9, 9]
    let niToIFormat = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2)
    )
    inL.withUnsafeMutableBufferPointer { lPtr in
        inR.withUnsafeMutableBufferPointer { rPtr in
            outInterleaved.withUnsafeMutableBufferPointer { oPtr in
                let inBufs = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(lPtr.count * 4), mData: lPtr.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rPtr.count * 4), mData: rPtr.baseAddress)
                ]
                let outBufs = [AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(oPtr.count * 4), mData: oPtr.baseAddress)]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: niToIFormat, gain: 0.5)
                        assert(active, "Non-silent input must report active audio")
                    }
                }
            }
        }
    }
    let expectedInterleaved: [Float] = [0.5, 0.2, 0.25, -0.4, -0.25, 0.1, 0.125, 0.0]
    for i in 0..<expectedInterleaved.count {
        assert(abs(outInterleaved[i] - expectedInterleaved[i]) < 0.0001, "NI->I sample \(i) mismatch")
    }

    // 5. Case 4: Interleaved stereo -> Non-interleaved 4-channel USB interface
    var outCh0: [Float] = [9, 9]
    var outCh1: [Float] = [9, 9]
    var outCh2: [Float] = [9, 9]
    var outCh3: [Float] = [9, 9]
    let iToNI4Format = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 4)
    )
    interleavedIn.withUnsafeMutableBufferPointer { inPtr in
        outCh0.withUnsafeMutableBufferPointer { c0 in
            outCh1.withUnsafeMutableBufferPointer { c1 in
                outCh2.withUnsafeMutableBufferPointer { c2 in
                    outCh3.withUnsafeMutableBufferPointer { c3 in
                        let inBufs = [AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(inPtr.count * 4), mData: inPtr.baseAddress)]
                        let outBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: c0.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: c1.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: c2.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: c3.baseAddress)
                        ]
                        withAudioBufferList(buffers: inBufs) { inputs in
                            withAudioBufferList(buffers: outBufs) { outputs in
                                let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: iToNI4Format, gain: 0.5)
                                assert(active, "Interleaved input must report active audio")
                            }
                        }
                    }
                }
            }
        }
    }
    assert(abs(outCh0[0] - 0.4) < 0.0001 && abs(outCh0[1] - 0.1) < 0.0001, "Ch0 mismatch")
    assert(abs(outCh1[0] - (-0.2)) < 0.0001 && abs(outCh1[1] - 0.3) < 0.0001, "Ch1 mismatch")
    assert(outCh2 == [0, 0] && outCh3 == [0, 0], "Trailing channels 2 & 3 must be zeroed")

    // 6. Stereo -> Mono downmix (L+R)*0.5*gain
    var outMono: [Float] = [9, 9, 9, 9]
    let stereoToMono = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 1)
    )
    inL.withUnsafeMutableBufferPointer { lPtr in
        inR.withUnsafeMutableBufferPointer { rPtr in
            outMono.withUnsafeMutableBufferPointer { mPtr in
                let inBufs = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: rPtr.baseAddress)
                ]
                let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: mPtr.baseAddress)]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        _ = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: stereoToMono, gain: 0.5)
                    }
                }
            }
        }
    }
    assert(abs(outMono[0] - 0.35) < 0.0001 && abs(outMono[1] - (-0.075)) < 0.0001, "Mono downmix mismatch")

    // 7. Muted gain (0.0), non-finite gains (NaN / +infinity), and nil input zeroing
    for badGain in [Float(0.0), Float.nan, Float.infinity, -Float.infinity] {
        var outBufData: [Float] = [1, 2, 3, 4]
        inL.withUnsafeMutableBufferPointer { lPtr in
            outBufData.withUnsafeMutableBufferPointer { oPtr in
                let inBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress)]
                let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: oPtr.baseAddress)]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: .defaultNonInterleavedStereo, gain: badGain)
                        assert(active, "Loud input with gain \(badGain) must still detect input audio activity")
                    }
                }
            }
        }
        assert(outBufData == [0, 0, 0, 0], "Gain \(badGain) must safely silence output buffer")
    }

    var outNilInput: [Float] = [1, 2, 3, 4]
    outNilInput.withUnsafeMutableBufferPointer { mPtr in
        let inBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: nil)]
        let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: mPtr.baseAddress)]
        withAudioBufferList(buffers: inBufs) { inputs in
            withAudioBufferList(buffers: outBufs) { outputs in
                let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: .defaultNonInterleavedStereo, gain: 0.5)
                assert(!active, "Nil input buffer must report inactive")
            }
        }
    }
    assert(outNilInput == [0, 0, 0, 0], "Nil input buffer must zero output buffer")

    // 8. Duplex device inputBufferOffset slicing (Critical #1 regression):
    //    Case 8a: 2-channel non-interleaved disabled mic (mData == nil at indices 0..1) + stereo non-interleaved tap (indices 2..3)
    var duplexOutL: [Float] = [9, 9, 9, 9]
    var duplexOutR: [Float] = [9, 9, 9, 9]
    let duplexFormat2 = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        inputBufferOffset: 2
    )
    let duplexControl2 = TapControl(gain: 0.5, format: duplexFormat2)
    inL.withUnsafeMutableBufferPointer { lPtr in
        inR.withUnsafeMutableBufferPointer { rPtr in
            duplexOutL.withUnsafeMutableBufferPointer { ol in
                duplexOutR.withUnsafeMutableBufferPointer { or in
                    let inBufs = [
                        AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: nil), // disabled mic L
                        AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: nil), // disabled mic R
                        AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress), // tap L
                        AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: rPtr.baseAddress)  // tap R
                    ]
                    let outBufs = [
                        AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: ol.baseAddress),
                        AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: or.baseAddress)
                    ]
                    var ts = AudioTimeStamp()
                    withAudioBufferList(buffers: inBufs) { inPtr, _, _ in
                        withAudioBufferList(buffers: outBufs) { _, outMutPtr, _ in
                            let status = withExtendedLifetime(duplexControl2) {
                                mySoundAudioDeviceIOProc(0, &ts, inPtr, &ts, outMutPtr, &ts, duplexControl2.rtClientData)
                            }
                            assert(status == noErr, "Duplex IOProc must return noErr")
                        }
                    }
                }
            }
        }
    }
    assert(abs(duplexOutL[0] - 0.5) < 0.0001 && abs(duplexOutR[1] - (-0.4)) < 0.0001, "Duplex offset=2 must scale tap buffers and ignore disabled mic slots")

    //    Case 8b: Live non-nil interleaved mic at index 0 + interleaved stereo tap at index 1 (offset 1)
    var fakeMic: [Float] = [100.0, -100.0, 100.0, -100.0]
    var duplexInterleavedOut: [Float] = [9, 9, 9, 9]
    let duplexFormat1 = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2),
        inputBufferOffset: 1
    )
    let duplexControl1 = TapControl(gain: 0.5, format: duplexFormat1)
    fakeMic.withUnsafeMutableBufferPointer { micPtr in
        interleavedIn.withUnsafeMutableBufferPointer { tapPtr in
            duplexInterleavedOut.withUnsafeMutableBufferPointer { outPtr in
                let inBufs = [
                    AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: micPtr.baseAddress), // sub-device mic
                    AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: tapPtr.baseAddress)  // tap stereo
                ]
                let outBufs = [AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: outPtr.baseAddress)]
                var ts = AudioTimeStamp()
                withAudioBufferList(buffers: inBufs) { inPtr, _, _ in
                    withAudioBufferList(buffers: outBufs) { _, outMutPtr, _ in
                        _ = withExtendedLifetime(duplexControl1) {
                            mySoundAudioDeviceIOProc(0, &ts, inPtr, &ts, outMutPtr, &ts, duplexControl1.rtClientData)
                        }
                    }
                }
            }
        }
    }
    assert(abs(duplexInterleavedOut[0] - 0.4) < 0.0001 && abs(duplexInterleavedOut[1] - (-0.2)) < 0.0001, "Duplex offset=1 must never leak mic audio into output")

    //    Case 8c: Out-of-bounds offset safely zeroes outputs and reports inactive
    var oobOut: [Float] = [7, 7, 7, 7]
    let oobFormat = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 1),
        inputBufferOffset: 5
    )
    inL.withUnsafeMutableBufferPointer { lPtr in
        oobOut.withUnsafeMutableBufferPointer { oPtr in
            let inBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress)]
            let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: oPtr.baseAddress)]
            withAudioBufferList(buffers: inBufs) { inputs in
                withAudioBufferList(buffers: outBufs) { outputs in
                    let sliced = AudioDSP.sliceBuffers(inputs, from: oobFormat.inputBufferOffset)
                    let active = AudioDSP.processAudioBuffers(inputs: sliced, outputs: outputs, format: oobFormat, gain: 0.5)
                    assert(!active, "Out-of-bounds offset must report inactive")
                }
            }
        }
    }
    assert(oobOut == [0, 0, 0, 0], "Out-of-bounds offset must silence output")

    // 9. Remaining mismatched-layout downmix & mono-duplication paths:
    //    Case 9a: NI stereo -> Interleaved mono downmix (L+R)*0.5*gain
    var niToIMonoOut: [Float] = [9, 9, 9, 9]
    let niToIMonoFmt = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 1)
    )
    inL.withUnsafeMutableBufferPointer { lPtr in
        inR.withUnsafeMutableBufferPointer { rPtr in
            niToIMonoOut.withUnsafeMutableBufferPointer { oPtr in
                let inBufs = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: lPtr.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: rPtr.baseAddress)
                ]
                let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: oPtr.baseAddress)]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: niToIMonoFmt, gain: 0.5)
                        assert(active, "NI stereo -> I mono must report active")
                    }
                }
            }
        }
    }
    assert(abs(niToIMonoOut[0] - 0.35) < 0.0001 && abs(niToIMonoOut[1] - (-0.075)) < 0.0001, "NI stereo -> I mono downmix mismatch")

    //    Case 9b: Interleaved stereo -> Non-interleaved mono downmix
    var iToNIMonoOut: [Float] = [9, 9]
    let iToNIMonoFmt = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 1)
    )
    interleavedIn.withUnsafeMutableBufferPointer { inPtr in
        iToNIMonoOut.withUnsafeMutableBufferPointer { oPtr in
            let inBufs = [AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: inPtr.baseAddress)]
            let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: oPtr.baseAddress)]
            withAudioBufferList(buffers: inBufs) { inputs in
                withAudioBufferList(buffers: outBufs) { outputs in
                    let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: iToNIMonoFmt, gain: 0.5)
                    assert(active, "I stereo -> NI mono must report active")
                }
            }
        }
    }
    // Frame 0: (0.8 + -0.4) * 0.25 = 0.1; Frame 1: (0.2 + 0.6) * 0.25 = 0.2
    assert(abs(iToNIMonoOut[0] - 0.1) < 0.0001 && abs(iToNIMonoOut[1] - 0.2) < 0.0001, "I stereo -> NI mono downmix mismatch")

    //    Case 9c: Interleaved mono -> Non-interleaved stereo duplication
    var monoIn: [Float] = [0.6, -0.4]
    var iMonoToNIL: [Float] = [9, 9]
    var iMonoToNIR: [Float] = [9, 9]
    let iMonoToNIFmt = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: false, channelsPerFrame: 1),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2)
    )
    monoIn.withUnsafeMutableBufferPointer { mPtr in
        iMonoToNIL.withUnsafeMutableBufferPointer { lPtr in
            iMonoToNIR.withUnsafeMutableBufferPointer { rPtr in
                let inBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: mPtr.baseAddress)]
                let outBufs = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: lPtr.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: rPtr.baseAddress)
                ]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: iMonoToNIFmt, gain: 0.5)
                        assert(active, "I mono -> NI stereo must report active")
                    }
                }
            }
        }
    }
    assert(abs(iMonoToNIL[0] - 0.3) < 0.0001 && abs(iMonoToNIR[1] - (-0.2)) < 0.0001 && iMonoToNIL == iMonoToNIR, "I mono -> NI stereo duplication mismatch")

    print("  ✅ Passed testAudioDSPAllLayouts")
}

/// Regression test for Swift 6 off-main executor checks (Critical #1 & #2):
/// Executes `mySoundAudioDeviceIOProc` and `AppManager.discoverAudioApps` on non-main threads
/// to guarantee neither triggers `_swift_task_reportUnexpectedExecutor` (`SIGTRAP`).
func testOffMainRuntimeConcurrencySafety() {
    print("[TEST] testOffMainRuntimeConcurrencySafety...")
    let control = TapControl(gain: 0.5, format: .defaultNonInterleavedStereo)
    let group = DispatchGroup()

    // 1. Run the real C IOProc callback on a high-priority background thread while mutating
    //    `TapControl.gain` concurrently from another thread (verifies zero TSan data races & zero SIGTRAP)
    group.enter()
    DispatchQueue.global(qos: .userInteractive).async {
        var inL: [Float] = [0.8, -0.4]
        var inR: [Float] = [0.2, 0.6]
        var outL: [Float] = [0, 0]
        var outR: [Float] = [0, 0]
        var ts = AudioTimeStamp()

        inL.withUnsafeMutableBufferPointer { il in
            inR.withUnsafeMutableBufferPointer { ir in
                outL.withUnsafeMutableBufferPointer { ol in
                    outR.withUnsafeMutableBufferPointer { or in
                        let inBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: il.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: ir.baseAddress)
                        ]
                        let outBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: ol.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: or.baseAddress)
                        ]
                        withAudioBufferList(buffers: inBufs) { inPtr, _, _ in
                            withAudioBufferList(buffers: outBufs) { _, outMutPtr, _ in
                                let status = withExtendedLifetime(control) {
                                    mySoundAudioDeviceIOProc(
                                        0,
                                        &ts,
                                        inPtr,
                                        &ts,
                                        outMutPtr,
                                        &ts,
                                        control.rtClientData
                                    )
                                }
                                assert(status == noErr, "C IOProc must return noErr")
                            }
                        }
                    }
                }
            }
        }
        assert(abs(outL[0] - 0.4) < 0.0001 && abs(outR[1] - 0.3) < 0.0001, "Off-main C IOProc output mismatch")
        assert(control.isAudioActive(window: 1.0), "Off-main C IOProc must record activity")
        group.leave()
    }
    group.wait()

    // Concurrent RT IOProc + main-style gain scrubbing stress test (TSan race regression)
    let raceControl = TapControl(gain: 0.5, format: .defaultNonInterleavedStereo)
    group.enter()
    DispatchQueue.global(qos: .userInteractive).async {
        var inL: [Float] = [0.8, -0.4]
        var inR: [Float] = [0.2, 0.6]
        var outL: [Float] = [0, 0]
        var outR: [Float] = [0, 0]
        var ts = AudioTimeStamp()
        inL.withUnsafeMutableBufferPointer { il in
            inR.withUnsafeMutableBufferPointer { ir in
                outL.withUnsafeMutableBufferPointer { ol in
                    outR.withUnsafeMutableBufferPointer { or in
                        let inBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: il.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: ir.baseAddress)
                        ]
                        let outBufs = [
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: ol.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: or.baseAddress)
                        ]
                        withAudioBufferList(buffers: inBufs) { inPtr, _, _ in
                            withAudioBufferList(buffers: outBufs) { _, outMutPtr, _ in
                                withExtendedLifetime(raceControl) {
                                    for _ in 0..<1_000 {
                                        _ = mySoundAudioDeviceIOProc(0, &ts, inPtr, &ts, outMutPtr, &ts, raceControl.rtClientData)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        for i in 0..<1_000 {
            raceControl.gain = Float(i % 101) / 100.0
            _ = raceControl.isAudioActive(window: 1.0)
        }
        group.leave()
    }

    // 2. Run AppManager off-main discovery on a background utility thread
    group.enter()
    DispatchQueue.global(qos: .utility).async {
        let snapshots = AppManager.discoverAudioApps(priorVolumes: [:])
        assert(snapshots.count >= 0, "Off-main discoverAudioApps must complete without trapping")
        group.leave()
    }

    group.wait()

    // 3. Verify TCC permission error classification & process-matching isolation (Critical #1)
    assert(AudioTapManager.isPermissionError(OSStatus(kAudioHardwareIllegalOperationError)))
    assert(AudioTapManager.isPermissionError(1701737535))
    assert(AudioTapManager.isPermissionError(-66753))
    assert(!AudioTapManager.isPermissionError(noErr))
    assert(!AudioTapManager.isPermissionError(OSStatus(kAudioHardwareBadDeviceError)))

    assert(AudioTapManager.sanitizedResponsiblePID(-1) == nil, "-1 SPI error must sanitize to nil")
    assert(AudioTapManager.sanitizedResponsiblePID(0) == nil, "0 PID must sanitize to nil")
    assert(AudioTapManager.sanitizedResponsiblePID(42) == 42, "Valid PID must pass through")

    // Unrelated failing process (respPID == -1) must never match a target tap
    assert(!AudioTapManager.shouldMatchAudioProcess(
        processPID: 500,
        rawProcessResponsiblePID: -1,
        processIsRegular: false,
        responsibleAppIsRegular: false,
        pidsToMatch: [200],
        childPIDs: [],
        processBundleID: "com.apple.daemon",
        targetBundleID: "com.google.chrome",
        processPath: "/usr/libexec/daemon",
        targetBundlePath: "/Applications/Google Chrome.app",
        targetBundleName: "Google Chrome"
    ), "Process with -1 respPID must never hijack into unrelated tap")

    // Tapping Terminal (100) must NOT capture a regular GUI app (200) launched from Terminal (respPID == 100)
    assert(!AudioTapManager.shouldMatchAudioProcess(
        processPID: 200,
        rawProcessResponsiblePID: 100,
        processIsRegular: true,
        responsibleAppIsRegular: true,
        pidsToMatch: [100],
        childPIDs: [],
        processBundleID: "com.example.game",
        targetBundleID: "com.apple.terminal",
        processPath: "/Applications/Game.app/Contents/MacOS/Game",
        targetBundlePath: "/System/Applications/Utilities/Terminal.app",
        targetBundleName: "Terminal"
    ), "Launcher tap must not capture independent regular GUI app")

    // Tapping Chrome (200) must match Chrome's non-regular helper (201, respPID == 200)
    assert(AudioTapManager.shouldMatchAudioProcess(
        processPID: 201,
        rawProcessResponsiblePID: 200,
        processIsRegular: false,
        responsibleAppIsRegular: true,
        pidsToMatch: [200],
        childPIDs: [201],
        processBundleID: "com.google.chrome.helper",
        targetBundleID: "com.google.chrome",
        processPath: "/Applications/Google Chrome.app/Contents/Frameworks/Helper",
        targetBundlePath: "/Applications/Google Chrome.app",
        targetBundleName: "Google Chrome"
    ), "Target app's own helper must match")

    // Tapping Chrome (200) must NOT match Chrome Canary's non-regular helper (301, owned by Canary 300)
    assert(!AudioTapManager.shouldMatchAudioProcess(
        processPID: 301,
        rawProcessResponsiblePID: 300,
        processIsRegular: false,
        responsibleAppIsRegular: true,
        pidsToMatch: [200],
        childPIDs: [],
        processBundleID: "com.google.chrome.canary.helper",
        targetBundleID: "com.google.chrome",
        processPath: "/Applications/Google Chrome Canary.app/Contents/Frameworks/Helper",
        targetBundlePath: "/Applications/Google Chrome.app",
        targetBundleName: "Google Chrome"
    ), "Sibling regular app helper must not cross-match")

    // Multi-process GUI app (Game.app 200) launched from Terminal/Steam (100):
    // GameHelper (201) inherits respPID=100 from launcher, but bundleOwner=200 / ancestor=200
    assert(AudioTapManager.resolveOwnerRegularPID(
        processPID: 201,
        processIsRegular: false,
        bundleOwnerRegularPID: 200,
        ancestorRegularPID: 200,
        rawProcessResponsiblePID: 100,
        responsibleAppIsRegular: true
    ) == 200, "Bundle/ancestor owner must override inherited launcher respPID")

    // Tapping Game.app (200) MUST match GameHelper (201) despite inherited launcher respPID=100
    assert(AudioTapManager.shouldMatchAudioProcess(
        processPID: 201,
        rawProcessResponsiblePID: 100,
        processIsRegular: false,
        responsibleAppIsRegular: true,
        pidsToMatch: [200],
        childPIDs: [201],
        processBundleID: "com.example.game.helper",
        targetBundleID: "com.example.game",
        processPath: "/Applications/Game.app/Contents/Helpers/GameHelper",
        targetBundlePath: "/Applications/Game.app",
        targetBundleName: "Game",
        bundleOwnerRegularPID: 200,
        ancestorRegularPID: 200
    ), "Launcher-spawned multi-process GUI app must capture its own helpers")

    // Tapping Terminal/Steam (100) must NOT capture GameHelper (201) even though respPID == 100
    assert(!AudioTapManager.shouldMatchAudioProcess(
        processPID: 201,
        rawProcessResponsiblePID: 100,
        processIsRegular: false,
        responsibleAppIsRegular: true,
        pidsToMatch: [100],
        childPIDs: [],
        processBundleID: "com.example.game.helper",
        targetBundleID: "com.apple.terminal",
        processPath: "/Applications/Game.app/Contents/Helpers/GameHelper",
        targetBundlePath: "/System/Applications/Utilities/Terminal.app",
        targetBundleName: "Terminal",
        bundleOwnerRegularPID: 200,
        ancestorRegularPID: 200
    ), "Launcher tap must not capture child GUI app's helper processes")

    // Tapping Terminal (100) MUST still match CLI audio tool (afplay 101) run directly in Terminal
    assert(AudioTapManager.shouldMatchAudioProcess(
        processPID: 101,
        rawProcessResponsiblePID: 100,
        processIsRegular: false,
        responsibleAppIsRegular: true,
        pidsToMatch: [100],
        childPIDs: [101],
        processBundleID: nil,
        targetBundleID: "com.apple.terminal",
        processPath: "/usr/bin/afplay",
        targetBundlePath: "/System/Applications/Utilities/Terminal.app",
        targetBundleName: "Terminal",
        bundleOwnerRegularPID: nil,
        ancestorRegularPID: 100
    ), "Launcher tap should match direct CLI audio tools spawned inside it")

    // Tapping Safari (600) MUST match XPC WebContent (601, launchd parent -> respPID=600 fallback)
    assert(AudioTapManager.shouldMatchAudioProcess(
        processPID: 601,
        rawProcessResponsiblePID: 600,
        processIsRegular: false,
        responsibleAppIsRegular: true,
        pidsToMatch: [600],
        childPIDs: [],
        processBundleID: "com.apple.WebKit.WebContent",
        targetBundleID: "com.apple.Safari",
        processPath: "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc",
        targetBundlePath: "/Applications/Safari.app",
        targetBundleName: "Safari",
        bundleOwnerRegularPID: nil,
        ancestorRegularPID: nil
    ), "XPC WebContent helper must resolve via responsiblePID fallback")

    // Helper-exit teardown protection & active-tap subset refresh guards
    assert(AudioTapManager.shouldBlockHelperTerminationRemoval(targetPID: 201, mainPID: 200, keepVolume: false, isMainAppRunning: true), "Exiting helper must not remove still-running parent tap")
    assert(!AudioTapManager.shouldBlockHelperTerminationRemoval(targetPID: 200, mainPID: 200, keepVolume: false, isMainAppRunning: true), "Exiting main app must be allowed to tear down tap")
    assert(!AudioTapManager.shouldBlockHelperTerminationRemoval(targetPID: 201, mainPID: 200, keepVolume: true, isMainAppRunning: true), "keepVolume teardown (idle/device switch) must not be blocked")
    assert(!AudioTapManager.shouldBlockHelperTerminationRemoval(targetPID: 201, mainPID: 200, keepVolume: false, isMainAppRunning: false), "Dead parent must allow cleanup")

    assert(!AudioTapManager.shouldRecreateTapForObjectIDChange(existingObjectIDs: [10, 11], currentObjectIDs: [10]), "Shrinking helper set (tab closed) must NOT trigger tap rebuild glitch")
    assert(!AudioTapManager.shouldRecreateTapForObjectIDChange(existingObjectIDs: [10, 11], currentObjectIDs: []), "Empty current set must NOT rebuild tap")
    assert(AudioTapManager.shouldRecreateTapForObjectIDChange(existingObjectIDs: [10], currentObjectIDs: [10, 12]), "Newly spawned audio object ID MUST rebuild tap to capture new stream")

    // Multi-instance `.app` bundle disambiguation (Important #4):
    // Two VLC/browser instances [200, 300] sharing the exact same bundle path must route helpers
    // to instance #2 (300) via ancestor or responsiblePID instead of collapsing onto instance #1 (200).
    assert(AudioTapManager.disambiguateBundleOwnerPID(matchingPIDs: [200], ancestorRegularPID: nil, rawProcessResponsiblePID: 100) == 200, "Single-instance bundle match overrides inherited launcher respPID")
    assert(AudioTapManager.disambiguateBundleOwnerPID(matchingPIDs: [200, 300], ancestorRegularPID: 300, rawProcessResponsiblePID: 100) == 300, "Multi-instance bundle must disambiguate via ancestor PID")
    assert(AudioTapManager.disambiguateBundleOwnerPID(matchingPIDs: [200, 300], ancestorRegularPID: nil, rawProcessResponsiblePID: 300) == 300, "Multi-instance XPC helper must disambiguate via responsiblePID")
    assert(AudioTapManager.disambiguateBundleOwnerPID(matchingPIDs: [200, 300], ancestorRegularPID: 100, rawProcessResponsiblePID: -1) == 200, "Fallback to first instance when neither ancestor nor respPID is in bundle set")
    assert(AudioTapManager.disambiguateBundleOwnerPID(matchingPIDs: [], ancestorRegularPID: 300, rawProcessResponsiblePID: 300) == nil, "Empty bundle match set returns nil")

    print("  ✅ Passed testOffMainRuntimeConcurrencySafety")
}

func testAudioOutputDeviceIconsAndTransport() {
    print("[TEST] testAudioOutputDeviceIconsAndTransport...")
    assert(AudioDeviceTransportType.from(fourCC: kAudioDeviceTransportTypeBuiltIn) == .builtIn)
    assert(AudioDeviceTransportType.from(fourCC: kAudioDeviceTransportTypeBluetooth) == .bluetooth)
    assert(AudioDeviceTransportType.from(fourCC: kAudioDeviceTransportTypeUSB) == .usb)
    assert(AudioDeviceTransportType.from(fourCC: kAudioDeviceTransportTypeVirtual) == .virtual)
    assert(AudioDeviceTransportType.from(fourCC: 0) == .unknown)

    let airpods = AudioOutputDevice(id: 1, name: "User's AirPods Pro", uid: "bt-1", transportType: .bluetooth)
    assert(airpods.iconName == "airpodspro", "AirPods Pro should resolve to airpodspro icon")

    let airpodsMax = AudioOutputDevice(id: 2, name: "Xuan's AirPods Max", uid: "bt-2", transportType: .bluetooth)
    assert(airpodsMax.iconName == "headphones", "AirPods Max should resolve to headphones icon")

    let macbookSpeakers = AudioOutputDevice(id: 3, name: "MacBook Pro Speakers", uid: "builtin-1", transportType: .builtIn)
    assert(macbookSpeakers.iconName == "laptopcomputer", "MacBook speakers should resolve to laptopcomputer icon")

    let macMiniSpeakers = AudioOutputDevice(id: 4, name: "Mac mini Speakers", uid: "builtin-2", transportType: .builtIn)
    assert(macMiniSpeakers.iconName == "desktopcomputer", "Mac mini speakers should resolve to desktopcomputer icon")

    let macStudioSpeakers = AudioOutputDevice(id: 5, name: "Mac Studio Speakers", uid: "builtin-3", transportType: .builtIn)
    assert(macStudioSpeakers.iconName == "desktopcomputer", "Mac Studio speakers should resolve to desktopcomputer icon")
    print("  ✅ Passed testAudioOutputDeviceIconsAndTransport")
}

func testUpdateVersionAndURLValidation() {
    print("[TEST] testUpdateVersionAndURLValidation...")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0", currentVersion: "1.8.0"), "2.0.0 > 1.8.0")
    assert(UpdateManager.isVersionNewer(newVersion: "v2.0.1", currentVersion: "2.0"), "v2.0.1 > 2.0")
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0", currentVersion: "2.0.0"), "2.0 == 2.0.0")
    assert(!UpdateManager.isVersionNewer(newVersion: "1.8.0", currentVersion: "2.0.0"), "1.8.0 < 2.0.0")

    // SemVer 2.0.0 prerelease, build metadata & malformed string rejection
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0.0-beta.1", currentVersion: "2.0.0"), "Prerelease must not be newer than stable release")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0", currentVersion: "2.0.0-beta.1"), "Stable release must be newer than prerelease")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0-beta.10", currentVersion: "2.0.0-beta.2"), "Numeric prerelease identifiers compare numerically")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0-rc.1", currentVersion: "2.0.0-beta.9"), "rc > beta")
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0.0+build.42", currentVersion: "2.0.0"), "Build metadata must not affect precedence")
    assert(!UpdateManager.isVersionNewer(newVersion: "2..0", currentVersion: "1.0.0"), "Malformed empty core segment must be rejected")
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0.0-beta..1", currentVersion: "2.0.0-alpha.1"), "Malformed empty prerelease segment must be rejected")
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0.0-1", currentVersion: "2.0.0-+1"), "Signed +1 is non-numeric and therefore higher precedence than numeric 1")

    // Trusted HTTPS update URL validation (including raw & percent-encoded traversal, userinfo, port, and CDN redirect scoping)
    assert(UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com:443/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/MySound.zip")!), "CDN redirect hosts must not be accepted as initial metadata URLs")
    assert(UpdateManager.isTrustedUpdateURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/MySound.zip")!, allowRedirectCDNHosts: true), "CDN redirect hosts must be accepted as HTTP redirect targets")
    assert(UpdateManager.isTrustedUpdateURL(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/MySound.zip")!, allowRedirectCDNHosts: true))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "http://github.com/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/otheruser/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/xuanmn/MySound/../../otheruser/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/xuanmn/MySound/%2e%2e/%2e%2e/evil/repo/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/xuanmn/MySound/..%2f..%2fevil/repo/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://user:pass@github.com/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com:8443/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://evil.example.com/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "file:///Applications/Calculator.app")!))

    // Extracted bundle version validation (blocks stale-latest downgrade loops during CI release windows)
    assert(UpdateManager.isExtractedVersionAcceptable(extractedVersion: "2.1.1", currentVersion: "2.1.0", expectedVersion: "2.1.1"))
    assert(!UpdateManager.isExtractedVersionAcceptable(extractedVersion: "2.1.0", currentVersion: "2.1.0", expectedVersion: "2.1.1"), "Same version must be rejected")
    assert(!UpdateManager.isExtractedVersionAcceptable(extractedVersion: "2.0.0", currentVersion: "2.1.0", expectedVersion: "2.1.1"), "Downgrade must be rejected")
    assert(!UpdateManager.isExtractedVersionAcceptable(extractedVersion: "2.1.1", currentVersion: "2.1.0", expectedVersion: "2.2.0"), "Stale bundle older than expected version must be rejected")
    assert(!UpdateManager.isExtractedVersionAcceptable(extractedVersion: nil, currentVersion: "2.1.0", expectedVersion: "2.1.1"), "Missing version must be rejected")

    // Versioned download URL pinning (both `/releases/latest/download/` and HTML releases page fallback)
    let latestURL = URL(string: "https://github.com/xuanmn/MySound/releases/latest/download/MySound.zip")!
    let pinnedURL = UpdateManager.resolvedDownloadURL(from: latestURL, expectedVersion: "v2.1.1")
    assert(pinnedURL.absoluteString == "https://github.com/xuanmn/MySound/releases/download/v2.1.1/MySound.zip", "Latest URL must pin to versioned tag when SemVer is known")
    let htmlReleaseURL = URL(string: "https://github.com/xuanmn/MySound/releases/tag/v2.2.0")!
    assert(UpdateManager.resolvedDownloadURL(from: htmlReleaseURL, expectedVersion: "2.2.0").absoluteString == "https://github.com/xuanmn/MySound/releases/download/v2.2.0/MySound.zip", "HTML release page must resolve to versioned ZIP asset")
    assert(UpdateManager.resolvedDownloadURL(from: htmlReleaseURL, expectedVersion: nil).absoluteString == "https://github.com/xuanmn/MySound/releases/latest/download/MySound.zip", "HTML release page without version must fall back to latest ZIP")

    // Strict XML plist boolean entitlement parsing (Minor #6)
    let validEntXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>com.apple.security.system-audio-capture</key><true/></dict></plist>
    """
    let falseEntXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>com.apple.security.system-audio-capture</key><false/></dict></plist>
    """
    assert(UpdateManager.hasSystemAudioCaptureEntitlement(inXML: validEntXML), "Boolean <true/> entitlement must pass")
    assert(!UpdateManager.hasSystemAudioCaptureEntitlement(inXML: falseEntXML), "Boolean <false/> entitlement must fail")
    assert(!UpdateManager.hasSystemAudioCaptureEntitlement(inXML: "com.apple.security.system-audio-capture"), "Plain substring without XML plist must fail")

    // Signing identity continuity checks (Developer ID TeamIdentifier enforcement + fail-closed on empty/error output)
    let adhocInfo = "Identifier=com.xuanmn.mysound\nSignature=adhoc\nTeamIdentifier=not set\n"
    let devTeamA = "Identifier=com.xuanmn.mysound\nAuthority=Developer ID Application: Alice (TEAMAAA111)\nTeamIdentifier=TEAMAAA111\n"
    let devTeamB = "Identifier=com.xuanmn.mysound\nAuthority=Developer ID Application: Mallory (TEAMBBB222)\nTeamIdentifier=TEAMBBB222\n"
    assert(UpdateManager.parseTeamIdentifier(fromCodesignOutput: adhocInfo) == nil)
    assert(UpdateManager.parseTeamIdentifier(fromCodesignOutput: devTeamA) == "TEAMAAA111")
    assert(UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: adhocInfo, candidateCodesignOutput: adhocInfo), "Ad-hoc -> Ad-hoc allowed")
    assert(UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: adhocInfo, candidateCodesignOutput: devTeamA), "Ad-hoc -> Developer ID upgrade allowed")
    assert(UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: devTeamA, candidateCodesignOutput: devTeamA), "Same Developer ID TeamIdentifier allowed")
    assert(!UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: devTeamA, candidateCodesignOutput: adhocInfo), "Developer ID -> Ad-hoc downgrade must be rejected")
    assert(!UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: devTeamA, candidateCodesignOutput: devTeamB), "Mismatched Developer ID TeamIdentifier must be rejected")
    assert(!UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: "", candidateCodesignOutput: adhocInfo), "Empty/failed current codesign output must fail closed")
    assert(!UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: "error: code object is not signed at all", candidateCodesignOutput: devTeamA), "Unparseable current codesign output must fail closed")
    assert(!UpdateManager.isSigningIdentityCompatible(currentCodesignOutput: adhocInfo, candidateCodesignOutput: ""), "Empty candidate codesign output must fail closed")

    // Security rejections must NEVER open browser fallback (Critical #1)
    assert(!UpdateManager.shouldOpenBrowserFallback(for: UpdateError.untrustedRedirect(host: "evil.example.com")))
    assert(!UpdateManager.shouldOpenBrowserFallback(for: UpdateError.invalidBundle))
    assert(!UpdateManager.shouldOpenBrowserFallback(for: UpdateError.signatureVerificationFailed))
    assert(!UpdateManager.shouldOpenBrowserFallback(for: UpdateError.missingEntitlement))
    assert(!UpdateManager.shouldOpenBrowserFallback(for: UpdateError.signingIdentityMismatch))
    assert(UpdateManager.shouldOpenBrowserFallback(for: UpdateError.downloadFailed(statusCode: 503)))
    assert(UpdateManager.shouldOpenBrowserFallback(for: UpdateError.unwritableDestination(path: "/Applications")))

    print("  ✅ Passed testUpdateVersionAndURLValidation")
}

@main
struct TestRunner {
    static func main() {
        testVolumeStoreLocking()
        testAudioActivityTrackerLocking()
        testAudioActivityTrackerPrune()
        testVolumeStorePersistence()
        testTapControlAndConcurrency()
        testAudioDSPAllLayouts()
        testOffMainRuntimeConcurrencySafety()
        testAudioOutputDeviceIconsAndTransport()
        testUpdateVersionAndURLValidation()
        print("\nAll unit tests passed successfully!")
    }
}
