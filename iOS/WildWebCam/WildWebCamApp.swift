import SwiftUI
import AVFoundation

private let mint = Color(red: 85 / 255, green: 233 / 255, blue: 189 / 255)
private let navy = Color(red: 9 / 255, green: 15 / 255, blue: 26 / 255)
private let glass = Color.black.opacity(0.61)

@main
struct WildWebCamApp: App {
    var body: some Scene {
        WindowGroup {
            CameraScreen().preferredColorScheme(.dark)
        }
    }
}

private struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @StateObject private var orientation = CameraRotation()
    @State private var showConnection = false
    @State private var showSettings = false
    @State private var confirmForget = false
    @State private var pinchStart: CGFloat?
    @State private var zoomVisible = false
    @State private var fadeTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    private var isVerifying: Bool {
        if case .verifying = model.state { return true }
        return false
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.ready {
                viewfinder.ignoresSafeArea()
                cameraOverlay
            } else if model.denied {
                message("설정에서 카메라 접근을 허용하세요.", button: "설정 열기") {
                    openURL(URL(string: UIApplication.openSettingsURLString)!)
                }
            } else if let error = model.error {
                message(error, button: "다시 시도") { Task { await model.activate() } }
            } else {
                ProgressView().tint(mint)
            }
        }
        .background(CameraWindow(orientation: orientation))
        .onChange(of: orientation.turns) { _, _ in resetPinch() }
        .onDisappear { orientation.stop() }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: isVerifying) { _, verifying in
            if verifying { showSettings = false; showConnection = false; confirmForget = false; resetPinch() }
        }
        .onChange(of: model.device) { _, _ in resetPinch() }
        .alert("등록된 Mac을 잊을까요?", isPresented: $confirmForget) {
            Button("취소", role: .cancel) {}
            Button("등록 해제", role: .destructive, action: model.forgetMac)
        } message: {
            Text("연결이 즉시 끊기고 다음에 연결할 때 다시 코드를 확인합니다.")
        }
        .task(id: phase) {
            switch phase {
            case .active:
                orientation.start()
                await model.activate()
            case .background:
                orientation.stop()
                resetPinch()
                showConnection = false
                showSettings = false
                model.deactivate()
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification, object: model.capture.session)) { _ in
            model.capture.queue.async { [capture = model.capture] in
                capture.server.stop("다른 앱이 카메라를 사용해 전송을 중지했습니다.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification, object: model.capture.session)) { _ in
            model.deactivate()
            model.error = "카메라 연결이 끊어졌습니다. 다시 시도하세요."
        }
    }

    private var crosswise: Bool { !orientation.turns.isMultiple(of: 2) }

    // The preview layer compensates for its own transform via AVFoundation.
    // Only the controls need the difference between gravity and the scene.
    private var cameraOverlay: some View {
        GeometryReader { area in
            let width = crosswise ? area.size.height : area.size.width
            let height = crosswise ? area.size.width : area.size.height
            ZStack(alignment: .topLeading) {
                if case let .verifying(id, code) = model.state {
                    approval(id: id, code: code)
                } else {
                    controls
                        .allowsHitTesting(!showConnection && !showSettings)
                        .accessibilityHidden(showConnection || showSettings)
                    if showSettings, let settings = model.videoSettings {
                        Color.black.opacity(0.40).onTapGesture { showSettings = false }
                        CameraOptions(settings: settings, deviceName: "이 기기",
                                      applying: false, apply: { profile in
                            model.setVideoProfile(profile)
                            showSettings = false
                        }, close: { showSettings = false })
                            .frame(width: min(386, max(0, width - 24)), height: min(508, max(0, height - 24)))
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                            .position(x: width / 2, y: height / 2)
                    } else if showConnection {
                        Color.black.opacity(0.28)
                            .onTapGesture { showConnection = false }
                        ViewThatFits(in: .vertical) {
                            connectionOptions.fixedSize(horizontal: false, vertical: true)
                            ScrollView { connectionOptions }
                        }
                        .frame(width: min(282, max(0, width - 32)))
                        .background(navy.opacity(0.96), in: RoundedRectangle(cornerRadius: 22))
                        .clipShape(RoundedRectangle(cornerRadius: 22))
                        .padding(16)
                    }
                }
            }
            .frame(width: width, height: height)
            .rotationEffect(.degrees(Double(orientation.turns * 90)))
            .position(x: area.size.width / 2, y: area.size.height / 2)
        }
    }

    // Only the camera layer extends underneath the notch and home indicator.
    // Controls are kept in the safe area, independently of the image transform.
    private var viewfinder: some View {
        GeometryReader { geometry in
            Group {
                #if targetEnvironment(simulator)
                if let image = model.image {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .scaleEffect(model.zoom)
                }
                #else
                CameraPreview(session: model.capture.session, device: model.device)
                #endif
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // Under portrait lock the physical left–right axis may be the
            // window's Y axis. The Mac mirrors after its own upright rotation.
            .scaleEffect(x: model.mirrored && !crosswise ? -1 : 1,
                         y: model.mirrored && crosswise ? -1 : 1)
            .clipped()
            .contentShape(Rectangle())
            .gesture(zoomGesture)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("카메라 확대")
            .accessibilityValue(zoomLabel)
            .accessibilityAdjustableAction { direction in
                model.setZoom(model.zoom + (direction == .increment ? 0.25 : -0.25))
                showZoomTemporarily()
            }
        }
    }

    private var zoomLabel: String { String(format: "%.1f×", model.zoom) }

    private var zoomGesture: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.005)
            .onChanged { value in
                guard !isVerifying, !showConnection, !showSettings else { return }
                if pinchStart == nil {
                    pinchStart = model.zoom
                    fadeTask?.cancel()
                    zoomVisible = true
                }
                let zoom = (pinchStart ?? model.zoom) * value.magnification
                model.setZoom(min(model.maxZoom, max(model.minZoom, zoom)))
            }
            .onEnded { _ in
                pinchStart = nil
                showZoomTemporarily()
            }
    }

    private func showZoomTemporarily() {
        fadeTask?.cancel()
        zoomVisible = true
        fadeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(850))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.18)) { zoomVisible = false } }
        }
    }

    private func resetPinch() {
        fadeTask?.cancel()
        pinchStart = nil
        zoomVisible = false
    }

    private var controls: some View {
        ZStack {
            if zoomVisible {
                Text(zoomLabel)
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                    .padding(.horizontal, 20).frame(height: 46)
                    .background(glass, in: Capsule()).foregroundStyle(.white)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    connectionBadge
                    Spacer(minLength: 6)
                    if let settings = model.videoSettings {
                        Button {
                            resetPinch()
                            showSettings = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 20, weight: .semibold))
                        }
                        .buttonStyle(CameraButton())
                        .accessibilityLabel("영상 설정")
                        .accessibilityValue(settings.selected.title)
                        .accessibilityIdentifier("camera.video.settings")
                    }
                    Button {
                        resetPinch()
                        model.flip()
                    } label: {
                        Image(systemName: "camera.rotate.fill")
                            .font(.system(size: 21, weight: .medium))
                    }
                    .buttonStyle(CameraButton())
                    .accessibilityLabel(model.device?.position == .front ? "후면 카메라로 전환" : "전면 카메라로 전환")
                    .accessibilityIdentifier("camera.flip")
                    Button(action: model.toggleMirror) {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            .font(.system(size: 20, weight: .semibold))
                    }
                    .buttonStyle(CameraButton(selected: model.mirrored))
                    .accessibilityLabel("좌우 반전")
                    .accessibilityValue(model.mirrored ? "켬" : "끔")
                    .accessibilityAddTraits(model.mirrored ? .isSelected : [])
                    .accessibilityIdentifier("camera.mirror")
                }
                Spacer(minLength: 0)
                if let error = model.error {
                    Text(error).font(.subheadline).multilineTextAlignment(.center)
                        .padding(14).background(glass, in: RoundedRectangle(cornerRadius: 18))
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    private var status: String {
        switch model.state {
        case .stopped: model.paused ? "일시 정지" : "연결 중지"
        case .starting: "준비 중"
        case .waiting: "연결 대기"
        case .verifying: "코드 확인"
        case .streaming: model.connectionMode ?? "전송 중"
        }
    }

    private var connectionBadge: some View {
        Button { showConnection = true } label: {
            HStack(spacing: 8) {
                Circle().fill(model.state == .streaming ? mint : model.state.active ? .white.opacity(0.65) : .orange)
                    .frame(width: 8, height: 8)
                Text(status).font(.system(size: 14, weight: .semibold, design: .rounded)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.7))
            }
            .padding(.horizontal, 14).frame(height: 38)
            .background(glass, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.14)))
            .frame(minHeight: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("연결 관리, " + status)
        .accessibilityIdentifier("camera.connection")
    }

    private var connectionOptions: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("연결 관리").font(.headline)
                Spacer()
                Text(status).font(.subheadline.weight(.semibold)).foregroundStyle(mint)
                Button { showConnection = false } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2)
                        .foregroundStyle(.secondary).frame(width: 36, height: 36)
                }.accessibilityLabel("닫기")
            }
            HStack {
                Label("Wi-Fi", systemImage: "wifi")
                Spacer()
                Text(model.address ?? "연결 안 됨").monospacedDigit().textSelection(.enabled)
            }.font(.subheadline)
            if model.state == .waiting {
                Text(model.hasTrustedMac ? "Mac에서 이 기기를 선택하면 바로 연결됩니다." : "Mac에서 이 기기를 선택한 후 두 화면의 코드를 확인하세요.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Button {
                showConnection = false
                model.setSharing(!model.state.active)
            } label: {
                Label(model.state.active ? "공유 일시 정지" : "연결 대기 재개",
                      systemImage: model.state.active ? "pause.circle" : "play.circle")
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            }.tint(mint)
            if model.hasTrustedMac {
                Button(role: .destructive) {
                    showConnection = false
                    confirmForget = true
                } label: {
                    Label("Mac 등록 해제", systemImage: "lock.open")
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                }
            }
        }.padding(18)
    }

    private func approval(id: UUID, code: String) -> some View {
        ZStack {
            Color.black.opacity(0.38).ignoresSafeArea()
            ViewThatFits(in: .vertical) {
                approvalCard(id: id, code: code)
                ScrollView { approvalCard(id: id, code: code) }
            }.frame(maxWidth: 382).padding(16)
        }
    }

    private func approvalCard(id: UUID, code: String) -> some View {
        VStack(spacing: 15) {
            Text("Mac 연결 허용").font(.title3.bold())
            Text("두 화면의 코드가 일치할 때만 허용하세요.").font(.subheadline)
            Text(code).font(.system(size: 36, weight: .bold, design: .monospaced))
                .tracking(4).foregroundStyle(mint)
            Text(model.hasTrustedMac
                 ? "기존 Mac 대신 이 Mac을 기억합니다. 다음부터는 확인 없이 연결됩니다."
                 : "이 Mac을 기억합니다. 다음부터는 확인 없이 연결됩니다.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("거절") { model.decide(id, allow: false) }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                Button("허용 및 기억") { model.decide(id, allow: true) }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(mint, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(navy)
            }.font(.headline).buttonStyle(.plain)
            Button("공유 일시 정지") { model.setSharing(false) }.font(.subheadline).tint(.secondary)
        }
        .padding(20).background(navy.opacity(0.97), in: RoundedRectangle(cornerRadius: 26))
    }

    private func message(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "video.slash").font(.largeTitle)
            Text(text).multilineTextAlignment(.center)
            Button(button, action: action).tint(mint)
        }.padding(24)
    }
}

private struct CameraButton: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected ? navy : .white)
            .frame(width: 48, height: 48)
            .background(selected ? mint : glass, in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.14)))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
    }
}

private final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var rotation: AVCaptureDevice.RotationCoordinator?
    var observation: NSKeyValueObservation?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRotation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateRotation()
    }

    func updateRotation() {
        guard window != nil, let connection = preview.connection else { return }
        if connection.isVideoMirroringSupported,
           connection.automaticallyAdjustsVideoMirroring || connection.isVideoMirrored {
            // Mirror exactly once in view coordinates, not in sensor coordinates.
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if let angle = rotation?.videoRotationAngleForHorizonLevelPreview,
           connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let device: AVCaptureDevice?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.preview.videoGravity = .resizeAspectFill
        view.preview.session = session
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        guard let device else { return }
        guard device !== view.rotation?.device else {
            view.updateRotation()
            return
        }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: view.preview)
        view.rotation = coordinator
        view.observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak view] _, _ in
            DispatchQueue.main.async { view?.updateRotation() }
        }
    }
}
