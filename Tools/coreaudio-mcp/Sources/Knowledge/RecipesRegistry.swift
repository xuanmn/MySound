import Foundation

public struct RecipesRegistry: Sendable {
    public static let allRecipes: [CodeRecipe] = [
        CodeRecipe(
            id: "process_tap_setup",
            title: "CoreAudio Process Tap Interception (macOS 14.2+)",
            category: "Process Taps",
            summary: "Configures CATapDescription with target CoreAudio process object IDs and acquires an AudioObjectID tap from the HAL.",
            code: #"""
import Foundation
import CoreAudio

// 1. Configure CATapDescription targeting the process's CoreAudio AudioObjectIDs
let objectIDs: [AudioObjectID] = [/* process AudioObjectIDs from kAudioHardwarePropertyProcessObjectList */]
let tapDesc = CATapDescription(stereoMixdownOfProcesses: objectIDs)
tapDesc.uuid = UUID()
tapDesc.name = "MySound-Tap"
tapDesc.muteBehavior = .muted
tapDesc.isPrivate = true

// 2. Create Process Tap via HAL
var tapID = AudioObjectID(kAudioObjectUnknown)
let status = AudioHardwareCreateProcessTap(tapDesc, &tapID)

guard status == noErr else {
    print("Failed to create process tap: \(status)")
    // Status 1852797029 ('nope' / kAudioHardwareIllegalOperationError), 1701737535 ('ent?'),
    // or -66753 indicates missing System Audio Recording TCC permission or entitlements.
    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
}

print("Created Process Tap AudioObjectID: \(tapID)")

// 3. Teardown when finished
// AudioHardwareDestroyProcessTap(tapID)
"""#,
            keyTakeaways: [
                "Requires 'System Audio Recording' TCC permission and disabled App Sandbox in Entitlements.plist.",
                "Pass CoreAudio process AudioObjectIDs (from kAudioHardwarePropertyProcessObjectList), not raw Unix PIDs.",
                "Use .muted so original process audio is silenced at the source and routed solely through your aggregate device IO proc."
            ]
        ),

        CodeRecipe(
            id: "aggregate_device_routing",
            title: "Aggregate Audio Device Creation & Output Routing",
            category: "Device Routing",
            summary: "Combines a process tap sub-tap with a physical output hardware sub-device into an Aggregate Device.",
            code: #"""
import Foundation
import CoreAudio

func createAggregateDevice(tapUID: String, outputUID: String) throws -> AudioDeviceID {
    let aggregateUID = UUID().uuidString
    let aggregateName = "MySound-Tap"

    let description: [String: Any] = [
        kAudioAggregateDeviceNameKey: aggregateName as NSString,
        kAudioAggregateDeviceUIDKey: aggregateUID as NSString,
        kAudioAggregateDeviceMainSubDeviceKey: outputUID as NSString,
        kAudioAggregateDeviceClockDeviceKey: outputUID as NSString,
        kAudioAggregateDeviceIsPrivateKey: kCFBooleanTrue as Any,
        kAudioAggregateDeviceIsStackedKey: kCFBooleanTrue as Any,
        kAudioAggregateDeviceTapAutoStartKey: kCFBooleanTrue as Any,
        kAudioAggregateDeviceSubDeviceListKey: [
            [kAudioSubDeviceUIDKey: outputUID as NSString, kAudioSubDeviceDriftCompensationKey: kCFBooleanTrue as Any]
        ] as NSArray,
        kAudioAggregateDeviceTapListKey: [
            [kAudioSubTapUIDKey: tapUID as NSString]
        ] as NSArray
    ]

    var aggregateDeviceID: AudioDeviceID = 0
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateDeviceID)

    guard status == noErr else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    return aggregateDeviceID
}
"""#,
            keyTakeaways: [
                "kAudioAggregateDeviceMainSubDeviceKey determines the master clock source for the aggregate device.",
                "Marking kAudioAggregateDeviceIsPrivateKey as true hides the virtual device from macOS System Settings UI.",
                "Always destroy the aggregate device with AudioHardwareDestroyAggregateDevice when closing."
            ]
        ),

        CodeRecipe(
            id: "vdsp_gain_scaling",
            title: "In-Place Vectorized Audio Gain Scaling with vDSP",
            category: "Signal Processing",
            summary: "Applies volume scaling directly to raw PCM audio sample buffers on the real-time audio thread without memory allocation or Swift witness-table dispatch.",
            code: #"""
import Foundation
import CoreAudio
import Accelerate

/// Zero-overhead AudioBufferList view avoiding resilient libswiftCoreAudio
/// `UnsafeMutableAudioBufferListPointer` metadata/witness-table calls on the RT thread.
@inline(__always)
func audioBuffers(from listPtr: UnsafePointer<AudioBufferList>) -> UnsafeBufferPointer<AudioBuffer> {
    let count = Int(listPtr.pointee.mNumberBuffers)
    guard count > 0 else { return UnsafeBufferPointer(start: nil, count: 0) }
    let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
    let firstBuf = UnsafeRawPointer(listPtr)
        .advanced(by: offset)
        .assumingMemoryBound(to: AudioBuffer.self)
    return UnsafeBufferPointer(start: firstBuf, count: count)
}

/// Scales audio buffers in-place using Accelerate's SIMD vDSP_vsmul.
/// Real-Time Safe: Zero heap allocations, zero locks, zero Obj-C or Swift runtime calls.
func applyVolumeGain(
    bufferList: UnsafeMutablePointer<AudioBufferList>,
    volumeScalar: Float
) {
    var gain = volumeScalar.isFinite ? max(0.0, min(1.0, volumeScalar)) : 0.0
    let buffers = audioBuffers(from: UnsafePointer(bufferList))

    for i in 0..<buffers.count {
        guard let rawSamples = buffers[i].mData else { continue }
        let sampleCount = Int(buffers[i].mDataByteSize) / MemoryLayout<Float>.size
        guard sampleCount > 0 else { continue }
        let floatSamples = rawSamples.assumingMemoryBound(to: Float.self)

        // Multiply vector floatSamples by scalar gain in-place
        vDSP_vsmul(
            floatSamples, 1,
            &gain,
            floatSamples, 1,
            vDSP_Length(sampleCount)
        )
    }
}
"""#,
            keyTakeaways: [
                "vDSP_vsmul executes in constant time using Apple Silicon NEON SIMD instructions.",
                "Indexing AudioBufferList via MemoryLayout<AudioBufferList>.offset(of: \\.mBuffers) + UnsafeBufferPointer avoids resilient libswiftCoreAudio and _swift_getWitnessTable runtime calls on the RT thread.",
                "Zero memory is allocated during execution, preventing audio dropouts and glitches.",
                "Works for both non-interleaved channels and interleaved buffers with appropriate stride adjustments."
            ]
        ),

        CodeRecipe(
            id: "lock_free_volume_store",
            title: "Thread-Safe Volume Store (OSAllocatedUnfairLock) & Atomic RT Control",
            category: "Threading & Safety",
            summary: "Combines OSAllocatedUnfairLock for non-real-time UI/worker state with relaxed C atomics for lock-free real-time audio callbacks.",
            code: #"""
import Foundation
import os

// 1. Non-RT shared state: use OSAllocatedUnfairLock (macOS 13+).
//    NEVER store `os_unfair_lock_s` inline as a Swift class property — passing `&_lock`
//    across threads violates Swift's Law of Exclusivity and os_unfair_lock's stable-address contract.
final class VolumeStore: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [pid_t: Float]())

    func get(_ pid: pid_t) -> Float {
        lock.withLock { $0[pid] ?? 1.0 }
    }

    func set(_ pid: pid_t, _ volume: Float) {
        lock.withLock { $0[pid] = volume }
    }

    func remove(_ pid: pid_t) {
        lock.withLock { _ = $0.removeValue(forKey: pid) }
    }
}

// 2. Real-time audio callback state: use a per-tap control block backed by
//    relaxed C11/Clang atomics (`__atomic_load_n` / `__atomic_store_n`), with
//    zero locks, zero dictionary hashing, and zero allocations on the audio thread.
"""#,
            keyTakeaways: [
                "Never store `os_unfair_lock_s` inline as a Swift class property; use `OSAllocatedUnfairLock` (macOS 13+) instead.",
                "Never acquire locks or hash dictionaries inside the real-time audio callback — share scalar gain via relaxed atomics.",
                "Keep UserDefaults / disk I/O strictly outside unfair locks."
            ]
        )
    ]
}
