//
//  AudioCaptureEngine.swift
//  FlowDraft
//
//  Captures system audio from ONE target application via ScreenCaptureKit, slices
//  it into ~chunkDuration WAV packages (16 kHz mono 16-bit), tags each with its
//  source app, and emits them on an AsyncStream. CaptureCoordinator runs one
//  engine per app and merges their streams — per-app capture is the only way to
//  attribute audio to a source, since the OS pre-mixes any multi-app stream.
//
//  Concurrency model
//  -----------------
//  • `AudioCaptureEngine` is an **actor**: start()/stop() can never run their
//    critical sections concurrently, and a `generation` token guards against
//    actor reentrancy (a stop() that interleaves an in-flight start() can no
//    longer orphan a live SCStream).
//  • `AudioChunkBuilder` does all the per-buffer work and is touched ONLY on the
//    dedicated `sampleQueue` that ScreenCaptureKit calls us on (and that we also
//    use for the teardown flush) — which is why `@unchecked Sendable` is sound.
//

import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia

// MARK: - Capture target

/// What a single engine captures.
enum CaptureTarget: Sendable {
    /// One application (and its helper processes) by bundle id.
    case app(AudioSource)
    /// The entire display — every app's audio, mixed. Reliable for browsers /
    /// Electron apps whose audio is rendered in helper processes.
    case systemWide

    /// The source stamped onto chunks from this target.
    var source: AudioSource {
        switch self {
        case .app(let source): return source
        case .systemWide:      return .system
        }
    }
}

// MARK: - Engine

