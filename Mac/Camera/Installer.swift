import SwiftUI
import SystemExtensions

@main
struct CameraInstaller: App {
    @StateObject private var activation = Activation()
    var body: some Scene {
        Window("WildWebCam Camera", id: "camera") {
            VStack(spacing: 16) {
                Image(systemName: "video.fill").font(.largeTitle).foregroundStyle(.mint)
                Text("WildWebCam 카메라 등록").font(.title2.bold())
                Text(activation.status).multilineTextAlignment(.center).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                if activation.finished {
                    Button("닫기") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
                } else if !activation.pending {
                    Button("다시 시도") { activation.install() }
                }
            }
            .padding(30).frame(width: 420)
            .onAppear { activation.install() }
        }.windowResizability(.contentSize)
    }
}

final class Activation: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    @Published var status = "카메라 확장을 등록하고 있습니다."
    @Published var pending = false
    @Published var finished = false

    func install() {
        guard !pending, !finished else { return }
        pending = true
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: "com.wildsoft.wildwebcam.camera.extension", queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        status = "시스템 설정 → 일반 → 로그인 항목 및 확장 프로그램 → 카메라 확장 프로그램에서 WildWebCam을 허용하세요."
        NSLog("WildWebCam: approval required")
    }
    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension old: OSSystemExtensionProperties,
                 withExtension new: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        finished = true
        pending = false
        status = result == .completed ? "등록 완료. OBS의 비디오 캡처 장치에서 WildWebCam을 선택하세요." : "Mac을 재시동하면 카메라를 사용할 수 있습니다."
        NSLog("WildWebCam: %@", status)
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        pending = false
        status = "카메라 등록 실패: \(error.localizedDescription) (\((error as NSError).code))"
        NSLog("WildWebCam: %@", status)
    }
}
