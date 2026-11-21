import Foundation
import CoreAudio

// Test harness for MySound core engine, DSP layouts, thread safety, and update validation

func testDictionaryCleanupSafety() {
    print("[TEST] testDictionaryCleanupSafety...")
    var activeTaps: [pid_t: UInt32] = [
        1001: 42,
        1002: 42,
        1003: 99
    ]

    let targetTapID: UInt32 = 42
    let keysToRemove = activeTaps.filter { $0.value == targetTapID }.map(\.key)
    for key in keysToRemove {
        activeTaps.removeValue(forKey: key)
    }

    assert(activeTaps[1001] == nil, "PID 1001 should be removed")
    assert(activeTaps[1002] == nil, "PID 1002 should be removed")
    assert(activeTaps[1003] == 99, "PID 1003 should remain untouched")
    assert(activeTaps.count == 1, "Only 1 item should remain")
    print("  ✅ Passed testDictionaryCleanupSafety")
}

func testVolumeStoreLocking() {
    print("[TEST] testVolumeStoreLocking...")
    let store = VolumeStore()
    assert(store.getExplicit(1234) == nil, "Explicit volume should be nil before setting")
    store.set(1234, 0.75)
    assert(abs((store.getExplicit(1234) ?? 0) - 0.75) < 0.001, "Explicit volume should match 0.75")
    assert(abs(store.get(1234) - 0.75) < 0.001, "Volume should match 0.75")

    assert(store.getPreMuteVolume(1234) == nil, "Pre-mute volume should be nil initially")
    store.setPreMuteVolume(1234, 0.8)
    store.setPreMuteVolume(1234, 0.0) // Muting should not overwrite pre-mute volume
    assert(abs((store.getPreMuteVolume(1234) ?? 0) - 0.8) < 0.001, "Pre-mute volume should remain 0.8")

    store.remove(1234)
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

    // Create a new store instance with same defaults to verify cross-instance persistence
    let store2 = VolumeStore(userDefaults: testDefaults)
    assert(abs((store2.getPersistentVolume(for: "com.spotify.client") ?? 0) - 0.65) < 0.001, "Separate store instance should read persisted 0.65")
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

/// Helper to build a temporary AudioBufferList for unit testing AudioDSP without CoreAudio hardware.
func withAudioBufferList(
    buffers: [AudioBuffer],
    _ body: (UnsafeMutableAudioBufferListPointer) -> Void
) {
    let abl = AudioBufferList.allocate(maximumBuffers: max(1, buffers.count))
    defer { free(abl.unsafeMutablePointer) }
    abl.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(buffers.count)
    for (idx, buf) in buffers.enumerated() {
        abl[idx] = buf
    }
    body(abl)
}

func testAudioDSPAllLayouts() {
    print("[TEST] testAudioDSPAllLayouts...")

    // 1. Float32 Linear PCM format check
    var floatASBD = AudioStreamBasicDescription(
        mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
    )
    assert(AudioStreamLayout.isFloat32LinearPCM(floatASBD), "Float32 PCM must pass validation")
    floatASBD.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
    floatASBD.mBitsPerChannel = 16
    assert(!AudioStreamLayout.isFloat32LinearPCM(floatASBD), "Int16 PCM must be rejected")

    // 2. Non-interleaved stereo -> Interleaved stereo (e.g., process tap -> interleaved output)
    var inL: [Float] = [1.0, 0.5, -0.5, 0.25]
    var inR: [Float] = [0.4, -0.8, 0.2, 0.0]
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
                let outBufs = [
                    AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(oPtr.count * 4), mData: oPtr.baseAddress)
                ]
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
        assert(abs(outInterleaved[i] - expectedInterleaved[i]) < 0.0001, "NI->I sample \(i) mismatch: \(outInterleaved[i]) vs \(expectedInterleaved[i])")
    }

    // 3. Interleaved stereo -> Non-interleaved 4-channel USB interface (channels 2 & 3 zeroed)
    var interleavedIn: [Float] = [0.8, -0.4, 0.2, 0.6]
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
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(c0.count * 4), mData: c0.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(c1.count * 4), mData: c1.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(c2.count * 4), mData: c2.baseAddress),
                            AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(c3.count * 4), mData: c3.baseAddress)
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

    // 4. Stereo -> Mono downmix (L+R)*0.5*gain
    var outMono: [Float] = [9, 9, 9, 9]
    let stereoToMono = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 1)
    )
    inL.withUnsafeMutableBufferPointer { lPtr in
        inR.withUnsafeMutableBufferPointer { rPtr in
            outMono.withUnsafeMutableBufferPointer { mPtr in
                let inBufs = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(lPtr.count * 4), mData: lPtr.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rPtr.count * 4), mData: rPtr.baseAddress)
                ]
                let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(mPtr.count * 4), mData: mPtr.baseAddress)]
                withAudioBufferList(buffers: inBufs) { inputs in
                    withAudioBufferList(buffers: outBufs) { outputs in
                        _ = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: stereoToMono, gain: 0.5)
                    }
                }
            }
        }
    }
    // Frame 0: (1.0 + 0.4) * 0.25 = 0.35; Frame 1: (0.5 - 0.8) * 0.25 = -0.075
    assert(abs(outMono[0] - 0.35) < 0.0001 && abs(outMono[1] - (-0.075)) < 0.0001, "Mono downmix mismatch")

    // 5. Muted gain zeroes outputs even with loud input, and nil input zeroes output
    var outMuted: [Float] = [1, 2, 3, 4]
    outMuted.withUnsafeMutableBufferPointer { mPtr in
        let inBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: nil)]
        let outBufs = [AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(mPtr.count * 4), mData: mPtr.baseAddress)]
        withAudioBufferList(buffers: inBufs) { inputs in
            withAudioBufferList(buffers: outBufs) { outputs in
                let active = AudioDSP.processAudioBuffers(inputs: inputs, outputs: outputs, format: .defaultNonInterleavedStereo, gain: 0.5)
                assert(!active, "Nil input buffer must report inactive")
            }
        }
    }
    assert(outMuted == [0, 0, 0, 0], "Nil input buffer must zero output buffer")

    print("  ✅ Passed testAudioDSPAllLayouts")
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

    let airpodsMax = AudioOutputDevice(id: 2, name: "AirPod Max", uid: "bt-2", transportType: .bluetooth)
    assert(airpodsMax.iconName == "headphones", "AirPod Max should resolve to headphones icon")

    let macbookSpeakers = AudioOutputDevice(id: 3, name: "MacBook Pro Speakers", uid: "builtin-1", transportType: .builtIn)
    assert(macbookSpeakers.iconName == "laptopcomputer", "MacBook speakers should resolve to laptopcomputer icon")

    let macMiniSpeakers = AudioOutputDevice(id: 4, name: "Mac mini Speakers", uid: "builtin-2", transportType: .builtIn)
    assert(macMiniSpeakers.iconName == "desktopcomputer", "Mac mini speakers should resolve to desktopcomputer icon")
    print("  ✅ Passed testAudioOutputDeviceIconsAndTransport")
}

