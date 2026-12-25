#if targetEnvironment(simulator)
import AVFoundation
import CoreGraphics

// Synthetic camera is never compiled into iPhone builds. The moving bar
// makes a frozen decoder distinguishable from a live stream in OBS.
final class TestCamera {
    private let timer: DispatchSourceTimer
    private var frame = 0
    private var pool: CVPixelBufferPool?

    init(queue: DispatchQueue) {
        timer = DispatchSource.makeTimerSource(queue: queue)
        let settings: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: 1280, kCVPixelBufferHeightKey: 720,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        CVPixelBufferPoolCreate(nil, nil, settings as CFDictionary, &pool)
    }

    deinit { timer.cancel() }

    func start(send: @escaping (CVPixelBuffer, CMTime, CGImage?) -> Void) {
        timer.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333))
        timer.setEventHandler { [weak self] in
            guard let self, let pool = self.pool else { return }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else { return }
            let image = self.draw(into: pixel)
            send(pixel, CMClockGetTime(CMClockGetHostTimeClock()), image)
            self.frame += 1
        }
        timer.resume()
    }

    private func draw(into pixel: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: 1280, height: 720,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        let stripes = [0x55e9bd, 0x3fbab8, 0x378dcc, 0x615ad1, 0xbd6fc5, 0xff8080, 0xfbb657, 0xffe699]
        for (index, rgb) in stripes.enumerated() {
            ctx.setFillColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                             blue: CGFloat(rgb & 255) / 255, alpha: 1)
            ctx.fill(CGRect(x: index * 160, y: 0, width: 160, height: 720))
        }
        ctx.setFillColor(red: 0.033, green: 0.049, blue: 0.088, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 150))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: (frame % 120) * 10, y: 35, width: 90, height: 80))
        return frame % 3 == 0 ? ctx.makeImage() : nil
    }
}
#endif
