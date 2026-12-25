import SwiftUI

/// Both UIs render only combinations supplied by the active lens.
public struct CameraOptions: View {
    let settings: VideoSettings
    let deviceName: String
    let applying: Bool
    let apply: (VideoProfile) -> Void
    let close: () -> Void
    @State private var draft: VideoProfile

    private let mint = Color(red: 85/255, green: 233/255, blue: 189/255)
    private let ink = Color(red: 12/255, green: 19/255, blue: 30/255)

    public init(settings: VideoSettings, deviceName: String, applying: Bool,
                apply: @escaping (VideoProfile) -> Void, close: @escaping () -> Void) {
        self.settings = settings
        self.deviceName = deviceName
        self.applying = applying
        self.apply = apply
        self.close = close
        _draft = State(initialValue: settings.selected)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3").foregroundStyle(mint)
                Text("영상 설정").font(.system(size: 19, weight: .bold))
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 22))
                        .foregroundStyle(.secondary).frame(width: 36, height: 36).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("닫기")
            }.padding(.horizontal, 20).padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text(deviceName).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(settings.front ? "전면 카메라" : "후면 카메라").foregroundStyle(mint)
                    }.font(.system(size: 13, weight: .medium))
                    VStack(alignment: .leading, spacing: 9) {
                        Text("촬영 해상도").font(.system(size: 14, weight: .semibold))
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ForEach(settings.resolutions, id: \.resolution) { option in
                                choice(active: option.resolution == draft.resolution, height: 59) {
                                    draft = settings.closest(to: draft, resolution: option.resolution)
                                } label: {
                                    VStack(spacing: 4) {
                                        Text(option.qualityName).font(.system(size: 15, weight: .semibold))
                                        Text(option.resolution).font(.system(size: 12)).opacity(0.78)
                                    }
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        Text("프레임 속도").font(.system(size: 14, weight: .semibold))
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                            ForEach(settings.choices(for: draft.resolution), id: \.fps) { option in
                                choice(active: option == draft, height: 42) { draft = option } label: {
                                    Text("\(option.fps) fps").font(.system(size: 14, weight: .semibold))
                                }
                            }
                        }
                    }
                    Text("현재 카메라가 지원하는 조합만 표시합니다. 가상 카메라 출력은 최대 1080p이며, 실제 FPS는 발열과 연결 상태에 따라 달라집니다.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if settings.failed {
                        Text("설정을 적용하지 못했습니다. 다른 조합을 선택하세요.")
                            .foregroundStyle(.orange).font(.callout)
                    }
                }.padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .disabled(applying)
            Divider()
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("현재 촬영").foregroundStyle(.secondary).font(.system(size: 12))
                    Text(settings.selected.summary).font(.system(size: 14, weight: .semibold))
                }.lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                Button { apply(draft) } label: {
                    Text(applying ? "적용 중…" : "적용").font(.system(size: 15, weight: .bold))
                        .frame(width: 98, height: 42).foregroundStyle(ink)
                        .background(mint, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(applying || draft == settings.selected)
                .opacity(applying || draft == settings.selected ? 0.48 : 1)
            }.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .background(ink)
        .preferredColorScheme(.dark)
        .onChange(of: settings) { _, current in draft = current.selected }
    }

    private func choice<Content: View>(active: Bool, height: CGFloat, action: @escaping () -> Void,
                                       @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) {
            label().frame(maxWidth: .infinity).frame(height: height)
                .foregroundStyle(active ? mint : .white)
                .background(active ? mint.opacity(0.12) : .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(active ? mint.opacity(0.75) : .white.opacity(0.10)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

public extension VideoSettings {
    /// One representative per size, regardless of the number of available frame rates.
    var resolutions: [VideoProfile] {
        var seen = Set<String>()
        return profiles.sorted { $0.width * $0.height > $1.width * $1.height }
            .filter { seen.insert($0.resolution).inserted }
    }
}

public extension VideoProfile {
    var qualityName: String {
        switch (width, height) {
        case (3840, 2160): return "4K UHD"
        case (2560, 1440): return "1440p QHD"
        case (1920, 1080): return "1080p FHD"
        case (1280, 720): return "720p HD"
        default: return "\(height)p"
        }
    }

    var summary: String { "\(height == 2160 ? "4K" : "\(height)p") · \(fps) fps" }
}
