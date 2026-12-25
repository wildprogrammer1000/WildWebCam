import CryptoKit
import Foundation
import VideoToolbox

/// Headless smoke test, using the actual iPhone encoder and Mac compositor.
/// No camera permissions, network, files or virtual output are involved.
@main
struct PipelineTest {
    static func main() throws {
        let client = Pairing(), server = Pairing()
        let tx = try server.establish(peerHello: client.hello, isClient: false)
        let rx = try client.establish(peerHello: server.hello, isClient: true)
        let identity = P256.Signing.PrivateKey()
        let verified = try tx.verifyClient(rx.clientProof(using: identity))
        precondition(verified == identity.publicKey.x963Representation && tx.code == rx.code)

        let decoder = Decoder(), compositor = Compositor()
        let hd = VideoProfile(width: 1280, height: 720, fps: 30)
        let full = VideoProfile(width: 1920, height: 1080, fps: 30)
        let uhd = VideoProfile(width: 3840, height: 2160, fps: 30)
        let profiles = [hd, full, uhd]
        func snapshot(_ selected: VideoProfile) throws {
            let settings = VideoSettings(front: false, profiles: profiles, selected: selected)
            let record = try tx.seal(settings.encode())
            let received = try VideoSettings(data: rx.open(record.dropFirst(4)))
            precondition(received == settings)
        }

        func roundTrip(_ source: CVPixelBuffer, encoder: H264Encoder, index: Int,
                       flags: UInt8, framing: Framing) throws -> Bool {
            let done = DispatchSemaphore(value: 0)
            var bytes: Data?
            encoder.encode(source, timestamp: CMTime(value: Int64(index), timescale: 30), rotation: flags) {
                bytes = $0
                done.signal()
            }
            guard done.wait(timeout: .now() + 3) == .success, let bytes else { throw VideoError.malformed }
            let unit = try AccessUnit(rx.open(tx.seal(bytes).dropFirst(4)))
            precondition(unit.rotation == Int(flags % 4) && unit.mirrored == (flags >= 4))
            guard let decoded = try decoder.decode(unit),
                  CVPixelBufferGetWidth(decoded) == CVPixelBufferGetWidth(source),
                  CVPixelBufferGetHeight(decoded) == CVPixelBufferGetHeight(source),
                  let image = try compositor.render(decoded, rotation: unit.rotation,
                                                    phoneMirrored: unit.mirrored, framing: framing)
            else { throw VideoError.render }
            try checkPixels(image, flags: flags, framing: framing)
            return unit.idr
        }

        try snapshot(hd)
        guard let encoder = H264Encoder(profile: hd) else { throw VideoError.unsupported }
        let source = try quadrants()
        var idrs = 0
        for frame in 0..<65 {
            try autoreleasepool {
                // Cross every phone orientation and mirror choice with Mac
                // mirror on/off, an extra 90° turn, and fit/fill (64 cases).
                let flags = UInt8(frame & 7)
                let framing = Framing(turns: (frame >> 4) & 1, mirror: frame & 8 != 0, fill: frame & 32 != 0)
                if try roundTrip(source, encoder: encoder, index: frame, flags: flags, framing: framing) {
                    idrs += 1
                }
            }
        }
        precondition(idrs >= 3)
        print("PASS: 65 H.264 frames, \(idrs) IDRs → encrypted records → 1920×1080 / 1080×1920 BGRA IOSurface; 64 orientation, mirror and fit/fill combinations with intact edges.")
        // Reuse the *same* decoder and ordered channels while replacing the
        // encoder. Check both first and subsequent records, including fallback.
        for profile in [full, uhd, hd] {
            try autoreleasepool {
                guard let changed = H264Encoder(profile: profile) else {
                    if profile == uhd {
                        print("SKIP: this Mac has no 3840×2160 H.264 encoder")
                        return
                    }
                    throw VideoError.unsupported
                }
                try snapshot(profile)
                let input = try quadrants(width: profile.width, height: profile.height)
                for frame in 0..<4 {
                    let isIDR = try roundTrip(input, encoder: changed, index: frame, flags: UInt8(frame + 4),
                                             framing: Framing())
                    precondition(frame != 0 || isIDR)
                }
                print("PASS: live decoder changed to \(profile.title) input → portrait and landscape 1080p output")
            }
        }
        for (width, height, supported): (Int32, Int32, Bool) in [
            (3840, 2160, true), (2160, 3840, true), (3841, 720, false), (720, 3841, false),
            (2161, 2161, false), (0, 1080, false), (-1, 2160, false)
        ] {
            precondition(Decoder.supports(CMVideoDimensions(width: width, height: height)) == supported)
        }
        try checkInputExtents(compositor)
    }

