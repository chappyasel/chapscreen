import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// What to stream: a whole display or one window.
enum Target: Equatable, CustomStringConvertible {
    case display(CGDirectDisplayID)
    case window(CGWindowID)

    init?(_ s: String) {
        let parts = s.split(separator: ":")
        guard parts.count == 2, let id = UInt32(parts[1]) else { return nil }
        switch parts[0] {
        case "d": self = .display(id)
        case "w": self = .window(id)
        default: return nil
        }
    }

    var description: String {
        switch self {
        case .display(let id): return "d:\(id)"
        case .window(let id): return "w:\(id)"
        }
    }
}

/// One encoded H.264 access unit, length-prefixed (AVCC), plus the avcC record on keyframes.
struct Packet {
    var key: Bool
    var avcC: Data?
    var width: Int
    var height: Int
    var data: Data
    var timestampMicros: Double
}

struct CaptureError: Error, CustomStringConvertible {
    var description: String
}

/// Captures a display or window with ScreenCaptureKit and encodes it to H.264 with VideoToolbox.
final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    let maxDimension: Int
    let bitrate: Int
    let fps: Int
    /// Called on an encoder thread for every encoded frame.
    var onPacket: ((Packet) -> Void)?
    /// Called when ScreenCaptureKit stops the stream on its own, such as when the window closes.
    var onStopped: ((Error) -> Void)?

    private let sampleQueue = DispatchQueue(label: "chapscreen.capture")
    private var stream: SCStream?
    private var encoder: Encoder?
    private var lastPixelBuffer: CVPixelBuffer?
    private var keyRequested = false
    /// The captured area in global points (top-left origin), as it was when the stream started.
    private(set) var capturedRect: CGRect = .zero

    init(maxDimension: Int, bitrate: Int, fps: Int = 30) {
        self.maxDimension = maxDimension
        self.bitrate = bitrate
        self.fps = fps
    }

    var isRunning: Bool { stream != nil }

    func start(_ target: Target) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let filter: SCContentFilter
        switch target {
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw CaptureError(description: "That display is disconnected.")
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            capturedRect = CGDisplayBounds(id)
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw CaptureError(description: "That window closed.")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            capturedRect = window.frame
        }

        let scale = CGFloat(filter.pointPixelScale)
        let (width, height) = fit(filter.contentRect.width * scale, filter.contentRect.height * scale)
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 5
        config.showsCursor = true
        config.ignoreShadowsSingleWindow = true

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        self.stream = stream
        log("capturing \(target) at \(width)x\(height) px from \(capturedRect)")
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
        sampleQueue.async {
            self.encoder = nil
            self.lastPixelBuffer = nil
        }
        log("capture stopped")
    }

    /// Makes the next frame a keyframe. Re-encodes the last frame right away, because
    /// ScreenCaptureKit sends nothing while the screen is still.
    func requestKeyframe() {
        sampleQueue.async {
            self.keyRequested = true
            if let pb = self.lastPixelBuffer { self.encode(pb) }
        }
    }

    private func fit(_ w: CGFloat, _ h: CGFloat) -> (Int, Int) {
        let s = min(1, CGFloat(maxDimension) / max(w, h))
        return (Int(w * s) & ~1, Int(h * s) & ~1)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        lastPixelBuffer = pb
        encode(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("stream stopped: \(error.localizedDescription)")
        if self.stream === stream { self.stream = nil }
        onStopped?(error)
    }

    private func encode(_ pb: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if encoder == nil || encoder!.width != w || encoder!.height != h {
            encoder = Encoder(width: w, height: h, bitrate: bitrate, fps: fps) { [weak self] p in self?.onPacket?(p) }
            keyRequested = true
        }
        let force = keyRequested
        keyRequested = false
        encoder?.encode(pb, forceKey: force)
    }
}

/// A low-latency H.264 encoder: no B-frames, real-time rate control.
final class Encoder {
    let width: Int
    let height: Int
    private let session: VTCompressionSession
    private let onPacket: (Packet) -> Void

    init?(width: Int, height: Int, bitrate: Int, fps: Int, onPacket: @escaping (Packet) -> Void) {
        var session: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if status != noErr {
            log("low-latency encoder unavailable (\(status)), using the default one")
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        guard status == noErr, let session else {
            log("VTCompressionSessionCreate failed: \(status)")
            return nil
        }
        let props: [CFString: CFTypeRef] = [
            kVTCompressionPropertyKey_RealTime: kCFBooleanTrue,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse,
            kVTCompressionPropertyKey_AverageBitRate: bitrate as CFNumber,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 5 as CFNumber,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps as CFNumber,
        ]
        for (key, value) in props {
            let s = VTSessionSetProperty(session, key: key, value: value)
            if s != noErr { log("encoder property \(key) rejected: \(s)") }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.width = width
        self.height = height
        self.session = session
        self.onPacket = onPacket
    }

    deinit {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    func encode(_ pb: CVPixelBuffer, forceKey: Bool) {
        let props = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let width = self.width, height = self.height, onPacket = self.onPacket
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [NSDictionary]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
            var avcC: Data?
            if !notSync, let format = CMSampleBufferGetFormatDescription(sampleBuffer),
               let atoms = CMFormatDescriptionGetExtension(
                   format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? NSDictionary {
                avcC = atoms["avcC"] as? Data
            }
            let length = CMBlockBufferGetDataLength(block)
            var data = Data(count: length)
            data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            onPacket(Packet(key: !notSync, avcC: avcC, width: width, height: height, data: data,
                            timestampMicros: CMTimeGetSeconds(pts) * 1_000_000))
        }
    }
}
