import CoreMedia
import CoreVideo
import XCTest
@testable import WildWebCam

final class OutputFormatTests: XCTestCase {
    private func image(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &result)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(result)
    }

    func testLiveRotationChangesPreviewAndCameraSampleTogether() throws {
        let source = try image(1280, 720)
        let renderer = Compositor()
        let available = CGSize(width: 800, height: 480)
        for (phone, manual) in [(0,0), (1,0), (1,1), (3,0), (2,0), (0,3)] {
            try autoreleasepool {
                let portrait = !(phone + manual).isMultiple(of: 2)
                let output = try XCTUnwrap(renderer.render(source, rotation: phone, phoneMirrored: true,
                    framing: Framing(turns: manual)))
                let format = OutputFormat(output)
                let size = format.fitted(in: available)
                XCTAssertEqual(size.width, portrait ? 270 : 800, accuracy: 0.001)
                XCTAssertEqual(size.height, portrait ? 480 : 450, accuracy: 0.001)
                XCTAssertEqual(format.label, portrait ? "세로 9:16" : "가로 16:9")
                let sample = try CameraOutput.makeSample(output)
                let dimensions = CMVideoFormatDescriptionGetDimensions(try XCTUnwrap(sample.formatDescription))
                XCTAssertEqual(Int(dimensions.width), format.width)
                XCTAssertEqual(Int(dimensions.height), format.height)
                XCTAssertEqual(format.width, portrait ? 1080 : 1920)
                XCTAssertEqual(format.height, portrait ? 1920 : 1080)
                XCTAssertTrue(sample.imageBuffer === output)
            }
        }
    }

    func testUncompositedSensorFrameCannotBeSentAsOutput() throws {
        let source = try image(1280, 720)
        XCTAssertThrowsError(try CameraOutput.makeSample(source))
    }
}
