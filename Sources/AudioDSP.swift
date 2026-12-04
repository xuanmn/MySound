import Foundation
import CoreAudio
import Accelerate

// =============================================================================
// MARK: - Audio Stream Layout & Format Metadata
// =============================================================================

/// Describes the channel layout of a verified 32-bit Float Linear PCM audio stream.
struct AudioStreamLayout: Sendable, Equatable {
    let isNonInterleaved: Bool
    let channelsPerFrame: Int

    init(isNonInterleaved: Bool, channelsPerFrame: Int) {
        self.isNonInterleaved = isNonInterleaved
        self.channelsPerFrame = max(1, channelsPerFrame)
    }

    init(asbd: AudioStreamBasicDescription) {
        let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        self.init(isNonInterleaved: nonInterleaved, channelsPerFrame: Int(asbd.mChannelsPerFrame))
    }

    /// Returns `true` only when the stream is native-endian, tightly packed, 1-frame-per-packet
    /// 32-bit floating-point Linear PCM with at least one channel.
    static func isFloat32LinearPCM(_ asbd: AudioStreamBasicDescription) -> Bool {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0,
              asbd.mBitsPerChannel == 32,
              asbd.mFramesPerPacket == 1,
              asbd.mChannelsPerFrame > 0 else {
            return false
        }
        let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let expectedBytesPerFrame: UInt32 = nonInterleaved ? 4 : (4 * asbd.mChannelsPerFrame)
        return asbd.mBytesPerFrame == expectedBytesPerFrame
            && asbd.mBytesPerPacket == expectedBytesPerFrame
    }
}

/// Immutable input/output buffer layout pair passed to the real-time audio callback.
struct AudioTapFormat: Sendable, Equatable {
    let input: AudioStreamLayout
    let output: AudioStreamLayout
    /// Number of leading `AudioBuffer` slots in `inInputData` belonging to the physical sub-device's
    /// disabled microphone/loopback input streams on duplex output devices (0 for output-only devices).
    let inputBufferOffset: Int

    init(input: AudioStreamLayout, output: AudioStreamLayout, inputBufferOffset: Int = 0) {
        self.input = input
        self.output = output
        self.inputBufferOffset = max(0, inputBufferOffset)
    }

    static let defaultNonInterleavedStereo = AudioTapFormat(
        input: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        output: AudioStreamLayout(isNonInterleaved: true, channelsPerFrame: 2),
        inputBufferOffset: 0
    )
}

// =============================================================================
// MARK: - Real-Time Audio Buffer Processor
// =============================================================================

/// Pure, zero-allocation real-time DSP helpers executed inside the CoreAudio IO callback.
///
/// Real-Time Safety Invariants:
/// - Zero heap allocations, zero locks, zero Objective-C dispatch, zero Swift actor hops.
/// - Handles matching and mismatched interleaved / non-interleaved Float32 layouts,
///   stereo-to-mono downmix, mono-to-stereo duplication, multi-channel trailing zeroing,
///   and empty/nil/muted buffer zeroing.
enum AudioDSP {
    /// Peak magnitude threshold above which a buffer is considered audibly active.
    private static let activityThreshold: Float = 0.0005

    /// Returns a zero-overhead `UnsafeBufferPointer<AudioBuffer>` view directly over a CoreAudio
    /// `AudioBufferList`, avoiding resilient `libswiftCoreAudio` `UnsafeMutableAudioBufferListPointer`
    /// metadata/subscript dispatch and `Collection.isEmpty` witness-table lookups on the RT thread.
    @inline(__always)
    static func audioBuffers(from listPtr: UnsafePointer<AudioBufferList>) -> UnsafeBufferPointer<AudioBuffer> {
        let count = Int(listPtr.pointee.mNumberBuffers)
        guard count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        let firstBuf = UnsafeRawPointer(listPtr)
            .advanced(by: offset)
            .assumingMemoryBound(to: AudioBuffer.self)
        return UnsafeBufferPointer(start: firstBuf, count: count)
    }

