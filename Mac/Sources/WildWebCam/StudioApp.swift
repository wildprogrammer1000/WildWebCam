import RelayWire
import AVFoundation
import SwiftUI

private let mint = Color(red: 85/255, green: 233/255, blue: 189/255)
private let navy = Color(red: 9/255, green: 15/255, blue: 26/255)
private let muted = Color(red: 0.61, green: 0.67, blue: 0.75)

@main
struct StudioApp: App {
    @StateObject private var studio = Studio()

    init() {
        // Developer USB enrollment: print only this Mac’s public identity.
        if CommandLine.arguments.contains("--public-key") {
            do {
                let identity = try MacIdentity.load()
                FileHandle.standardOutput.write(identity.publicKey.x963Representation)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data(error.localizedDescription.utf8))
                exit(1)
            }
        }
    }
    var body: some Scene {
        Window("WildWebCam", id: "studio") {
            StudioView(studio: studio)
                .preferredColorScheme(.dark)
                .onDisappear { studio.disconnect() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in studio.disconnect() }
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .defaultSize(width: 1120, height: 630)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
    }
}

private struct Preview: NSViewRepresentable {
    let display: AVSampleBufferDisplayLayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = display
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

private struct StudioView: View {
    @ObservedObject var studio: Studio
    @StateObject private var directory = DeviceDirectory()
    @State private var manual = false
    @State private var address = ""
    @FocusState private var typingAddress: Bool
    @State private var help = false
    @State private var showSettings = false
    @State private var showDevice = false
    @State private var available = false
    @State private var paused = false
    @State private var hudVisible = true
    @State private var hoveringControls = false
    @State private var lastMovement = ContinuousClock.now
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var live: Bool { studio.phase == .live }
    private var idle: Bool { studio.phase == .idle }
    private var keepVisible: Bool { hoveringControls || help || showDevice || showSettings || voiceOver }

