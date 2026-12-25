import CoreImage
import Foundation
import VideoToolbox

enum VideoError: LocalizedError {
    case malformed, unsupported, decode(OSStatus), render
    var errorDescription: String? {
        switch self {
        case .malformed: return "영상 패킷이 손상되었습니다. 다시 연결하세요."
        case .unsupported: return "지원하지 않는 H.264 영상 형식입니다."
        case .decode(let status): return "영상을 디코딩할 수 없습니다. (\(status))"
        case .render: return "미리보기 프레임을 만들 수 없습니다."
        }
    }
}

struct AccessUnit {
    let rotation: Int
    let mirrored: Bool
    var sps: Data?
    var pps: Data?
    var idr = false
    var video = Data()

    init(_ bytes: Data) throws {
        // The authenticated flags byte precedes the AVCC NALs. Bits 3–7 are reserved.
        guard let flags = bytes.first, flags & 0xf8 == 0 else { throw VideoError.malformed }
        rotation = Int(flags & 0x03)
        mirrored = flags & 0x04 != 0
        var offset = bytes.startIndex + 1
        var hasSlice = false
        while offset < bytes.endIndex {
            guard bytes.endIndex - offset >= 5 else { throw VideoError.malformed }
            let length = bytes[offset..<(offset+4)].reduce(0) { ($0 << 8) | Int($1) }
            let start = offset + 4
            guard length > 0, length <= bytes.endIndex - start else { throw VideoError.malformed }
            let end = start + length
            let type = bytes[start] & 0x1f
            switch type {
            case 7: sps = Data(bytes[start..<end])
            case 8: pps = Data(bytes[start..<end])
            default:
                if type == 5 { idr = true }
                if type == 1 || type == 5 { hasSlice = true }
                video.append(bytes[offset..<end])
            }
            offset = end
        }
        guard hasSlice, (sps == nil) == (pps == nil), !idr || sps != nil else { throw VideoError.malformed }
    }
}

/// Decode in order on the receive queue. No B frames or asynchronous reordering.
final class Decoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var lastSPS: Data?
    private var lastPPS: Data?

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    // Limit each axis, not just the pixel count: reject oversized or negative
    // dimensions before allocating a decode session, in either orientation.
    static func supports(_ size: CMVideoDimensions) -> Bool {
        (1...3840).contains(max(size.width, size.height)) &&
        (1...2160).contains(min(size.width, size.height))
    }

    private func configure(sps: Data, pps: Data) throws {
        if lastSPS == sps && lastPPS == pps { return }
        var description: CMVideoFormatDescription?
        let result = sps.withUnsafeBytes { a in
            pps.withUnsafeBytes { b in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: [a.bindMemory(to: UInt8.self).baseAddress!, b.bindMemory(to: UInt8.self).baseAddress!],
                    parameterSetSizes: [a.count, b.count], nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard result == noErr, let description else { throw VideoError.unsupported }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        guard Self.supports(size) else { throw VideoError.unsupported }
        if let session { VTDecompressionSessionInvalidate(session) }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw VideoError.decode(status) }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        lastSPS = sps
        lastPPS = pps
    }

    func decode(_ unit: AccessUnit) throws -> CVPixelBuffer? {
        if let sps = unit.sps, let pps = unit.pps { try configure(sps: sps, pps: pps) }
        guard let session, let format else { throw VideoError.unsupported }
        var dataBuffer: CMBlockBuffer?
        let length = unit.video.count
        let create = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length,
            flags: 0, blockBufferOut: &dataBuffer)
        guard create == noErr, let dataBuffer else { throw VideoError.decode(create) }
        let copy = unit.video.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: dataBuffer, offsetIntoDestination: 0, dataLength: length)
        }
        guard copy == noErr else { throw VideoError.decode(copy) }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sampleLength = length
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: dataBuffer, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleLength, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw VideoError.decode(status) }
        var image: CVPixelBuffer?
        var decodeStatus: OSStatus = noErr
        let result = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            code, _, buffer, _, _ in
            decodeStatus = code
            image = buffer
        }
        guard result == noErr, decodeStatus == noErr else { throw VideoError.decode(result == noErr ? decodeStatus : result) }
        return image
    }
}

struct Framing {
    var turns = 0
    var mirror = false
    var fill = false
}

/// The preview and virtual camera share this exact buffer, never SwiftUI overlays.
final class Compositor {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    // Keep the two pools alive across rotations. A slow consumer causes a
    // dropped render instead of new, unbounded allocations on every turn.
    private let landscape = Canvas(width: 1920, height: 1080)
    private let portrait = Canvas(width: 1080, height: 1920)

    private struct Canvas {
        let bounds: CGRect
        let pool: CVPixelBufferPool?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary

        init(width: Int, height: Int) {
            bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &created)
            pool = created
        }

        func nextBuffer() throws -> CVPixelBuffer? {
            guard let pool else { throw VideoError.render }
            var output: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &output)
            if status == kCVReturnWouldExceedAllocationThreshold { return nil }
            guard status == kCVReturnSuccess, let output else { throw VideoError.render }
            return output
        }
    }

    func render(_ buffer: CVPixelBuffer, rotation: Int, phoneMirrored: Bool, framing: Framing) throws -> CVPixelBuffer? {
        let orientation: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        var image = CIImage(cvPixelBuffer: buffer).oriented(orientation[rotation])
        // Mirror in the phone’s upright coordinates. The Mac toggle inverts
        // that choice, and its rotation turns the already-composed image.
        if phoneMirrored != framing.mirror { image = image.oriented(.upMirrored) }
        if framing.turns != 0 { image = image.oriented(orientation[framing.turns % 4]) }

        // Encoders can provide upright portrait pixels or rotated landscape
        // pixels. Choose by the final extent, not by the metadata alone.
        let source = image.extent
        let canvas = source.height > source.width ? portrait : landscape
        guard let output = try canvas.nextBuffer() else { return nil }
        let bounds = canvas.bounds
        let sx = bounds.width / source.width, sy = bounds.height / source.height
        let scale = framing.fill ? max(sx, sy) : min(sx, sy)
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: bounds.midX - source.midX * scale,
                                          ty: bounds.midY - source.midY * scale)
        // Clamp before interpolation so even the outermost scaled pixels are
        // opaque. Restore the finite extent for fit on non-native aspect ratios.
        let scaled = image.clampedToExtent().transformed(by: transform)
        let framed: CIImage
        if !framing.fill && sx != sy {
            framed = scaled.cropped(to: source.applying(transform))
                .composited(over: CIImage(color: .black)).cropped(to: bounds)
        } else {
            framed = scaled.cropped(to: bounds)
        }
        context.render(framed, to: output, bounds: bounds, colorSpace: colorSpace)
        return output
    }
}
