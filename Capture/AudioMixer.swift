import AVFoundation
import CoreMedia
import Foundation

/// Tracks pause/resume intervals and shifts presentation timestamps so paused time
/// produces no frozen gap in video or audio tracks.
struct TimestampShifter: Sendable {
    private(set) var isPaused: Bool = false
    private var pauseBeganPTS: CMTime?
    private(set) var accumulatedPauseOffset: CMTime = .zero

    mutating func pause(at pts: CMTime) {
        guard !isPaused else { return }
        isPaused = true
        pauseBeganPTS = pts
    }

    mutating func resume(at pts: CMTime) {
        guard isPaused else { return }
        if let start = pauseBeganPTS, pts > start {
            accumulatedPauseOffset = CMTimeAdd(accumulatedPauseOffset, CMTimeSubtract(pts, start))
        }
        pauseBeganPTS = nil
        isPaused = false
    }

    func adjustedPTS(for rawPTS: CMTime) -> CMTime {
        CMTimeSubtract(rawPTS, accumulatedPauseOffset)
    }
}

/// Mixes ScreenCaptureKit system audio and microphone audio into ONE stereo 48 kHz PCM track.
final class AudioMixer: @unchecked Sendable {
    let targetSampleRate: Double = 48_000
    let targetChannels: Int = 2

    private let lock = NSLock()
    private var micRingBuffer: [Float] = []
    private let maxMicBufferSamples = 48_000 * 2 * 2 // 2 seconds stereo safety cap

    /// Pure mixing helper: sums system and mic stereo Float32 arrays with soft clipping.
    static func mixFloatSamples(system: [Float], mic: [Float]) -> [Float] {
        let count = max(system.count, mic.count)
        var output = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let s = i < system.count ? system[i] : 0
            let m = i < mic.count ? mic[i] : 0
            let sum = s + m
            output[i] = max(-1.0, min(1.0, sum))
        }
        return output
    }

    func pushMicrophoneBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let samples = extractStereoFloatSamples(from: sampleBuffer) else { return }
        lock.lock()
        micRingBuffer.append(contentsOf: samples)
        if micRingBuffer.count > maxMicBufferSamples {
            micRingBuffer.removeFirst(micRingBuffer.count - maxMicBufferSamples)
        }
        lock.unlock()
    }

    /// Mixes queued mic samples into a system audio buffer and returns a single-track stereo CMSampleBuffer.
    func mixWithSystemAudio(_ systemBuffer: CMSampleBuffer, adjustedPTS: CMTime, mixMicrophone: Bool) -> CMSampleBuffer? {
        guard let systemSamples = extractStereoFloatSamples(from: systemBuffer) else { return nil }

        let finalSamples: [Float]
        if mixMicrophone {
            lock.lock()
            let available = min(systemSamples.count, micRingBuffer.count)
            let micSlice: [Float]
            if available > 0 {
                micSlice = Array(micRingBuffer.prefix(available))
                micRingBuffer.removeFirst(available)
            } else {
                micSlice = []
            }
            lock.unlock()
            finalSamples = Self.mixFloatSamples(system: systemSamples, mic: micSlice)
        } else {
            finalSamples = systemSamples
        }

        return makeStereoCMSampleBuffer(from: finalSamples, pts: adjustedPTS)
    }

    /// Used when only microphone recording is enabled (no system audio).
    func normalizeMicrophoneOnly(_ micBuffer: CMSampleBuffer, adjustedPTS: CMTime) -> CMSampleBuffer? {
        guard let samples = extractStereoFloatSamples(from: micBuffer) else { return nil }
        return makeStereoCMSampleBuffer(from: samples, pts: adjustedPTS)
    }

    func clear() {
        lock.lock()
        micRingBuffer.removeAll()
        lock.unlock()
    }

    // MARK: - PCM Extraction & SampleBuffer Creation

    private func extractStereoFloatSamples(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return nil }

        let channels = Int(asbd.mChannelsPerFrame)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0

        var bufferListSizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSizeNeeded > 0 else { return nil }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPointer = rawABL.assumingMemoryBound(to: AudioBufferList.self)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPointer,
            bufferListSize: bufferListSizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPointer)
        var stereo = [Float](repeating: 0, count: numFrames * 2)

        if isFloat {
            if isNonInterleaved {
                guard let leftPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return nil }
                let rightPtr = (buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil) ?? leftPtr
                for i in 0..<numFrames {
                    stereo[i * 2] = leftPtr[i]
                    stereo[i * 2 + 1] = rightPtr[i]
                }
            } else {
                guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return nil }
                if channels == 1 {
                    for i in 0..<numFrames {
                        let v = ptr[i]
                        stereo[i * 2] = v
                        stereo[i * 2 + 1] = v
                    }
                } else {
                    for i in 0..<numFrames {
                        stereo[i * 2] = ptr[i * channels]
                        stereo[i * 2 + 1] = ptr[i * channels + 1]
                    }
                }
            }
        } else {
            // Int16 fallback
            guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Int16.self) else { return nil }
            let inv = 1.0 / Float(Int16.max)
            for i in 0..<numFrames {
                let l = Float(ptr[i * max(channels, 1)]) * inv
                let r = channels > 1 ? Float(ptr[i * channels + 1]) * inv : l
                stereo[i * 2] = l
                stereo[i * 2 + 1] = r
            }
        }

        // Linear resample if source sample rate differs from 48 kHz
        if abs(asbd.mSampleRate - targetSampleRate) > 1.0, asbd.mSampleRate > 0 {
            let ratio = targetSampleRate / asbd.mSampleRate
            let outFrames = max(1, Int((Double(numFrames) * ratio).rounded()))
            var resampled = [Float](repeating: 0, count: outFrames * 2)
            for i in 0..<outFrames {
                let srcPos = Double(i) / ratio
                let idx0 = min(numFrames - 1, Int(srcPos))
                let idx1 = min(numFrames - 1, idx0 + 1)
                let frac = Float(srcPos - Double(idx0))
                resampled[i * 2] = stereo[idx0 * 2] * (1 - frac) + stereo[idx1 * 2] * frac
                resampled[i * 2 + 1] = stereo[idx0 * 2 + 1] * (1 - frac) + stereo[idx1 * 2 + 1] * frac
            }
            return resampled
        }

        return stereo
    }

    private func makeStereoCMSampleBuffer(from interleavedStereo: [Float], pts: CMTime) -> CMSampleBuffer? {
        let frameCount = interleavedStereo.count / 2
        guard frameCount > 0 else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            return nil
        }

        let byteCount = interleavedStereo.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            return nil
        }

        let copyStatus = interleavedStereo.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(targetSampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr else { return nil }
        return sampleBuffer
    }
}