    var body: some View {
        ZStack {
            // Only the preview layer displays the buffer shared with OBS.
            Preview(display: studio.layer)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            if !live { waiting }
            VStack(spacing: 12) {
                header
                Spacer(minLength: 0)
                if live {
                    if let error = studio.outputError ?? studio.message {
                        warning(error).padding(12).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
                    }
                    controls
                        .onHover { hoveringControls = $0 }
                        .opacity(hudVisible ? 1 : 0)
                        .allowsHitTesting(hudVisible)
                        .accessibilityHidden(!hudVisible)
                }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 24)
        }
        .background(.black)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard live, case .active = phase else { return }
            lastMovement = .now
            if !hudVisible { withAnimation(.easeOut(duration: 0.12)) { hudVisible = true } }
        }
        .onChange(of: live) {
            showDevice = false
            showSettings = false
            hoveringControls = false
        }
        .task(id: live && !keepVisible ? hudVisible : nil) {
            guard live, !keepVisible else {
                hudVisible = true
                return
            }
            guard hudVisible else { return }
            // Pointer movement shifts the deadline without spawning a task per event.
            lastMovement = .now
            while lastMovement + .seconds(3) > .now {
                do { try await Task.sleep(until: lastMovement + .seconds(3), clock: .continuous) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) { hudVisible = false }
        }
        .ignoresSafeArea()
        .frame(minWidth: 460, minHeight: 500)
        .task(id: live) {
            // Registration can finish while previewing. Attach once, not after a user pause.
            repeat {
                let detected = await Task.detached { CameraOutput.isAvailable() }.value
                guard !Task.isCancelled else { return }
                available = detected
                if detected {
                    if live && !paused && !studio.output && !studio.switching { studio.toggleOutput() }
                    return
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            } while !Task.isCancelled
        }
        .onAppear { directory.start() }
        .onDisappear { directory.stop() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if live, let device = studio.selected {
                Button { showDevice.toggle() } label: {
                    HStack(spacing: 8) {
                        Circle().fill(mint).frame(width: 7, height: 7)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text(device.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                                Text(device.method).foregroundStyle(mint)
                            }
                            Text(device.method).foregroundStyle(mint)
                        }
                        Image(systemName: "chevron.down").font(.caption.bold())
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14).frame(height: 40).hudCapsule()
                }
                .buttonStyle(.plain).help("기기 전환 및 연결 해제")
                .accessibilityLabel("\(device.name), \(device.method), 기기 전환 및 연결 해제")
                .popover(isPresented: $showDevice, arrowEdge: .bottom) {
                    deviceMenu(current: device)
                }
            }
            Spacer(minLength: 0)
            if live, let settings = studio.videoSettings {
                Button { showSettings.toggle() } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            Text(settings.selected.summary).monospacedDigit()
                            Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(mint)
                        }.padding(.horizontal, 14)
                        Image(systemName: "slider.horizontal.3").foregroundStyle(mint).frame(width: 40)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(height: 40).hudCapsule()
                }
                .buttonStyle(.plain).help("영상 설정 · 촬영 해상도와 프레임 속도")
                .accessibilityLabel("영상 설정, " + settings.selected.summary)
                .accessibilityIdentifier("video.settings")
                .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                    videoMenu(settings)
                }
            }
            tool("사용 방법", "questionmark.circle") { help.toggle() }
                .hudCapsule()
                .popover(isPresented: $help) { instructions }
            tool("전체 화면 전환", "arrow.up.left.and.arrow.down.right") {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }.hudCapsule()
        }
        .padding(.leading, 66)
        .onHover { hoveringControls = $0 }
        .opacity(hudVisible ? 1 : 0)
        .allowsHitTesting(hudVisible)
        .accessibilityHidden(!hudVisible)
        .overlay(alignment: .trailing) {
            if studio.output && !hudVisible {
                Label("카메라 공유 중", systemImage: "video.fill")
                    .font(.callout.bold()).foregroundStyle(mint)
                    .padding(.horizontal, 14).frame(height: 34).hudCapsule()
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if let format = studio.outputFormat {
                Text(format.label + "  ·  " + studio.stats)
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .padding(.horizontal, 12).frame(height: 28).hudCapsule()
                    .help("카메라 입력: " + studio.inputResolution + " · H.264")
            }
            HStack(spacing: 4) {
                tool("좌우 반전", "arrow.left.and.right.righttriangle.left.righttriangle.right", studio.framing.mirror) {
                    studio.framing.mirror.toggle()
                }
                tool("90° 회전", "rotate.right", studio.framing.turns != 0) {
                    studio.framing.turns = (studio.framing.turns + 1) % 4
                }
                tool("화면 채우기", "viewfinder", studio.framing.fill) {
                    studio.framing.fill.toggle()
                }
                tool("구도 초기화", "arrow.counterclockwise") { studio.framing = Framing() }
                Rectangle().fill(.white.opacity(0.24)).frame(width: 1, height: 22).padding(.horizontal, 8)
                if available || studio.output {
                    Button {
                        paused = studio.output
                        studio.toggleOutput()
                    } label: {
                        Label(studio.switching ? "전환 중…" : studio.output ? "카메라 공유 중" : "공유 재개",
                              systemImage: studio.output ? "video.fill" : "video.slash.fill")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 140, height: 40)
                            .foregroundStyle(studio.output ? navy : .white)
                            .background(studio.output ? mint : .white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain).disabled(studio.switching)
                    .help(studio.output ? "WildWebCam 장치로 보내는 영상 일시 정지" : "WildWebCam 장치로 영상 공유")
                } else {
                    Button { help = true } label: {
                        Label("장치 등록 안내", systemImage: "video.badge.exclamationmark")
                            .frame(width: 140, height: 40).foregroundStyle(.orange)
                    }.buttonStyle(.plain)
                }
            }
            .padding(7).hudCapsule()
        }
    }

    private var waiting: some View {
        ZStack {
            RadialGradient(colors: [Color(red: 0.06, green: 0.16, blue: 0.18), navy],
                           center: .center, startRadius: 30, endRadius: 470)
            VStack(spacing: 16) {
                if idle {
                    HStack(spacing: 10) {
                        Image(systemName: "video.fill").foregroundStyle(mint)
                        Text("WildWebCam")
                    }.font(.system(size: 27, weight: .bold, design: .rounded))
                    Text("휴대폰에서 WildWebCam을 열고 연결할 기기를 선택하세요.")
                        .foregroundStyle(muted)
                    connectPanel.padding(.top, 8)
                    Text(paused ? "카메라 공유가 일시 정지되어 있습니다." : "연결하면 카메라 접근 권한이 있는 앱에서 WildWebCam 영상을 볼 수 있습니다.")
                        .font(.caption).foregroundStyle(muted).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                } else {
                    if let selected = studio.selected { deviceLabel(selected).padding(.bottom, 10) }
                    if studio.phase == .verifying {
                        Text("휴대폰과 코드가 같나요?").font(.headline)
                        Text(studio.code).font(.system(size: 46, weight: .semibold, design: .monospaced))
                            .tracking(6).foregroundStyle(mint)
                        Text("코드가 일치하면 휴대폰에서 ‘허용 및 기억’을 누르세요.").foregroundStyle(muted)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(studio.phase == .waiting ? "휴대폰에서 WildWebCam을 여세요" : "휴대폰에 연결하는 중…")
                            .font(.headline)
                        if studio.phase == .waiting {
                            Text("공유를 재개하면 자동으로 연결됩니다. 최대 1분간 기다립니다.").foregroundStyle(muted)
                        }
                    }
                    Button("연결 취소") { studio.disconnect() }.controlSize(.large).padding(.top, 8)
                }
            }
            .frame(width: 360).padding(.top, 32)
        }
    }

    private var connectPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("기기 선택").font(.headline)
                Spacer()
                Label(directory.devices.isEmpty ? "검색 중" : "\(directory.devices.count)개 감지",
                      systemImage: "dot.radiowaves.left.and.right")
                    .font(.callout).foregroundStyle(mint)
            }
            Group {
                if directory.devices.isEmpty {
                    Text("USB 기기와 같은 Wi-Fi의 카메라를 찾고 있어요.")
                        .foregroundStyle(muted).frame(maxWidth: .infinity).padding(.vertical, 22)
                } else {
                    deviceList(directory.devices, maxRows: manual ? 1 : 3)
                }
            }
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(mint.opacity(0.25)))
            if let message = studio.message { warning(message) }
            else if directory.wifiError { warning("Wi-Fi 검색이 중단됐어요. 시스템 설정에서 로컬 네트워크 접근을 허용하세요.") }
            Button {
                manual.toggle()
                studio.message = nil
            } label: {
                Label(manual ? "직접 입력 닫기" : "Wi-Fi 주소 직접 입력", systemImage: manual ? "xmark.circle" : "keyboard")
                    .font(.callout.weight(.medium)).foregroundStyle(mint)
            }.buttonStyle(.plain)
            if manual {
                HStack {
                    TextField("예: 192.168.0.12", text: $address)
                        .textFieldStyle(.plain).monospacedDigit()
                        .focused($typingAddress).onSubmit { submitAddress() }
                    Button(action: submitAddress) {
                        Image(systemName: "arrow.right.circle.fill").font(.title2).foregroundStyle(mint)
                    }.buttonStyle(.plain).accessibilityLabel("입력한 주소 사용")
                }
                .padding(.horizontal, 12).frame(height: 40)
                .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 9))
                .onAppear { typingAddress = true }
            }
        }
    }

    private func videoMenu(_ settings: VideoSettings) -> some View {
        let current = settings.selected
        let sizes = settings.resolutions
        let rates = settings.choices(for: current.resolution)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("촬영 화질").font(.headline)
                Spacer()
                if studio.changingProfile {
                    ProgressView().controlSize(.small)
                    Text("적용 중…").font(.callout).foregroundStyle(mint)
                } else {
                    Text(settings.front ? "전면 카메라" : "후면 카메라").font(.callout).foregroundStyle(muted)
                }
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(sizes, id: \.resolution) { size in
                        let target = settings.closest(to: current, resolution: size.resolution)
                        profileButton(target, current: current) {
                            HStack(spacing: 8) {
                                Text(size.qualityName).fontWeight(.semibold)
                                Text(size.resolution).font(.caption).foregroundStyle(muted)
                                Spacer(minLength: 0)
                                if target.fps != current.fps {
                                    Text("\(target.fps) fps").font(.caption)
                                }
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(sizes.count, 5) * 42 - 4))
            Divider()
            Text("프레임 속도").font(.headline)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 6) {
                    ForEach(rates, id: \.fps) { rate in
                        profileButton(rate, current: current) {
                            Text("\(rate.fps) fps").monospacedDigit()
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min((rates.count + 2) / 3, 3) * 44 - 6))
            if let message = studio.message { warning(message) }
        }
        .padding(16).frame(width: 348)
    }

    private func profileButton<Content: View>(_ profile: VideoProfile, current: VideoProfile,
                                              @ViewBuilder label: () -> Content) -> some View {
        let selected = profile == current
        return Button { studio.changeProfile(profile) } label: {
            HStack(spacing: 6) {
                label()
                if selected { Image(systemName: "checkmark").font(.caption.bold()) }
            }
            .padding(.horizontal, 10).frame(maxWidth: .infinity).frame(height: 38)
            .foregroundStyle(selected ? mint : .white)
            .background(selected ? mint.opacity(0.12) : .white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowButtonStyle())
        .disabled(studio.changingProfile)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func deviceMenu(current: CameraDevice) -> some View {
        // A manually entered or temporarily undiscoverable camera stays pinned.
        let alternatives = directory.devices.filter { $0.route != current.route }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("카메라 전환").font(.headline)
                Spacer()
                Label(studio.phase.rawValue, systemImage: "lock.fill")
                    .foregroundStyle(mint).font(.callout)
            }
            HStack(spacing: 8) {
                deviceLabel(current)
                Image(systemName: "checkmark.circle.fill").foregroundStyle(mint)
            }
            .padding(.horizontal, 12).frame(height: 44)
            .background(mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isSelected)
            if alternatives.isEmpty {
                Text("다른 USB 또는 Wi-Fi 기기를 찾고 있어요.")
                    .font(.callout).foregroundStyle(muted).padding(.vertical, 6)
            } else {
                deviceList(alternatives, maxRows: 4)
                if studio.output || studio.switching {
                    warning("기기를 전환하면 새 카메라 영상이 공유됩니다.")
                }
            }
            if directory.wifiError { warning("Wi-Fi 검색이 중단됐어요. 로컬 네트워크 접근을 확인하세요.") }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("입력 " + studio.inputResolution + "  ·  H.264")
                    Text(studio.stats)
                }.monospacedDigit().font(.caption).foregroundStyle(muted)
                Spacer()
                Button("연결 해제", role: .destructive) { studio.disconnect() }
            }
        }
        .padding(16).frame(width: 348)
    }

    private func deviceList(_ devices: [CameraDevice], maxRows: Int) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(devices) { device in
                    Button { select(device) } label: {
                        deviceLabel(device).padding(.horizontal, 10).frame(height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MenuRowButtonStyle())
                    .accessibilityLabel("\(device.name), \(device.method)")
                    .help("\(device.name) · \(device.method)")
                }
            }.padding(4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: CGFloat(min(maxRows, devices.count) * 44 + 8))
    }

    private func deviceLabel(_ device: CameraDevice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: device.icon).frame(width: 18).font(.system(size: 16)).foregroundStyle(mint)
            Text(device.name).font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text(device.method).font(.system(size: 11, weight: .bold))
                .foregroundStyle(device.wireless ? Color(red: 0.55, green: 0.76, blue: 1) : mint)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background((device.wireless ? Color.blue : mint).opacity(0.12), in: Capsule())
        }
    }

    private func select(_ device: CameraDevice) {
        showDevice = false
        manual = false
        studio.connect(device)
    }

    private func submitAddress() {
        let ip = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return }
        select(CameraDevice(name: ip, route: .wifi(ip)))
    }

    private func warning(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).lineLimit(4)
    }
    private func tool(_ title: String, _ icon: String, _ selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .medium))
                .frame(width: 40, height: 40)
                .foregroundStyle(selected ? mint : .white)
                .background(selected ? mint.opacity(0.18) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(HUDButtonStyle()).accessibilityLabel(title).help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("OBS에서 사용하기").font(.title2.bold())
            Label(available || studio.output ? "WildWebCam 장치 등록됨" : "WildWebCam 카메라 확장 등록 필요",
                  systemImage: available || studio.output ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(available || studio.output ? mint : .orange)
            Text("1. 휴대폰에서 WildWebCam을 열고 카메라 접근을 허용하세요. 별도의 시작 버튼은 필요 없습니다.")
            Text("2. 목록에서 기기를 선택하세요. 처음 연결할 때는 두 화면의 코드가 같으면 휴대폰에서 허용하세요. 기억된 Mac은 바로 연결됩니다.")
            Text("USB는 iPhone의 ‘이 컴퓨터를 신뢰’ 또는 Android의 USB 디버깅이 필요합니다. Wi-Fi는 같은 네트워크에서 로컬 네트워크 접근을 허용하세요.").foregroundStyle(muted)
            Text("3. OBS 소스에서 + → 비디오 캡처 장치 → WildWebCam을 선택하세요. OBS 가상 카메라를 켤 필요가 없습니다.")
            Text("4. 연결하면 카메라 접근 권한이 있는 앱에 영상이 공유됩니다. 하단 ‘카메라 공유 중’을 눌러 일시 정지할 수 있습니다.")
            if !available && !studio.output {
                Divider()
                Text("응용 프로그램에서 WildWebCam Camera를 실행하고, 시스템 설정의 카메라 확장 프로그램에서 WildWebCam을 허용하세요.").foregroundStyle(muted)
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.wildsoft.wildwebcam.camera") {
                    Button("카메라 등록 앱 열기") { NSWorkspace.shared.open(url) }
                }
            }
        }.lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(22).frame(width: 360)
    }
}

private struct MenuRowButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(mint.opacity(configuration.isPressed ? 0.20 : hovered ? 0.10 : 0),
                        in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovered = $0 }
    }
}

private extension View {
    func hudCapsule() -> some View {
        background(.black.opacity(0.67), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.16)).allowsHitTesting(false))
    }
}

private struct HUDButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.white.opacity(configuration.isPressed ? 0.24 : hovered ? 0.14 : 0), in: Circle())
            .onHover { hovered = $0 }
    }
}
