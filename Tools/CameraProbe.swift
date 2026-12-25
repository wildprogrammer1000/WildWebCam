import Foundation

/// Read-only probe: validates the output stream and format without taking
/// ownership of the virtual camera, opening a capture session, or sending frames.
/// From the project root:
/// swiftc Mac/Sources/WildWebCam/OBSCamera.swift Tools/CameraProbe.swift -o /tmp/WildWebCam-probe && /tmp/WildWebCam-probe
@main
struct CameraProbe {
    static func main() {
        guard OBSCamera.isAvailable() else {
            print("호환되는 OBS Virtual Camera 출력 스트림을 찾지 못했습니다.")
            exit(1)
        }
        print("OBS Virtual Camera: BGRA 출력 스트림 인식 (조회 전용, 실제 프레임 크기는 미검증)")
    }
}
