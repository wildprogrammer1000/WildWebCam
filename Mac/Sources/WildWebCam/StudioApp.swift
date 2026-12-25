import RelayWire
import AVFoundation
import SwiftUI

private let mint = Color(red: 85/255, green: 233/255, blue: 189/255)
private let navy = Color(red: 9/255, green: 15/255, blue: 26/255)
private let muted = Color(red: 0.61, green: 0.67, blue: 0.75)
private let line = Color.white.opacity(0.09)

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
        .defaultSize(width: 1070, height: 630)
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
    @State private var expanded = true
    @State private var manual = false
    @State private var address = ""
    @FocusState private var typingAddress: Bool
    @State private var help = false
    @State private var showSettings = false
    @State private var available = false
    private var live: Bool { studio.phase == .live }
    private var idle: Bool { studio.phase == .idle }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "video.fill").foregroundStyle(mint).font(.title2)
                Text("WildWebCam").font(.system(size: 22, weight: .bold, design: .rounded))
                Spacer()
                Circle().fill(live ? mint : idle ? muted : .orange).frame(width: 7, height: 7)
                Text(studio.phase.rawValue).foregroundStyle(live ? mint : muted).font(.system(size: 13, weight: .medium))
                Rectangle().fill(line).frame(width: 1, height: 18).padding(.horizontal, 8)
                Button { help.toggle() } label: { Image(systemName: "questionmark.circle").font(.title3) }
                    .buttonStyle(.plain).help("사용 방법").popover(isPresented: $help) { instructions }
            }
            .padding(.leading, 82).padding(.trailing, 24).frame(height: 58)
            Rectangle().fill(line).frame(height: 1)
            HStack(spacing: 0) {
                VStack(spacing: 18) {
                    HStack {
                        Text("미리보기").font(.system(size: 16, weight: .semibold))
                        if let format = studio.outputFormat {
                            Text(format.label).font(.system(size: 11, weight: .semibold)).foregroundStyle(mint)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(mint.opacity(0.1), in: Capsule())
                        }
                        Spacer()
                        Image(systemName: "waveform.path.ecg").foregroundStyle(live ? mint : muted)
                        Text(studio.stats).monospacedDigit().foregroundStyle(muted)
                            .help(live ? "카메라 입력: \(studio.inputResolution) · H.264" : "영상 없음")
                    }
                    GeometryReader { geometry in
                        let size = studio.outputFormat?.fitted(in: geometry.size) ?? geometry.size
                        ZStack {
                            Color.black
                            Preview(display: studio.layer).opacity(live ? 1 : 0)
                            if !live { waiting }
                        }
                        .frame(width: size.width, height: size.height)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(line))
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    }
                    HStack(spacing: 10) {
                        tool("좌우 반전", "arrow.left.and.right.righttriangle.left.righttriangle.right", studio.framing.mirror) {
                            studio.framing.mirror.toggle()
                        }
                        tool("90° 회전", "rotate.right", studio.framing.turns != 0) {
                            studio.framing.turns = (studio.framing.turns + 1) % 4
                        }
                        tool("화면 채우기", "arrow.up.left.and.arrow.down.right", studio.framing.fill) {
                            studio.framing.fill.toggle()
                        }
                        Spacer()
                        Button { studio.framing = Framing() } label: { Label("초기화", systemImage: "arrow.counterclockwise") }
                            .foregroundStyle(muted).buttonStyle(.plain)
                    }
                }.padding(24)
                Rectangle().fill(line).frame(width: 1)
                VStack(alignment: .leading, spacing: 0) {
                    connectPanel
                    Spacer(minLength: 18)
                    outputPanel
                }.padding(24).frame(width: 310).background(Color.white.opacity(0.028))
            }
        }
        .frame(minWidth: 928, minHeight: 610)
        .background(navy.ignoresSafeArea())
        .sheet(isPresented: $showSettings) {
            if let settings = studio.videoSettings {
                CameraOptions(settings: settings, deviceName: studio.selected?.name ?? "카메라",
                              applying: studio.changingProfile, apply: studio.changeProfile) {
                    showSettings = false
                }
                .frame(width: 410, height: 494)
            }
        }
        .onChange(of: studio.videoSettings) { before, after in
            if after == nil || (before != nil && before?.selected != after?.selected && after?.failed == false) {
                showSettings = false
            }
        }
        .onAppear { directory.start() }
        .onDisappear { directory.stop() }
        .task { available = await Task.detached { OBSCamera.isAvailable() }.value }
    }

    private var waiting: some View {
        ZStack {
            RadialGradient(colors: [Color(red: 0.065, green: 0.14, blue: 0.17), navy.opacity(0.65)], center: .center, startRadius: 16, endRadius: 300)
            Canvas { ctx, size in
                let cx = size.width / 2, cy = size.height / 2
                for x in stride(from: cx.truncatingRemainder(dividingBy: 22), to: size.width, by: 22) {
                    for y in stride(from: cy.truncatingRemainder(dividingBy: 22), to: size.height, by: 22) {
                        if abs(x-cx) < 175 && abs(y-cy) < 100 { continue }
                        ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)), with: .color(.white.opacity(0.09)))
                    }
                }
            }
            VStack(spacing: 14) {
                if studio.phase == .verifying {
                    Text("휴대폰과 코드가 같나요?").font(.headline)
                    Text(studio.code).font(.system(size: 46, weight: .semibold, design: .monospaced))
                        .tracking(6).foregroundStyle(mint)
                    Text("코드가 일치하면 휴대폰에서 ‘허용 및 기억’을 누르세요.").foregroundStyle(muted)
                } else if studio.phase == .waiting {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.system(size: 38, weight: .light)).foregroundStyle(mint)
                    Text("휴대폰에서 WildWebCam을 여세요").font(.title3.bold())
                    Text("카메라 권한을 허용하면 자동으로 연결을 이어갑니다.").foregroundStyle(muted)
                } else if idle {
                    HStack(spacing: 12) {
                        Image(systemName: "iphone").font(.system(size: 40, weight: .light))
                        ForEach(0..<3) { i in
                            Circle().fill(mint.opacity(0.35 + Double(i)*0.28)).frame(width: 4, height: 4)
                        }
                        Image(systemName: "laptopcomputer").font(.system(size: 42, weight: .light))
                    }.foregroundStyle(mint).padding(.bottom, 10)
                    Text("휴대폰을 연결하세요").font(.system(size: 21, weight: .semibold))
                    Text("휴대폰에서 WildWebCam을 열고 카메라 접근을 허용하세요.").foregroundStyle(muted)
                } else {
                    ProgressView().controlSize(.small)
                    Text("휴대폰에 연결하는 중…").foregroundStyle(muted)
                }
            }
        }
    }

    private var connectPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("카메라 연결").font(.system(size: 17, weight: .bold))
                Spacer()
                if idle {
                    Label(directory.devices.isEmpty ? "검색 중" : "\(directory.devices.count)개 감지", systemImage: "dot.radiowaves.left.and.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(directory.devices.isEmpty ? muted : mint)
                }
            }
            VStack(spacing: 0) {
                if let selected = studio.selected {
                    deviceLabel(selected).padding(.horizontal, 13).frame(height: 48)
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) { expanded.toggle() }
                    } label: {
                        HStack {
                            Text("기기 선택").font(.system(size: 14, weight: .semibold))
                            Spacer()
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 12, weight: .bold)).foregroundStyle(mint)
                        }
                        .frame(height: 43).padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                    .accessibilityValue(expanded ? "펼쳐짐" : "접힘")
                    .buttonStyle(.plain)
                    if expanded {
                        Rectangle().fill(line).frame(height: 1)
                        if directory.devices.isEmpty {
                            Text("USB 기기와 같은 Wi-Fi의 카메라를 찾고 있어요.")
                                .foregroundStyle(muted).font(.callout).lineSpacing(3)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        } else {
                            ScrollView {
                                VStack(spacing: 0) {
                                    ForEach(directory.devices) { device in
                                        Button { select(device) } label: {
                                            deviceLabel(device)
                                                .padding(.horizontal, 10).frame(height: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(DeviceButtonStyle())
                                        .accessibilityLabel("\(device.name), \(device.method)")
                                        .help("\(device.name) · \(device.method)")
                                    }
                                }.padding(4)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(height: CGFloat(min(3, directory.devices.count) * 44 + 8))
                        }
                    }
                }
            }
            .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(idle && !expanded ? line : mint.opacity(0.36)))
            if idle {
                if let message = studio.message { warning(message) }
                else {
                    Text(directory.wifiError
                         ? "Wi-Fi 검색이 중단됐어요. 시스템 설정에서 로컬 네트워크 접근을 허용하세요."
                         : "휴대폰 앱을 열고 목록에서 기기를 선택하세요. 처음 연결할 때만 코드를 확인합니다.")
                        .font(.system(size: 12)).foregroundStyle(muted).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    manual.toggle()
                    if manual { expanded = false }
                    studio.message = nil
                } label: {
                    Label(manual ? "직접 입력 닫기" : "Wi-Fi 주소 직접 입력", systemImage: manual ? "xmark.circle" : "keyboard")
                        .font(.callout.weight(.medium)).foregroundStyle(muted)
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
            } else {
                Text(live ? "암호화된 연결로 영상을 받고 있어요. 휴대폰에서 앱을 계속 열어 두세요." :
                        studio.phase == .verifying ? "휴대폰에서 코드를 확인하고 연결을 허용하세요." :
                        studio.phase == .waiting ? "최대 1분간 기다립니다. 앱이 일시 정지 상태라면 휴대폰에서 대기를 재개하세요." :
                        "휴대폰의 응답을 기다리고 있어요.")
                    .font(.system(size: 12)).foregroundStyle(muted).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                if live, let settings = studio.videoSettings {
                    Button { showSettings = true } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "slider.horizontal.3").foregroundStyle(mint)
                            Text("영상 설정").font(.system(size: 13, weight: .semibold))
                            Spacer(minLength: 0)
                            Text(settings.selected.summary).monospacedDigit().foregroundStyle(mint)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(muted)
                        }
                        .padding(.horizontal, 12).frame(height: 44)
                        .background(mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("휴대폰 카메라의 촬영 해상도와 프레임 속도")
                    .accessibilityIdentifier("video.settings")
                }
                Button { studio.disconnect() } label: {
                    Label(live ? "연결 해제" : "연결 취소", systemImage: "xmark")
                        .font(.system(size: 14, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 42)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain)
                if let message = studio.message { warning(message) }
            }
        }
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
        manual = false
        expanded = true
        studio.connect(device)
    }

    private func submitAddress() {
        let ip = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return }
        studio.connect(CameraDevice(name: ip, route: .wifi(ip)))
    }

    private var outputPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Rectangle().fill(line).frame(height: 1).padding(.bottom, 5)
            HStack {
                Text("가상 카메라 출력").font(.system(size: 16, weight: .semibold))
                Spacer()
                Toggle("출력", isOn: Binding(get: { studio.output }, set: { _ in studio.toggleOutput() }))
                    .toggleStyle(.switch).tint(mint).labelsHidden().disabled(!live || studio.switching)
            }
            HStack(spacing: 8) {
                Image(systemName: available || studio.output ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(available || studio.output ? mint : .orange)
                Text("OBS Virtual Camera").font(.system(size: 13, weight: .medium))
            }
            if let error = studio.outputError { warning(error) }
            else {
                Text(available || studio.output ? "OBS에서 ‘비디오 캡처 장치’로 추가하세요. OBS의 ‘가상 카메라 시작’은 꺼 두세요." : "OBS 카메라 확장을 활성화하세요. 자세한 방법은 오른쪽 위 도움말을 확인하세요.")
                    .font(.system(size: 12)).lineSpacing(3).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func warning(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).lineLimit(4)
    }
    private func tool(_ title: String, _ icon: String, _ selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).frame(height: 34).foregroundStyle(selected ? mint : .white)
                .background(selected ? mint.opacity(0.12) : .white.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain)
    }
    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("OBS에서 사용하기").font(.title2.bold())
            Text("1. 휴대폰에서 WildWebCam을 열고 카메라 접근을 허용하세요. 별도의 시작 버튼은 필요 없습니다.")
            Text("2. 목록에서 기기를 선택하세요. 처음 연결할 때는 두 화면의 코드가 같으면 휴대폰에서 허용하세요. 기억된 Mac은 바로 연결됩니다.")
            Text("USB는 iPhone의 ‘이 컴퓨터를 신뢰’ 또는 Android의 USB 디버깅이 필요합니다. Wi-Fi는 같은 네트워크에서 로컬 네트워크 접근을 허용하세요.").foregroundStyle(muted)
            Text("3. 미리보기를 확인하고 WildWebCam의 ‘가상 카메라 출력’을 켜세요. 카메라를 사용하는 다른 앱에도 이 영상이 보일 수 있어요.")
            Text("4. OBS 소스에서 + → 비디오 캡처 장치 → OBS Virtual Camera를 선택하세요. 영상은 가로·세로로 전환되며 OBS 캔버스 비율은 따로 설정합니다.")
            Divider()
            Text("장치가 없다면 OBS에서 가상 카메라를 한 번 시작해 확장을 허용한 뒤 중지하세요. WildWebCam 사용 중에는 OBS 자체 출력을 켜지 마세요.").foregroundStyle(muted)
        }.lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(22).frame(width: 330)
    }
}

private struct DeviceButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(mint.opacity(configuration.isPressed ? 0.20 : hovered ? 0.10 : 0),
                        in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovered = $0 }
    }
}
