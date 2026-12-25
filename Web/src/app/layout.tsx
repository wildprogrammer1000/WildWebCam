import "pretendard/dist/web/variable/pretendardvariable-dynamic-subset.css";
import "./style.css";

export const metadata = {
  title: "WildWebCam — 스마트폰을 PC 웹캠으로",
  description:
    "USB 또는 Wi-Fi로 스마트폰 카메라를 Mac에 연결하세요. macOS 앱 다운로드와 Android 비공개 테스트 참여, iOS TestFlight 신청.",
};
export default function Layout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="ko">
      <body>{children}</body>
    </html>
  );
}