actor AudioCaptureEngine {

    /// What this engine captures. Chunks it emits are tagged with `target.source`.
    private let target: CaptureTarget
    private var source: AudioSource { target.source }

    private let sampleQueue: DispatchQueue
    private let onError: (@Sendable (CaptureError) -> Void)?

    private var stream: SCStream?
    private var builder: AudioChunkBuilder?
    private var isRunning = false
    private var generation: UInt64 = 0

    /// - Parameters:
    ///   - target: the app or whole-display audio to capture.
    ///   - onError: invoked (off the main actor) when the system tears the stream
    ///     down unexpectedly. The closure is responsible for hopping to whatever
    ///     actor it needs.
    init(target: CaptureTarget, onError: (@Sendable (CaptureError) -> Void)? = nil) {
        self.target = target
        // Per-target queue label keeps Instruments traces readable when several
        // engines run at once.
        self.sampleQueue = DispatchQueue(
            label: "com.flowdraft.audio.samples.\(target.source.bundleID)", qos: .userInitiated)
        self.onError = onError
    }

    /// Begin capturing this app's system audio. Returns a stream of finished WAV
    /// chunks. Throws `CaptureError` on permission / discovery / setup failure.
    func start() async throws -> AsyncStream<AudioChunk> {
        if isRunning { await stop() }
        isRunning = true
        generation &+= 1
        let myGeneration = generation

        // Resolving shareable content also triggers the Screen Recording TCC
        // prompt the first time, and throws if the user has denied it.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            isRunning = false
            throw CaptureError.screenRecordingDenied
        }

        guard let display = content.displays.first else {
            isRunning = false
            throw CaptureError.noDisplay
        }

        let filter: SCContentFilter
        switch target {
        case .app(let src):
            // Capture the target app AND its helper processes. Browsers and Electron
            // apps render audio in separate helper processes whose bundle ids are
            // sub-namespaces of the parent — e.g. YouTube audio in Chrome comes from
            // `com.google.Chrome.helper.renderer`, not `com.google.Chrome`. The prefix
            // match folds every helper in while keeping the group attributed to one app.
            let matching = content.applications.filter {
                $0.bundleIdentifier == src.bundleID || $0.bundleIdentifier.hasPrefix(src.bundleID + ".")
            }
            guard !matching.isEmpty else {
                isRunning = false
                throw CaptureError.streamSetupFailed("\(src.name) is no longer running")
            }
            filter = SCContentFilter(display: display, including: matching, exceptingWindows: [])

        case .systemWide:
            // Whole display, every app. `excludesCurrentProcessAudio` (set below) keeps
            // our own output out of the mix, so no app needs excluding here.
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = AppConfig.captureSampleRate
        config.channelCount = AppConfig.captureChannelCount
        // We never add a screen output, so no video frames reach us. The tiny
        // video plane below just minimizes the cost of what SCK renders internally.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)   // ~1 fps
        config.queueDepth = 6
        config.showsCursor = false

        let (chunkStream, continuation) = AsyncStream<AudioChunk>.makeStream(
            of: AudioChunk.self,
            bufferingPolicy: .bufferingNewest(8)   // freshest chunks survive backpressure
        )

        let builder = AudioChunkBuilder(
            source: source,
            queue: sampleQueue,
            continuation: continuation,
            onStreamError: { [weak self] error in
                Task { await self?.streamFailed(error) }
            }
        )

        let stream = SCStream(filter: filter, configuration: config, delegate: builder)
        do {
            try stream.addStreamOutput(builder, type: .audio, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
        } catch {
            continuation.finish()
            isRunning = false
            throw CaptureError.streamSetupFailed(error.localizedDescription)
        }

        // Reentrancy guard: a stop() may have run during the awaits above. If so,
        // immediately tear down the stream we just created instead of orphaning it.
        guard isRunning, generation == myGeneration else {
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(builder, type: .audio)
            builder.stop()   // flushes the tail and finishes the continuation
            return chunkStream
        }

        self.stream = stream
        self.builder = builder
        return chunkStream
    }

    /// Stop capture and flush the trailing partial chunk.
    func stop() async {
        guard isRunning || stream != nil else { return }
        isRunning = false
        generation &+= 1

        let current = stream
        let currentBuilder = builder
        stream = nil
        builder = nil

        if let current {
            try? await current.stopCapture()
            if let currentBuilder { try? current.removeStreamOutput(currentBuilder, type: .audio) }
        }
        // Flush the tail AFTER capture has fully stopped, so no buffers race the flush.
        currentBuilder?.stop()
    }

    /// Called when ScreenCaptureKit reports the stream stopped unexpectedly.
    private func streamFailed(_ error: Error) async {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1

        let current = stream
        let currentBuilder = builder
        stream = nil
        builder = nil

        if let current {
            try? await current.stopCapture()
            if let currentBuilder { try? current.removeStreamOutput(currentBuilder, type: .audio) }
        }
        currentBuilder?.stop()
        onError?(.streamStopped(error.localizedDescription))
    }
}

/// One-shot holder for the converter input block. Confined to the sample queue
/// and consumed synchronously inside `AVAudioConverter.convert`, so unchecked
/// Sendable is sound — it just lets us satisfy the @Sendable block signature
/// without capturing a mutable var or a non-Sendable buffer directly.
private final class ConverterInputSource: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var consumed = false
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
}

// MARK: - Chunk builder (runs on the dedicated sample queue)

