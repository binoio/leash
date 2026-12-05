import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One encoded H.264 access unit (AVCC: length-prefixed NAL units), as WebCodecs expects it.
public struct H264Chunk: Sendable {
    public let data: Data
    public let isKeyframe: Bool
    /// `avc1.PPCCLL` for `VideoDecoder.configure`.
    public let codec: String
    /// The avcC decoder configuration record; set on keyframes.
    public let avcC: Data?
    public let presentationTimeMs: Int64
}

/// Hardware H.264 encoding for screen sharing (VideoToolbox, low-latency rate control).
///
/// Screen content mostly sits still, so after a keyframe each frame only carries what changed:
/// far smaller than a JPEG of the whole screen. No B-frames (decode order == display order) and
/// a capped data rate keep frames small and steady enough for the relay's live-frame budget.
public final class H264Encoder: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public private(set) var bitrate: Int

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceNextKeyframe = true
    private let onChunk: (H264Chunk) -> Void

    /// - Parameters:
    ///   - bitrate: average bits per second; peaks are held to 1.5x that per second.
    public init(width: Int, height: Int, fps: Int, bitrate: Int = 1_000_000,
                onChunk: @escaping (H264Chunk) -> Void) throws {
        self.width = width & ~1
        self.height = height & ~1
        self.bitrate = bitrate
        self.onChunk = onChunk

        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(self.width), height: Int32(self.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let made else { throw H264EncoderError.create(status) }
        session = made

        func set(_ key: CFString, _ value: Any) {
            VTSessionSetProperty(made, key: key, value: value as CFTypeRef)
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, max(1, fps) as CFNumber)
        // A keyframe at least every 10 s, so a viewer that missed a keyframe request recovers.
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 10 as CFNumber)
        applyBitrate(bitrate)
        VTCompressionSessionPrepareToEncodeFrames(made)
    }

    deinit { invalidate() }

    public func invalidate() {
        lock.withLock {
            if let session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
            }
            session = nil
        }
    }

    /// Waits until every submitted frame has been emitted.
    public func flush() {
        if let session = lock.withLock({ self.session }) {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
    }

    /// The next encoded frame will be a keyframe (a viewer joined or lost frames).
    public func requestKeyframe() {
        lock.withLock { forceNextKeyframe = true }
    }

    /// Lowers (or raises) the target rate, e.g. after the relay refused a frame as too large.
    public func setBitrate(_ bps: Int) {
        lock.withLock { bitrate = max(200_000, bps) }
        applyBitrate(bitrate)
    }

    private func applyBitrate(_ bps: Int) {
        guard let session = lock.withLock({ self.session }) else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        let peakBytesPerSecond = bps * 3 / 2 / 8
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [peakBytesPerSecond, 1] as CFArray)
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, presentationTimeMs: Int64) {
        let (session, key): (VTCompressionSession?, Bool) = lock.withLock {
            defer { forceNextKeyframe = false }
            return (self.session, forceNextKeyframe)
        }
        guard let session else { return }
        let pts = CMTime(value: presentationTimeMs, timescale: 1000)
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self, let chunk = Self.chunk(from: sample, ptsMs: presentationTimeMs) else { return }
            self.onChunk(chunk)
        }
        if status != noErr && key { requestKeyframe() }
    }

    static func chunk(from sample: CMSampleBuffer, ptsMs: Int64) -> H264Chunk? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copied == noErr else { return nil }

        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first, (first[kCMSampleAttachmentKey_NotSync] as? Bool) == true {
            isKey = false
        }
        var avcC: Data?
        var codec = "avc1.4D401F"
        if let format = CMSampleBufferGetFormatDescription(sample),
           let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let record = atoms["avcC"] as? Data, record.count >= 4 {
            codec = codecString(avcC: record)
            if isKey { avcC = record }
        }
        return H264Chunk(data: data, isKeyframe: isKey, codec: codec, avcC: avcC, presentationTimeMs: ptsMs)
    }

    /// `avc1.PPCCLL` from an avcC record: profile, constraint flags, level (bytes 1-3).
    public static func codecString(avcC: Data) -> String {
        let b = [UInt8](avcC.prefix(4))
        guard b.count == 4 else { return "avc1.4D401F" }
        return String(format: "avc1.%02X%02X%02X", b[1], b[2], b[3])
    }
}

public enum H264EncoderError: Error {
    case create(OSStatus)
}