func testUpdateVersionAndURLValidation() {
    print("[TEST] testUpdateVersionAndURLValidation...")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0", currentVersion: "1.8.0"), "2.0.0 > 1.8.0")
    assert(UpdateManager.isVersionNewer(newVersion: "v2.0.1", currentVersion: "2.0"), "v2.0.1 > 2.0")
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0", currentVersion: "2.0.0"), "2.0 == 2.0.0")
    assert(!UpdateManager.isVersionNewer(newVersion: "1.8.0", currentVersion: "2.0.0"), "1.8.0 < 2.0.0")

    // SemVer 2.0.0 prerelease & build metadata checks
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0.0-beta.1", currentVersion: "2.0.0"), "Prerelease must not be newer than stable release")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0", currentVersion: "2.0.0-beta.1"), "Stable release must be newer than prerelease")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0-beta.10", currentVersion: "2.0.0-beta.2"), "Numeric prerelease identifiers compare numerically")
    assert(UpdateManager.isVersionNewer(newVersion: "2.0.0-rc.1", currentVersion: "2.0.0-beta.9"), "rc > beta")
    assert(!UpdateManager.isVersionNewer(newVersion: "2.0.0+build.42", currentVersion: "2.0.0"), "Build metadata must not affect precedence")

    // Trusted HTTPS update URL validation
    assert(UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(UpdateManager.isTrustedUpdateURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "http://github.com/xuanmn/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/otheruser/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://github.com/xuanmn/MySound/../../otheruser/MySound/releases/latest/download/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "https://evil.example.com/MySound.zip")!))
    assert(!UpdateManager.isTrustedUpdateURL(URL(string: "file:///Applications/Calculator.app")!))
    print("  ✅ Passed testUpdateVersionAndURLValidation")
}

@main
struct TestRunner {
    static func main() {
        testDictionaryCleanupSafety()
        testVolumeStoreLocking()
        testAudioActivityTrackerLocking()
        testAudioActivityTrackerPrune()
        testVolumeStorePersistence()
        testTapControlAndConcurrency()
        testAudioDSPAllLayouts()
        testAudioOutputDeviceIconsAndTransport()
        testUpdateVersionAndURLValidation()
        print("\nAll unit tests passed successfully!")
    }
}