    private static func quadrants(width: Int = 1280, height: Int = 720) throws -> CVPixelBuffer {
        var source: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        let result = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &source)
        guard result == kCVReturnSuccess, let source,
              CVPixelBufferLockBaseAddress(source, []) == kCVReturnSuccess else { throw VideoError.render }
        defer { CVPixelBufferUnlockBaseAddress(source, []) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(source, 0)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        // Bright rim reveals even small crops or unexpected padding. Four
        // distinct grayscale regions make rotations and reflections unambiguous.
        for y in 0..<height {
            let row = luma.advanced(by: y * stride)
            memset(row, 235, width)
            if y >= 8 && y < height - 8 {
                memset(row + 8, y < height / 2 ? 40 : 152, width / 2 - 8)
                memset(row + width / 2, y < height / 2 ? 96 : 208, width / 2 - 8)
            }
        }
        let size = CVPixelBufferGetHeightOfPlane(source, 1) * CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        memset(CVPixelBufferGetBaseAddressOfPlane(source, 1), 128, size)
        return source
    }

    private static func checkPixels(_ image: CVPixelBuffer, flags: UInt8, framing: Framing,
                                    sourcePortrait: Bool = false) throws {
        let rotation = Int(flags % 4)
        let portrait = sourcePortrait != ((rotation + framing.turns) % 2 == 1)
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        precondition(width == (portrait ? 1080 : 1920) && height == (portrait ? 1920 : 1080))
        precondition(CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA)
        precondition(CVPixelBufferGetIOSurface(image) != nil)
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { throw VideoError.render }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        func sample(_ x: Int, _ y: Int) -> Int {
            let offset = y * CVPixelBufferGetBytesPerRow(image) + x * 4
            return Int(CVPixelBufferGetBaseAddress(image)!.load(fromByteOffset: offset, as: UInt8.self))
        }

        for x in [0, width / 4, width / 2, width - 1] {
            precondition(sample(x, 0) > 230 && sample(x, height - 1) > 230, "Top/bottom crop or padding")
        }
        for y in [0, height / 4, height / 2, height - 1] {
            precondition(sample(0, y) > 230 && sample(width - 1, y) > 230, "Left/right crop or padding")
        }
        let x = width / 4, y = height / 4
        let pixels = [sample(x, y), sample(3 * x, y), sample(x, 3 * y), sample(3 * x, 3 * y)]
        let levels = pixels.sorted()
        precondition(zip(levels, levels.dropFirst()).allSatisfy { $1 - $0 > 25 })
        let actual = pixels.map { levels.firstIndex(of: $0)! }
        var expected = [[0, 1, 2, 3], [2, 0, 3, 1], [3, 2, 1, 0], [1, 3, 0, 2]][rotation]
        if flags >= 4 { expected = [1, 0, 3, 2].map { expected[$0] } }
        if framing.mirror { expected = [1, 0, 3, 2].map { expected[$0] } }
        if framing.turns == 1 { expected = [2, 0, 3, 1].map { expected[$0] } }
        precondition(actual == expected, "flags=\(flags) \(framing): expected \(expected), got \(actual)")
    }

    private static func checkInputExtents(_ compositor: Compositor) throws {
        // Also exercise native portrait buffers rather than only rotated 16:9.
        let upright = try quadrants(width: 720, height: 1280)
        for rotation in 0..<4 {
            try autoreleasepool {
                let framing = Framing(turns: 1, mirror: true, fill: false)
                guard let image = try compositor.render(upright, rotation: rotation, phoneMirrored: false, framing: framing)
                else { throw VideoError.render }
                try checkPixels(image, flags: UInt8(rotation), framing: framing, sourcePortrait: true)
            }
        }

        // For 4:3, fit still pads the long axis while fill crops to cover it.
        let fourThree = try quadrants(width: 960, height: 720)
        for rotation in 0...1 {
            for fill in [false, true] {
                try autoreleasepool {
                    guard let image = try compositor.render(fourThree, rotation: rotation, phoneMirrored: false,
                                                            framing: Framing(fill: fill)),
                          CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { throw VideoError.render }
                    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                    let x = rotation == 0 ? 20 : 300, y = rotation == 0 ? 300 : 20
                    let offset = y * CVPixelBufferGetBytesPerRow(image) + 4 * x
                    let edge = CVPixelBufferGetBaseAddress(image)!.load(fromByteOffset: offset, as: UInt8.self)
                    precondition((edge < 8) == !fill)
                }
            }
        }
        print("PASS: upright 9:16 buffer switching; 4:3 and 3:4 fit/fill.")
    }
}
