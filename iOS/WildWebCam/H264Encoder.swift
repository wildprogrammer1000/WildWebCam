import Foundation
import VideoToolbox

final class H264Encoder {
    private let session: VTCompressionSession

    static let standard = VideoProfile(width: 1280, height: 720, fps: 30)
    let profile: VideoProfile
    private var firstFrame = true

    private static var specification: CFDictionary? {
        #if os(iOS) && !targetEnvironment(simulator)
        if #available(iOS 17.4, *) {
            return [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        }
        #endif
        return nil
    }

    static func supports(width: Int, height: Int) -> Bool {
        var id: CFString?
        return VTCopySupportedPropertyDictionaryForEncoder(
            width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification, encoderIDOut: &id, supportedPropertiesOut: nil
        ) == noErr
    }

    init?(profile: VideoProfile = H264Encoder.standard) {
        guard (1...3840).contains(profile.width), (1...2160).contains(profile.height),
              (1...60).contains(profile.fps) else { return nil }
        self.profile = profile
        var newSession: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: nil, width: Int32(profile.width), height: Int32(profile.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: Self.specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &newSession
        ) == noErr, let newSession else { return nil }
        session = newSession
        // 4 Mbps at 720p30. Higher frame rates reuse more inter-frame data.
        let pixelRatio = Double(profile.width * profile.height) / (1280 * 720)
        let rate = 4_000_000 * pow(pixelRatio, 0.85) * sqrt(Double(profile.fps) / 30)
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Main_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: max(500_000, Int(rate)),
            kVTCompressionPropertyKey_ExpectedFrameRate: profile.fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: profile.fps,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1.0
        ]
        guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(session) == noErr else { return nil }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func encode(_ buffer: CVPixelBuffer, timestamp: CMTime, rotation: UInt8, completion: @escaping (Data?) -> Void) {
        let options = firstFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        firstFrame = false
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: timestamp,
            duration: CMTime(value: 1, timescale: Int32(profile.fps)), frameProperties: options, infoFlagsOut: nil
        ) { status, flags, sample in
            guard status == noErr, !flags.contains(.frameDropped), let sample else { return completion(nil) }
            completion(Self.packet(sample, rotation: rotation))
        }
        if status != noErr { completion(nil) }
    }

    private static func packet(_ sample: CMSampleBuffer, rotation: UInt8) -> Data? {
        guard let block = sample.dataBuffer, let format = sample.formatDescription else { return nil }
        var result = Data([rotation])
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
            for index in 0...1 {
                var bytes: UnsafePointer<UInt8>?
                var count = 0
                var nalLength: Int32 = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &count,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLength
                ) == noErr, nalLength == 4, let bytes else { return nil }
                withUnsafeBytes(of: UInt32(count).bigEndian) { result.append(contentsOf: $0) }
                result.append(bytes, count: count)
            }
        }
        let count = CMBlockBufferGetDataLength(block)
        guard count > 0, count + result.count <= 4_194_304 - 16 else { return nil }
        let offset = result.count
        result.count += count
        let status = result.withUnsafeMutableBytes { contents in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: contents.baseAddress!.advanced(by: offset))
        }
        return status == noErr ? result : nil
    }
}