/// Receives raw audio `CMSampleBuffer`s on `queue`, downmixes to mono Float32,
/// accumulates ~chunkDuration of audio, resamples to 16 kHz Int16, wraps as WAV,
/// applies a silence gate, and yields finished chunks.
///
/// All mutable state below is touched ONLY on `queue`, so `@unchecked Sendable`
/// is sound.
final class AudioChunkBuilder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    /// The app whose audio this builder packages — stamped onto every chunk.
    private let source: AudioSource
    private let queue: DispatchQueue
    private let continuation: AsyncStream<AudioChunk>.Continuation
    private let onStreamError: @Sendable (Error) -> Void

    // Destination format: 16 kHz mono Int16 (mono => interleaving is moot).
    private let dstFormat: AVAudioFormat

    // Source format state, derived from the FIRST real ASBD and rebuilt if it
    // ever changes mid-stream (so input and converter formats always match).
    private var srcSampleRate: Double = 0
    private var srcChannels: Int = 0
    private var converter: AVAudioConverter?

    // Mono Float32 accumulation at the SOURCE sample rate.
    private var monoAccumulator: [Float] = []
    private var targetSourceFrames = 0
    private var sequence: UInt64 = 0

    init(source: AudioSource,
         queue: DispatchQueue,
         continuation: AsyncStream<AudioChunk>.Continuation,
         onStreamError: @escaping @Sendable (Error) -> Void) {
        self.source = source
        self.queue = queue
        self.continuation = continuation
        self.onStreamError = onStreamError
        self.dstFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                       sampleRate: AppConfig.targetSampleRate,
                                       channels: AppConfig.targetChannels,
                                       interleaved: true)!
        super.init()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
        // SCK delivers on `queue` (the sampleHandlerQueue we registered), so we
        // can mutate accumulation state directly here.
        append(sampleBuffer)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError(error)
    }

    // MARK: Teardown

    /// Flush any trailing partial chunk and finish the stream. Safe to call from
    /// another executor: the flush hops onto `queue`.
    func stop() {
        queue.sync { self.flushLocked() }
        continuation.finish()
    }

    // MARK: Accumulation (queue-isolated)

    private func append(_ sb: CMSampleBuffer) {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return }

        if converter == nil || asbd.mSampleRate != srcSampleRate || Int(asbd.mChannelsPerFrame) != srcChannels {
            configureConverter(for: asbd)
        }
        guard converter != nil, targetSourceFrames > 0 else { return }

        let mono = Self.extractMono(from: sb, asbd: asbd, frames: frames)
        guard !mono.isEmpty else { return }
        monoAccumulator.append(contentsOf: mono)

        while monoAccumulator.count >= targetSourceFrames {
            let block = Array(monoAccumulator.prefix(targetSourceFrames))
            monoAccumulator.removeFirst(targetSourceFrames)
            emit(monoSource: block)
        }
    }

    private func flushLocked() {
        guard !monoAccumulator.isEmpty, converter != nil else { return }
        let block = monoAccumulator
        monoAccumulator.removeAll(keepingCapacity: false)
        emit(monoSource: block)   // silence gate inside still protects against silent tails
    }

    /// Rebuild the resampler for the actual incoming format. The converter input
    /// is MONO Float32 at the source rate (we downmix before converting), so it
    /// performs sample-rate conversion only.
    private func configureConverter(for asbd: AudioStreamBasicDescription) {
        srcSampleRate = asbd.mSampleRate
        srcChannels = max(1, Int(asbd.mChannelsPerFrame))
        targetSourceFrames = Int(srcSampleRate * AppConfig.chunkDuration)
        monoAccumulator.removeAll(keepingCapacity: true)

        guard srcSampleRate > 0,
              let srcMono = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: srcSampleRate,
                                          channels: 1,
                                          interleaved: false),
              let conv = AVAudioConverter(from: srcMono, to: dstFormat) else {
            converter = nil
            return
        }
        converter = conv
    }

    /// Resample one contiguous mono block (~chunkDuration) to 16 kHz Int16 in a
    /// single converter pass, wrap as WAV, gate on silence, and yield.
    private func emit(monoSource: [Float]) {
        guard let converter, !monoSource.isEmpty else { return }

        // Convert each chunk as a clean, self-contained block. Resetting clears the
        // resampler's filter state so we don't carry partial state across the
        // independent ~chunkDuration blocks (avoids seam clicks / withheld tails).
        converter.reset()

        guard let inBuf = AVAudioPCMBuffer(pcmFormat: converter.inputFormat,
                                           frameCapacity: AVAudioFrameCount(monoSource.count)) else { return }
        inBuf.frameLength = AVAudioFrameCount(monoSource.count)
        if let ch = inBuf.floatChannelData {
            monoSource.withUnsafeBufferPointer { src in
                if let base = src.baseAddress { ch[0].update(from: base, count: monoSource.count) }
            }
        }

        let ratio = AppConfig.targetSampleRate / srcSampleRate
        let outCapacity = AVAudioFrameCount(Double(monoSource.count) * ratio) + 1024
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: outCapacity) else { return }

        // AVAudioConverterInputBlock is @Sendable in Swift 6, so we can't capture a
        // mutable var or the non-Sendable AVAudioPCMBuffer directly. The block is
        // invoked synchronously on this thread, so a queue-confined holder is safe.
        let inputSource = ConverterInputSource(inBuf)
        var convError: NSError?
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if inputSource.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputSource.consumed = true
            outStatus.pointee = .haveData
            return inputSource.buffer
        }

        let status = converter.convert(to: outBuf, error: &convError, withInputFrom: inputBlock)
        // `.inputRanDry` is the EXPECTED terminal status here: we feed one finite
        // block, the input block then reports `.noDataNow`, and the converter drains
        // what it has — producing valid output frames in `outBuf`. Only `.error`
        // (or a populated `convError`) is a real failure; treating `.inputRanDry` as
        // failure (as the old code did) silently discarded every single chunk, so no
        // audio was ever transcribed.
        guard status != .error, convError == nil else {
            NSLog("FlowDraft: audio convert failed: \(convError?.localizedDescription ?? "status \(status.rawValue)")")
            return
        }

        let outFrames = Int(outBuf.frameLength)
        guard outFrames > 0, let int16 = outBuf.int16ChannelData else { return }

        var samples = [Int16](repeating: 0, count: outFrames)
        samples.withUnsafeMutableBufferPointer { dst in
            if let base = dst.baseAddress { base.update(from: int16[0], count: outFrames) }
        }

        guard WAVEncoder.rms(samples) >= AppConfig.silenceRMSThreshold else { return }

        let wav = WAVEncoder.encode(pcm16: samples, sampleRate: Int(AppConfig.targetSampleRate))
        sequence &+= 1
        continuation.yield(AudioChunk(id: sequence, wav: wav, capturedAt: Date(), source: source))
    }

    // MARK: PCM extraction / downmix

    /// Downmix a Float32 audio sample buffer to mono, handling both deinterleaved
    /// (one buffer per channel) and interleaved layouts via the ASBD flags.
    private static func extractMono(from sb: CMSampleBuffer,
                                    asbd: AudioStreamBasicDescription,
                                    frames: Int) -> [Float] {
        guard (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0, asbd.mBitsPerChannel == 32 else { return [] }
        let isInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0

        // Size the AudioBufferList correctly (it may hold N channel buffers).
        var sizeNeeded = 0
        let s0 = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: nil)
        guard s0 == noErr, sizeNeeded > 0 else { return [] }

        let ablRaw = UnsafeMutableRawPointer.allocate(
            byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let s1 = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: ablPtr,
            bufferListSize: sizeNeeded, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer)
        guard s1 == noErr, blockBuffer != nil else { return [] }

        let list = UnsafeMutableAudioBufferListPointer(ablPtr)
        var mono = [Float](repeating: 0, count: frames)

        if isInterleaved {
            guard let ab = list.first, let base = ab.mData else { return [] }
            let ch = max(1, Int(ab.mNumberChannels))
            let total = Int(ab.mDataByteSize) / MemoryLayout<Float>.size
            let n = min(frames, total / ch)
            let ptr = base.assumingMemoryBound(to: Float.self)
            let inv = 1.0 / Float(ch)
            for f in 0..<n {
                var sum: Float = 0
                for c in 0..<ch { sum += ptr[f * ch + c] }
                mono[f] = sum * inv
            }
            if n < frames { mono.removeLast(frames - n) }
        } else {
            let bufCount = list.count
            guard bufCount > 0 else { return [] }
            var usable = frames
            for i in 0..<bufCount {
                usable = min(usable, Int(list[i].mDataByteSize) / MemoryLayout<Float>.size)
            }
            guard usable > 0 else { return [] }
            for i in 0..<bufCount {
                guard let base = list[i].mData else { continue }
                let ptr = base.assumingMemoryBound(to: Float.self)
                for f in 0..<usable { mono[f] += ptr[f] }
            }
            let inv = 1.0 / Float(bufCount)
            for f in 0..<usable { mono[f] *= inv }
            if usable < frames { mono.removeLast(frames - usable) }
        }

        _ = blockBuffer   // keep the block buffer alive until extraction completes
        return mono
    }
}
