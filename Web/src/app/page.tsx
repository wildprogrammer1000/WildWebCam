import {
  ArrowDown,
  Download,
  Monitor,
  Wifi,
  FlipHorizontal,
  RotateCw,
  Maximize,
  Pause,
  SlidersHorizontal,
  SwitchCamera,
  ChevronDown,
} from "lucide-react";
import { siApple, siAndroid } from "simple-icons";
import Tester from "./Tester";
import { origin, pageMetadata } from "./seo";

const description =
  "아이폰이나 안드로이드 스마트폰을 USB 또는 Wi-Fi로 Mac에 연결해 OBS 방송용 웹캠으로 사용하세요. WildWebCam macOS 앱 다운로드와 설치 방법, 모바일 테스트 참여 방법을 안내합니다.";

export const metadata = {
  ...pageMetadata("/", "WildWebCam | 스마트폰을 Mac용 OBS 웹캠으로", description),
  verification: {
    google: "t8a9wV4j9doU4ru3ij34pT0M9GEL7_RL6vY-JIdzwlI",
    other: { "naver-site-verification": "922d180f0822e37bd4bd986f1bbfb3fab507ac5b" },
  },
};

const file = "/downloads/WildWebCam-0.2.0.dmg";
function Preview() {
  return (
    <div
      className="preview"
      role="img"
      aria-label="스마트폰과 노트북에서 같은 등대 영상을 보는 연결 예시"
    >
      <div className="laptop">
        <div className="display">
          <div className="picture">
            <span className="hud">
              <Wifi /> iPhone <ChevronDown />
            </span>
            <span className="hud right">
              1080p · 30 fps <SlidersHorizontal />
            </span>
            <div className="controls">
              <FlipHorizontal />
              <RotateCw />
              <Maximize />
              <Pause />
            </div>
          </div>
        </div>
        <div className="base" />
      </div>
      <div className="phone">
        <div className="picture">
          <span className="hud">
            <Wifi /> Wi-Fi
          </span>
          <span className="hud right">
            <SwitchCamera />
          </span>
          <span className="zoom">1×</span>
        </div>
      </div>
    </div>
  );
}

export default function Home() {
  return (
    <>
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{
          __html: JSON.stringify({
            "@context": "https://schema.org",
            "@type": "SoftwareApplication",
            name: "WildWebCam",
            description,
            url: origin + "/",
            image: origin + "/wildwebcam.png",
            applicationCategory: "MultimediaApplication",
            operatingSystem: "macOS 14+",
            downloadUrl: origin + file,
          }),
        }}
      />
      <header>
        <div className="wrap bar">
          <a href="#" className="brand">
            <img src="/wildwebcam.png" width="38" height="38" alt="" />
            WildWebCam
          </a>
          <nav>
            <a href="#download">다운로드</a>
            <a href="#guide">설치 가이드</a>
            <Tester />
          </nav>
        </div>
      </header>
      <main>
        <section className="hero">
          <div className="wrap intro">
            <div className="copy">
              <h1>
                스마트폰을
                <br />
                <em>PC 웹캠</em>으로.
              </h1>
              <p>
                USB나 Wi-Fi로 스마트폰과 Mac을 연결하세요.
                <br />
                스마트폰 카메라로 OBS 방송을 시작할 수 있어요.
              </p>
              <a className="primary" href={file} download>
                <Download size={21} />
                macOS용 다운로드
              </a>
              <span className="version">
                macOS 14 이상 · Apple Silicon 및 Intel 지원
              </span>
            </div>
            <Preview />
          </div>
        </section>
        <section id="download" className="wrap block">
          <h2>앱 다운로드</h2>
          <p>PC와 스마트폰에 각각 WildWebCam을 설치하세요.</p>
          <div className="cards">
            <article>
              <div className="platform">
                <Monitor size={31} />
                <h3>macOS</h3>
                <b>PC</b>
              </div>
              <p>macOS 14 이상 · v0.2.0</p>
              <a className="primary" href={file} download>
                설치 파일 다운로드 <ArrowDown size={18} />
              </a>
            </article>
            {(["iOS", "Android"] as const).map((os) => (
              <article key={os}>
                <div className="platform">
                  <svg
                    width="30"
                    height="30"
                    viewBox="0 0 24 24"
                    aria-hidden="true"
                    fill={os === "iOS" ? "currentColor" : "#10996f"}
                  >
                    <path d={os === "iOS" ? siApple.path : siAndroid.path} />
                  </svg>
                  <h3>{os}</h3>
                  <b className="soon">출시 예정</b>
                </div>
                <p>
                  {os === "iOS"
                    ? "iOS 17 이상 · TestFlight"
                    : "Android 9 이상 · Google Play"}
                </p>
                <Tester os={os} />
              </article>
            ))}
          </div>
        </section>
        <section id="guide" className="wrap block">
          <h2>설치 가이드</h2>
          <ol>
            <li>
              <h3>Mac에 두 앱 설치하기</h3>다운로드한 DMG를 열고 WildWebCam과
              WildWebCam Camera를 모두 응용 프로그램 폴더로 옮기세요.
            </li>
            <li>
              <h3>카메라 확장 등록하기</h3>WildWebCam Camera를 실행하고 시스템
              설정에서 카메라 확장을 허용하세요. 등록 후에도 앱을 삭제하지
              마세요.
            </li>
            <li>
              <h3>스마트폰 연결하기</h3>Android는 테스터 그룹에 가입한 뒤 Google
              Play에서, iOS는 초대 메일을 받은 뒤 TestFlight에서 설치하세요.
              카메라 접근을 허용하고 같은 Wi-Fi 또는 USB로 연결한 뒤 Mac에서
              기기를 선택하고 양쪽의 6자리 코드를 확인하세요. Android USB
              연결에는 ADB와 USB 디버깅이 필요합니다.
            </li>
            <li>
              <h3>OBS에서 웹캠 선택하기</h3>소스 추가 → 비디오 캡처 장치에서
              WildWebCam을 선택하세요. 소리는 별도 마이크로 입력합니다.
            </li>
          </ol>
        </section>
      </main>
      <footer className="wrap">
        © WildSoft <a href="/privacy">개인정보 처리방침</a>
      </footer>
    </>
  );
}