    /// Slices an `UnsafeBufferPointer<AudioBuffer>` starting at `offset` with zero witness-table
    /// or runtime overhead, skipping disabled physical sub-device input buffers on duplex devices.
    @inline(__always)
    static func sliceBuffers(
        _ buffers: UnsafeBufferPointer<AudioBuffer>,
        from offset: Int
    ) -> UnsafeBufferPointer<AudioBuffer> {
        guard offset > 0 else { return buffers }
        guard offset < buffers.count, let base = buffers.baseAddress else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base.advanced(by: offset), count: buffers.count - offset)
    }

    @inline(__always)
    private static func zeroBuffer(_ buf: AudioBuffer) {
        if let dst = buf.mData, buf.mDataByteSize > 0 {
            memset(dst, 0, Int(buf.mDataByteSize))
        }
    }

    @inline(__always)
    private static func zeroAllOutputs(_ outputs: UnsafeBufferPointer<AudioBuffer>) {
        for idx in 0..<outputs.count {
            zeroBuffer(outputs[idx])
        }
    }

    @inline(__always)
    private static func zeroTrailingBytes(_ buf: AudioBuffer, writtenBytes: Int) {
        let totalBytes = Int(buf.mDataByteSize)
        if totalBytes > writtenBytes, let rawDst = buf.mData {
            memset(rawDst.advanced(by: writtenBytes), 0, totalBytes - writtenBytes)
        }
    }

    @inline(__always)
    private static func detectPeakActivity(_ src: UnsafePointer<Float>, sampleCount: Int) -> Bool {
        guard sampleCount > 0 else { return false }
        var maxVal: Float = 0
        vDSP_maxmgv(src, 1, &maxVal, vDSP_Length(sampleCount))
        return maxVal > activityThreshold
    }

    /// Resolves effective buffer interleaving from both format metadata and runtime `AudioBufferList` shape:
    /// - A single buffer carrying >1 channels is unambiguously interleaved (`false`).
    /// - Multiple 1-channel buffers are unambiguously non-interleaved (`true`).
    @inline(__always)
    private static func resolveNonInterleaved(
        buffers: UnsafeBufferPointer<AudioBuffer>,
        fallback: Bool
    ) -> Bool {
        if buffers.count == 1 && buffers[0].mNumberChannels > 1 {
            return false
        }
        if buffers.count > 1 && buffers[0].mNumberChannels == 1 {
            return true
        }
        return fallback
    }

    /// Applies linear `gain` from `inputs` into `outputs` according to `format`,
    /// returning `true` if any input channel contained samples above `activityThreshold`.
    /// Non-finite (`NaN`/`±inf`) or `<= 0` gain values safely silence outputs.
    @inline(__always)
    static func processAudioBuffers(
        inputs: UnsafeBufferPointer<AudioBuffer>,
        outputs: UnsafeBufferPointer<AudioBuffer>,
        format: AudioTapFormat,
        gain: Float
    ) -> Bool {
        guard outputs.count > 0 else { return false }
        guard inputs.count > 0 else {
            zeroAllOutputs(outputs)
            return false
        }

        let safeGain: Float = (gain.isFinite && gain > 0) ? gain : 0
        let inNonInterleaved = resolveNonInterleaved(buffers: inputs, fallback: format.input.isNonInterleaved)
        let outNonInterleaved = resolveNonInterleaved(buffers: outputs, fallback: format.output.isNonInterleaved)

        if inNonInterleaved && outNonInterleaved {
            return processNonInterleavedToNonInterleaved(inputs: inputs, outputs: outputs, gain: safeGain)
        } else if !inNonInterleaved && !outNonInterleaved {
            return processInterleavedToInterleaved(inputs: inputs, outputs: outputs, format: format, gain: safeGain)
        } else if inNonInterleaved && !outNonInterleaved {
            return processNonInterleavedToInterleaved(inputs: inputs, outputs: outputs, format: format, gain: safeGain)
        } else {
            return processInterleavedToNonInterleaved(inputs: inputs, outputs: outputs, format: format, gain: safeGain)
        }
    }

    // MARK: - Case 1: Non-Interleaved -> Non-Interleaved

    @inline(__always)
    private static func processNonInterleavedToNonInterleaved(
        inputs: UnsafeBufferPointer<AudioBuffer>,
        outputs: UnsafeBufferPointer<AudioBuffer>,
        gain: Float
    ) -> Bool {
        var hasActiveAudio = false
        for bufIdx in 0..<inputs.count {
            if !hasActiveAudio,
               let src = inputs[bufIdx].mData?.assumingMemoryBound(to: Float.self) {
                let sampleCount = Int(inputs[bufIdx].mDataByteSize) / MemoryLayout<Float>.size
                if detectPeakActivity(src, sampleCount: sampleCount) {
                    hasActiveAudio = true
                }
            }
        }

        if gain <= 0 {
            zeroAllOutputs(outputs)
            return hasActiveAudio
        }

        // Stereo/multi-channel input -> Mono output: downmix L+R with 0.5 * gain
        if inputs.count >= 2 && outputs.count == 1 {
            let outBuf = outputs[0]
            guard let dst = outBuf.mData?.assumingMemoryBound(to: Float.self) else { return hasActiveAudio }
            let outFrames = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
            guard outFrames > 0 else {
                zeroBuffer(outBuf)
                return hasActiveAudio
            }
            if let srcL = inputs[0].mData?.assumingMemoryBound(to: Float.self),
               let srcR = inputs[1].mData?.assumingMemoryBound(to: Float.self) {
                let framesL = Int(inputs[0].mDataByteSize) / MemoryLayout<Float>.size
                let framesR = Int(inputs[1].mDataByteSize) / MemoryLayout<Float>.size
                let frames = min(outFrames, min(framesL, framesR))
                if frames > 0 {
                    var halfGain = gain * 0.5
                    vDSP_vsmul(srcL, 1, &halfGain, dst, 1, vDSP_Length(frames))
                    vDSP_vsma(srcR, 1, &halfGain, dst, 1, dst, 1, vDSP_Length(frames))
                    zeroTrailingBytes(outBuf, writtenBytes: frames * MemoryLayout<Float>.size)
                    return hasActiveAudio
                }
            }
            zeroBuffer(outBuf)
            return hasActiveAudio
        }

        var g = gain
        let pairCount = min(inputs.count, outputs.count)
        for bufIdx in 0..<pairCount {
            let inBuf = inputs[bufIdx]
            let outBuf = outputs[bufIdx]
            guard let dst = outBuf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            guard let src = inBuf.mData?.assumingMemoryBound(to: Float.self) else {
                zeroBuffer(outBuf)
                continue
            }
            let sampleCount = Int(min(inBuf.mDataByteSize, outBuf.mDataByteSize)) / MemoryLayout<Float>.size
            guard sampleCount > 0 else {
                zeroBuffer(outBuf)
                continue
            }
            vDSP_vsmul(src, 1, &g, dst, 1, vDSP_Length(sampleCount))
            zeroTrailingBytes(outBuf, writtenBytes: sampleCount * MemoryLayout<Float>.size)
        }

        // Mono input -> Stereo/multi-channel output: duplicate channel 0 into channel 1
        var nextZeroIdx = pairCount
        if inputs.count == 1 && outputs.count >= 2 {
            let inBuf = inputs[0]
            let outBuf = outputs[1]
            if let src = inBuf.mData?.assumingMemoryBound(to: Float.self),
               let dst = outBuf.mData?.assumingMemoryBound(to: Float.self) {
                let sampleCount = Int(min(inBuf.mDataByteSize, outBuf.mDataByteSize)) / MemoryLayout<Float>.size
                if sampleCount > 0 {
                    vDSP_vsmul(src, 1, &g, dst, 1, vDSP_Length(sampleCount))
                    zeroTrailingBytes(outBuf, writtenBytes: sampleCount * MemoryLayout<Float>.size)
                } else {
                    zeroBuffer(outBuf)
                }
            } else {
                zeroBuffer(outBuf)
            }
            nextZeroIdx = 2
        }

        for bufIdx in nextZeroIdx..<outputs.count {
            zeroBuffer(outputs[bufIdx])
        }

        return hasActiveAudio
    }

    // MARK: - Case 2: Interleaved -> Interleaved

    @inline(__always)
    private static func processInterleavedToInterleaved(
        inputs: UnsafeBufferPointer<AudioBuffer>,
        outputs: UnsafeBufferPointer<AudioBuffer>,
        format: AudioTapFormat,
        gain: Float
    ) -> Bool {
        let inBuf = inputs[0]
        let outBuf = outputs[0]

        for idx in 1..<outputs.count {
            zeroBuffer(outputs[idx])
        }

        guard let inSrc = inBuf.mData?.assumingMemoryBound(to: Float.self) else {
            zeroBuffer(outBuf)
            return false
        }

        let totalInSamples = Int(inBuf.mDataByteSize) / MemoryLayout<Float>.size
        let hasActiveAudio = detectPeakActivity(inSrc, sampleCount: totalInSamples)

        if gain <= 0 {
            zeroBuffer(outBuf)
            return hasActiveAudio
        }

        guard let outDst = outBuf.mData?.assumingMemoryBound(to: Float.self) else {
            return hasActiveAudio
        }

        let inCh = max(1, inBuf.mNumberChannels > 0 ? Int(inBuf.mNumberChannels) : format.input.channelsPerFrame)
        let outCh = max(1, outBuf.mNumberChannels > 0 ? Int(outBuf.mNumberChannels) : format.output.channelsPerFrame)

        var g = gain
        if inCh == outCh {
            let sampleCount = Int(min(inBuf.mDataByteSize, outBuf.mDataByteSize)) / MemoryLayout<Float>.size
            guard sampleCount > 0 else {
                zeroBuffer(outBuf)
                return hasActiveAudio
            }
            vDSP_vsmul(inSrc, 1, &g, outDst, 1, vDSP_Length(sampleCount))
            zeroTrailingBytes(outBuf, writtenBytes: sampleCount * MemoryLayout<Float>.size)
            return hasActiveAudio
        }

        let inFrames = Int(inBuf.mDataByteSize) / (MemoryLayout<Float>.size * inCh)
        let outFrames = Int(outBuf.mDataByteSize) / (MemoryLayout<Float>.size * outCh)
        let frames = min(inFrames, outFrames)
        guard frames > 0 else {
            zeroBuffer(outBuf)
            return hasActiveAudio
        }

        if inCh >= 2 && outCh == 1 {
            var halfGain = gain * 0.5
            vDSP_vsmul(inSrc, vDSP_Stride(inCh), &halfGain, outDst, 1, vDSP_Length(frames))
            vDSP_vsma(inSrc.advanced(by: 1), vDSP_Stride(inCh), &halfGain, outDst, 1, outDst, 1, vDSP_Length(frames))
            zeroTrailingBytes(outBuf, writtenBytes: frames * MemoryLayout<Float>.size)
            return hasActiveAudio
        }

        // Zero output first so any extra channels (> inCh) and trailing frames/bytes are clean silence
        zeroBuffer(outBuf)
        let channels = min(inCh, outCh)
        for ch in 0..<channels {
            vDSP_vsmul(
                inSrc.advanced(by: ch), vDSP_Stride(inCh),
                &g,
                outDst.advanced(by: ch), vDSP_Stride(outCh),
                vDSP_Length(frames)
            )
        }
        if inCh == 1 && outCh >= 2 {
            vDSP_vsmul(inSrc, 1, &g, outDst.advanced(by: 1), vDSP_Stride(outCh), vDSP_Length(frames))
        }
        return hasActiveAudio
    }

    // MARK: - Case 3: Non-Interleaved Input -> Interleaved Output

    @inline(__always)
    private static func processNonInterleavedToInterleaved(
        inputs: UnsafeBufferPointer<AudioBuffer>,
        outputs: UnsafeBufferPointer<AudioBuffer>,
        format: AudioTapFormat,
        gain: Float
    ) -> Bool {
        var hasActiveAudio = false
        for bufIdx in 0..<inputs.count {
            if !hasActiveAudio,
               let src = inputs[bufIdx].mData?.assumingMemoryBound(to: Float.self) {
                let sampleCount = Int(inputs[bufIdx].mDataByteSize) / MemoryLayout<Float>.size
                if detectPeakActivity(src, sampleCount: sampleCount) {
                    hasActiveAudio = true
                }
            }
        }

        for idx in 1..<outputs.count {
            zeroBuffer(outputs[idx])
        }

        let outBuf = outputs[0]
        if gain <= 0 {
            zeroBuffer(outBuf)
            return hasActiveAudio
        }

        guard let outDst = outBuf.mData?.assumingMemoryBound(to: Float.self) else {
            return hasActiveAudio
        }

        let outCh = max(1, outBuf.mNumberChannels > 0 ? Int(outBuf.mNumberChannels) : format.output.channelsPerFrame)
        let outFrames = Int(outBuf.mDataByteSize) / (MemoryLayout<Float>.size * outCh)
        guard outFrames > 0 else {
            zeroBuffer(outBuf)
            return hasActiveAudio
        }

        if inputs.count >= 2 && outCh == 1 {
            if let srcL = inputs[0].mData?.assumingMemoryBound(to: Float.self),
               let srcR = inputs[1].mData?.assumingMemoryBound(to: Float.self) {
                let framesL = Int(inputs[0].mDataByteSize) / MemoryLayout<Float>.size
                let framesR = Int(inputs[1].mDataByteSize) / MemoryLayout<Float>.size
                let frames = min(outFrames, min(framesL, framesR))
                if frames > 0 {
                    var halfGain = gain * 0.5
                    vDSP_vsmul(srcL, 1, &halfGain, outDst, 1, vDSP_Length(frames))
                    vDSP_vsma(srcR, 1, &halfGain, outDst, 1, outDst, 1, vDSP_Length(frames))
                    zeroTrailingBytes(outBuf, writtenBytes: frames * MemoryLayout<Float>.size)
                    return hasActiveAudio
                }
            }
            zeroBuffer(outBuf)
            return hasActiveAudio
        }

        zeroBuffer(outBuf)
        var g = gain
        let channels = min(inputs.count, outCh)
        for ch in 0..<channels {
            guard let inSrc = inputs[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let inFrames = Int(inputs[ch].mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(inFrames, outFrames)
            guard frames > 0 else { continue }
            vDSP_vsmul(inSrc, 1, &g, outDst.advanced(by: ch), vDSP_Stride(outCh), vDSP_Length(frames))
        }
        if inputs.count == 1 && outCh >= 2,
           let inSrc = inputs[0].mData?.assumingMemoryBound(to: Float.self) {
            let inFrames = Int(inputs[0].mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(inFrames, outFrames)
            if frames > 0 {
                vDSP_vsmul(inSrc, 1, &g, outDst.advanced(by: 1), vDSP_Stride(outCh), vDSP_Length(frames))
            }
        }
        return hasActiveAudio
    }

    // MARK: - Case 4: Interleaved Input -> Non-Interleaved Output

    @inline(__always)
    private static func processInterleavedToNonInterleaved(
        inputs: UnsafeBufferPointer<AudioBuffer>,
        outputs: UnsafeBufferPointer<AudioBuffer>,
        format: AudioTapFormat,
        gain: Float
    ) -> Bool {
        let inBuf = inputs[0]
        guard let inSrc = inBuf.mData?.assumingMemoryBound(to: Float.self) else {
            zeroAllOutputs(outputs)
            return false
        }

        let totalInSamples = Int(inBuf.mDataByteSize) / MemoryLayout<Float>.size
        let hasActiveAudio = detectPeakActivity(inSrc, sampleCount: totalInSamples)

        if gain <= 0 {
            zeroAllOutputs(outputs)
            return hasActiveAudio
        }

        let inCh = max(1, inBuf.mNumberChannels > 0 ? Int(inBuf.mNumberChannels) : format.input.channelsPerFrame)
        let inFrames = Int(inBuf.mDataByteSize) / (MemoryLayout<Float>.size * inCh)
        guard inFrames > 0 else {
            zeroAllOutputs(outputs)
            return hasActiveAudio
        }

        if inCh >= 2 && outputs.count == 1 {
            let outBuf = outputs[0]
            guard let outDst = outBuf.mData?.assumingMemoryBound(to: Float.self) else { return hasActiveAudio }
            let outFrames = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(inFrames, outFrames)
            guard frames > 0 else {
                zeroBuffer(outBuf)
                return hasActiveAudio
            }
            var halfGain = gain * 0.5
            vDSP_vsmul(inSrc, vDSP_Stride(inCh), &halfGain, outDst, 1, vDSP_Length(frames))
            vDSP_vsma(inSrc.advanced(by: 1), vDSP_Stride(inCh), &halfGain, outDst, 1, outDst, 1, vDSP_Length(frames))
            zeroTrailingBytes(outBuf, writtenBytes: frames * MemoryLayout<Float>.size)
            return hasActiveAudio
        }

        var g = gain
        let channels = min(inCh, outputs.count)
        for ch in 0..<channels {
            let outBuf = outputs[ch]
            guard let outDst = outBuf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let outFrames = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(inFrames, outFrames)
            guard frames > 0 else {
                zeroBuffer(outBuf)
                continue
            }
            vDSP_vsmul(inSrc.advanced(by: ch), vDSP_Stride(inCh), &g, outDst, 1, vDSP_Length(frames))
            zeroTrailingBytes(outBuf, writtenBytes: frames * MemoryLayout<Float>.size)
        }

        var nextZeroIdx = channels
        if inCh == 1 && outputs.count >= 2 {
            let outBuf = outputs[1]
            if let outDst = outBuf.mData?.assumingMemoryBound(to: Float.self) {
                let outFrames = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
                let frames = min(inFrames, outFrames)
                if frames > 0 {
                    vDSP_vsmul(inSrc, 1, &g, outDst, 1, vDSP_Length(frames))
                    zeroTrailingBytes(outBuf, writtenBytes: frames * MemoryLayout<Float>.size)
                } else {
                    zeroBuffer(outBuf)
                }
            } else {
                zeroBuffer(outBuf)
            }
            nextZeroIdx = 2
        }

        for idx in nextZeroIdx..<outputs.count {
            zeroBuffer(outputs[idx])
        }

        return hasActiveAudio
    }
}

// =============================================================================
// MARK: - Real-Time CoreAudio C IOProc Entry Point
// =============================================================================

/// Top-level `nonisolated` C callback registered via `AudioDeviceCreateIOProcID`.
///
/// Using a `@convention(c)` function pointer with a plain `UnsafeMutablePointer<RTControlBlock>`
/// and direct `UnsafeBufferPointer<AudioBuffer>` indexing guarantees:
/// 1. Zero `@MainActor` executor checks (`_swift_task_isCurrentExecutor` / `SIGTRAP`).
/// 2. Zero ARC `_swift_retain`/`_swift_release` traffic on the real-time audio thread.
/// 3. Zero `_swift_getWitnessTable` metadata-lock calls or resilient `libswiftCoreAudio` dispatch.
///
/// Lifetime invariant: `inClientData` points to `TapControl`'s heap-allocated `RTControlBlock`,
/// which is owned by `AudioTapManager.TapState` until after `AudioDeviceStop` and
/// `AudioDeviceDestroyIOProcID` return synchronously (via `withExtendedLifetime`).
nonisolated func mySoundAudioDeviceIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData = inClientData else { return 0 } // OSStatus(0) == noErr without Darwin getter dispatch
    let block = clientData.assumingMemoryBound(to: RTControlBlock.self)
    let gainBitsPtr = UnsafeRawPointer(block)
        .advanced(by: MemoryLayout<RTControlBlock>.offset(of: \.gainBits)!)
        .assumingMemoryBound(to: UInt32.self)
    let vol = Float(bitPattern: mysound_atomic_load_u32(gainBitsPtr))
    let format = block.pointee.format

    let allInputs = AudioDSP.audioBuffers(from: inInputData)
    let inputs = AudioDSP.sliceBuffers(allInputs, from: format.inputBufferOffset)
    let outputs = AudioDSP.audioBuffers(from: UnsafePointer(outOutputData))

    let hasActiveAudio = AudioDSP.processAudioBuffers(
        inputs: inputs,
        outputs: outputs,
        format: format,
        gain: vol
    )
    if hasActiveAudio {
        let ticksPtr = UnsafeMutableRawPointer(block)
            .advanced(by: MemoryLayout<RTControlBlock>.offset(of: \.lastActiveTicks)!)
            .assumingMemoryBound(to: UInt64.self)
        mysound_atomic_store_u64(ticksPtr, mach_absolute_time())
    }
    return 0 // OSStatus(0) == noErr
}
